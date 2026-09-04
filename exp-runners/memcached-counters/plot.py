#!/usr/bin/python3

import glob
import re
from pathlib import Path

import matplotlib.pyplot as plt
import numpy as np
import pandas as pd

COUNTERS = ['idle', 'spread', 'saturated']
FILE_RE = re.compile(r'^counters-upcall-(\d+)-(\d+)\.out$')
ROW_RE = re.compile(
    r'^cpu\s+\d+:\s+idle\s+(\d+)\s+spread\s+(\d+)\s+saturated\s+(\d+)\s*$'
)


def load_snapshot(path):
    totals = dict.fromkeys(COUNTERS, 0)
    rows = 0

    with open(path) as counter_file:
        for line in counter_file:
            match = ROW_RE.match(line)
            if not match:
                continue
            rows += 1
            for counter, value in zip(COUNTERS, match.groups()):
                totals[counter] += int(value)

    if rows == 0:
        raise ValueError(f'no counters found in {path}')
    return totals


def load_deltas():
    snapshots = {}

    for path_string in glob.glob('counters-upcall-*-*.out'):
        path = Path(path_string)
        match = FILE_RE.match(path.name)
        if not match:
            continue
        qps, iteration = (int(value) for value in match.groups())
        snapshots.setdefault(iteration, {})[qps] = load_snapshot(path)

    rows = []
    for iteration, points in sorted(snapshots.items()):
        if 0 not in points:
            print(f'iteration {iteration} has no initial snapshot, skipping')
            continue

        previous = points[0]
        for qps in sorted(value for value in points if value != 0):
            current = points[qps]
            row = {'iteration': iteration, 'qps': qps}
            for counter in COUNTERS:
                row[counter] = current[counter] - previous[counter]
            rows.append(row)
            previous = current

    return pd.DataFrame(rows)


data = load_deltas()
if data.empty:
    print('no counter data found')
else:
    grouped = data.groupby('qps')[COUNTERS].mean().sort_index()
    positions = np.arange(len(grouped.index))
    width = 0.25

    fig, axis = plt.subplots(figsize=(max(10, len(positions) * 0.65), 6))
    axis.bar(positions - width, grouped['idle'], width, label='Idle')
    axis.bar(positions, grouped['spread'], width, label='Spread')
    axis.bar(positions + width, grouped['saturated'], width, label='Saturated')

    axis.set_xlabel('Requested QPS (millions)')
    axis.set_ylabel('Counter delta')
    axis.set_title('Upcall scheduler counters by requested load')
    axis.set_xticks(positions)
    axis.set_xticklabels([f'{qps / 1e6:g}' for qps in grouped.index], rotation=45)
    axis.legend()
    axis.grid(axis='y', alpha=0.3)

    fig.tight_layout()
    fig.savefig('upcall-counters.pdf')
    plt.close(fig)
    print('wrote upcall-counters.pdf')
