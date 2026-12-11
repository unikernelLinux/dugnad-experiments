#!/usr/bin/python3

import os
import sys

import numpy as np
import matplotlib.pyplot as plt

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..', 'common'))
from perfstat import parse_perfstat_csv, compute_ipc  # noqa: E402

SYSTEMS = ['baseline', 'dugnad']
# ascii vs binary wire protocol -- kept as fully separate tables/plots
# (separate output files per protocol), not overlaid, so a protocol-driven
# shift in the baseline/dugnad comparison itself isn't visually muddled
# together with it.
PROTOCOLS = ['ascii', 'binary']
INSTANCES = ['a', 'b']
# tab:cyan (originally baseline-b) was too close to tab:blue to tell apart
# -- tab:purple is clearly distinct from all three other entries, in color
# and in grayscale.
COLORS = {
    ('baseline', 'a'): 'tab:blue', ('baseline', 'b'): 'tab:purple',
    ('dugnad', 'a'): 'tab:orange', ('dugnad', 'b'): 'tab:red',
}

# Same order as memcached-cotenant-perf.sh's PERF_EVENTS -- keep in sync.
EVENTS = [
    'cycles', 'instructions', 'task-clock', 'context-switches',
    'cpu-migrations', 'page-faults', 'LLC-load-misses',
    'L1-dcache-load-misses', 'dTLB-load-misses',
]

for protocol in PROTOCOLS:
    counters = {}
    for system in SYSTEMS:
        for instance in INSTANCES:
            path = f'perfstat-{system}-{protocol}-{instance}.csv'
            if not os.path.exists(path):
                print(f'no perfstat file found for {system}/{protocol}/{instance}, skipping')
                continue
            print(f'loading {path} …', flush=True)
            counters[(system, instance)] = parse_perfstat_csv(path)

    if not counters:
        print(f'no data found for {protocol}')
        continue

    print(f'--- {protocol} ---')
    cols = [f'{s}-{i}' for s in SYSTEMS for i in INSTANCES]
    print(f'{"event":<26}' + ' '.join(f'{c:>16}' for c in cols))
    for event in EVENTS:
        # ' '.join (not ''.join) guarantees a separating space even when a
        # value's comma-grouped width exceeds the column width (e.g. a
        # multi-trillion cycles count aggregated across ~20 threads) --
        # without it, adjacent columns run together with no visible gap.
        row = ' '.join(
            f'{counters[(s, i)].get(event, float("nan")):>16,.0f}'
            if (s, i) in counters else f'{"n/a":>16}'
            for s in SYSTEMS for i in INSTANCES
        )
        print(f'{event:<26}{row}')
    for (system, instance), c in counters.items():
        print(f'{system}-{instance}/{protocol} IPC: {compute_ipc(c):.3f}')

    # Grouped bar chart with both system and instance as grouping
    # dimensions -- this is exactly where the design hypotheses (dugnad's
    # cpu-migrations ≈0 both instances, LLC-load-misses low both
    # instances) get tested per-instance, not just aggregated across the
    # whole target.
    fig, ax = plt.subplots(figsize=(14, 6))
    x = np.arange(len(EVENTS))
    bars = [(s, i) for s in SYSTEMS for i in INSTANCES]
    width = 0.8 / len(bars)

    for j, (system, instance) in enumerate(bars):
        if (system, instance) not in counters:
            continue
        values = [counters[(system, instance)].get(e, float('nan')) for e in EVENTS]
        ax.bar(x + j * width, values, width,
               label=f'{system} (instance {instance})',
               color=COLORS[(system, instance)])

    ax.set_yscale('log')
    ax.set_xticks(x + width * (len(bars) - 1) / 2)
    ax.set_xticklabels(EVENTS, rotation=45, ha='right')
    ax.set_ylabel('count (log scale)')
    ax.set_title(f'perf stat counters — baseline vs dugnad, per instance ({protocol}, co-tenancy, saturated)')
    ax.legend()
    plt.tight_layout()
    outname = f'perf-counters-{protocol}.pdf'
    plt.savefig(outname)
    plt.close(fig)
    print(f'wrote {outname}')
