#!/usr/bin/python3

import os
import sys

import numpy as np
import matplotlib.pyplot as plt

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..', 'common'))
from perfstat import parse_perfstat_csv, compute_ipc  # noqa: E402

SYSTEMS = ['baseline', 'upcall']
COLORS = {'baseline': 'tab:blue', 'upcall': 'tab:orange'}

# Same order as memcached-perf.sh's PERF_EVENTS -- keep in sync.
EVENTS = [
    'cycles', 'instructions', 'task-clock', 'context-switches',
    'cpu-migrations', 'page-faults', 'LLC-load-misses',
    'L1-dcache-load-misses', 'dTLB-load-misses',
]

counters = {}
for system in SYSTEMS:
    path = f'perfstat-{system}.csv'
    if not os.path.exists(path):
        print(f'no perfstat file found for {system}, skipping')
        continue
    print(f'loading {path} …', flush=True)
    counters[system] = parse_perfstat_csv(path)

if not counters:
    print('no data found')
else:
    print(f'{"event":<26}' + ' '.join(f'{s:>18}' for s in SYSTEMS))
    for event in EVENTS:
        # ' '.join (not ''.join) guarantees a separating space even when a
        # value's comma-grouped width exceeds the column width (e.g. a
        # multi-trillion cycles count aggregated across ~20 threads) --
        # without it, adjacent columns run together with no visible gap.
        row = ' '.join(
            f'{counters[s].get(event, float("nan")):>18,.0f}'
            if s in counters else f'{"n/a":>18}'
            for s in SYSTEMS
        )
        print(f'{event:<26}{row}')
    for system, c in counters.items():
        print(f'{system} IPC: {compute_ipc(c):.3f}')

    fig, ax = plt.subplots(figsize=(12, 6))
    x = np.arange(len(EVENTS))
    width = 0.8 / len(SYSTEMS)

    for i, system in enumerate(SYSTEMS):
        if system not in counters:
            continue
        values = [counters[system].get(e, float('nan')) for e in EVENTS]
        ax.bar(x + i * width, values, width, label=system, color=COLORS[system])

    ax.set_yscale('log')
    ax.set_xticks(x + width * (len(SYSTEMS) - 1) / 2)
    ax.set_xticklabels(EVENTS, rotation=45, ha='right')
    ax.set_ylabel('count (log scale)')
    ax.set_title('perf stat counters — baseline vs upcall (saturated single app)')
    ax.legend()
    plt.tight_layout()
    plt.savefig('perf-counters.pdf')
    plt.close()
    print('wrote perf-counters.pdf')
