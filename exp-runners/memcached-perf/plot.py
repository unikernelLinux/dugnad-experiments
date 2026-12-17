#!/usr/bin/python3

import math
import os
import sys

import matplotlib.pyplot as plt

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..', 'common'))
from perfstat import parse_perfstat_csv, compute_ipc  # noqa: E402

SYSTEMS = ['baseline', 'dugnad', 'dugnad-machine', 'baseline-evict', 'dugnad-evict']
# ascii vs binary wire protocol -- kept as fully separate tables/plots
# (separate output files), not overlaid, so a protocol-driven shift in the
# baseline/dugnad comparison itself isn't visually muddled together with it.
PROTOCOLS = ['ascii', 'binary']
COLORS = {'baseline': 'tab:blue', 'dugnad': 'tab:orange', 'dugnad-machine': 'tab:green',
          'baseline-evict': 'tab:purple', 'dugnad-evict': 'tab:red'}
# Distinct marker shapes too, not just color -- readable in black and white.
MARKERS = {'baseline': 'o', 'dugnad': 's', 'dugnad-machine': '^',
           'baseline-evict': 'v', 'dugnad-evict': 'D'}

# Mirrors memcached-perf.sh's own LOAD_LEVEL_PCTS.
LOAD_LEVEL_PCTS = [15, 30, 50, 65, 75, 90, 95, 100]

# Same order as memcached-perf.sh's PERF_EVENTS -- keep in sync.
EVENTS = [
    'cycles', 'instructions', 'task-clock', 'context-switches',
    'cpu-migrations', 'page-faults', 'LLC-load-misses',
    'L1-dcache-load-misses', 'dTLB-load-misses',
]

for protocol in PROTOCOLS:
    counters = {}
    llc_title = 'LLC-load-misses'
    for system in SYSTEMS:
        for pct in LOAD_LEVEL_PCTS:
            path = f'perfstat-{system}-{protocol}-p{pct}.csv'
            if not os.path.exists(path):
                print(f'no perfstat file found for {system}/{protocol}/p{pct}, skipping')
                continue
            print(f'loading {path} …', flush=True)
            c = parse_perfstat_csv(path)
            # AMD Zen has no LLC-load-misses; cloudlab/run.sh adds an amd_l3
            # PMU event there. It counts all L3 misses of all cores, not
            # only loads, so do not compare it with the Intel event.
            if math.isnan(c.get('LLC-load-misses', math.nan)):
                for name, value in c.items():
                    if str(name).startswith('amd_l3/') and not math.isnan(value):
                        c['LLC-load-misses'] = value
                        llc_title = name
            counters[(system, pct)] = c

    if not counters:
        print(f'no data found for {protocol}')
        continue

    print(f'--- {protocol} ---')
    for pct in LOAD_LEVEL_PCTS:
        if not any((s, pct) in counters for s in SYSTEMS):
            continue
        print(f'load level: {pct}% of TARGET_QPS')
        print(f'{"event":<26}' + ' '.join(f'{s:>18}' for s in SYSTEMS))
        for event in EVENTS:
            # ' '.join (not ''.join) guarantees a separating space even when a
            # value's comma-grouped width exceeds the column width (e.g. a
            # multi-trillion cycles count aggregated across ~20 threads) --
            # without it, adjacent columns run together with no visible gap.
            row = ' '.join(
                f'{counters[(s, pct)].get(event, float("nan")):>18,.0f}'
                if (s, pct) in counters else f'{"n/a":>18}'
                for s in SYSTEMS
            )
            label = llc_title if event == 'LLC-load-misses' else event
            print(f'{label:<26}{row}')
        for system in SYSTEMS:
            if (system, pct) in counters:
                print(f'{system}/{protocol}/p{pct} IPC: {compute_ipc(counters[(system, pct)]):.3f}')

    # One subplot per counter, trending across load level -- this is the
    # view that can actually show a counter shifting as load approaches
    # saturation, which a single saturated snapshot never could.
    fig, axes = plt.subplots(3, 3, figsize=(16, 12))
    axes = axes.flatten()

    for idx, event in enumerate(EVENTS):
        ax = axes[idx]
        for system in SYSTEMS:
            xs = [pct for pct in LOAD_LEVEL_PCTS if (system, pct) in counters]
            ys = [counters[(system, pct)].get(event, float('nan')) for pct in xs]
            if xs:
                ax.plot(xs, ys, marker=MARKERS[system], color=COLORS[system], label=system)
        ax.set_yscale('log')
        ax.set_title(llc_title if event == 'LLC-load-misses' else event, fontsize=9)
        ax.set_xlabel('% of TARGET_QPS')

    axes[0].legend(fontsize='small')
    fig.suptitle(f'perf stat counters vs. load level — baseline vs dugnad ({protocol}, single app)')
    plt.tight_layout()
    outname = f'perf-counters-{protocol}.pdf'
    plt.savefig(outname)
    plt.close(fig)
    print(f'wrote {outname}')
