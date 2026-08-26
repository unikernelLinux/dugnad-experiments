#!/usr/bin/python3

import glob
import re
import sys

import pandas as pd
import matplotlib.pyplot as plt

DEFAULT_BATCH_SIZES = [4, 8, 16, 32, 64, 128]
BATCH_SIZES = [int(value) for value in sys.argv[1:]] or DEFAULT_BATCH_SIZES

# One line per --scan QPS point, e.g.:
#   read      123.4   45.6   50.1   60.2   70.3  200.1  250.4  300.5   498234.5   500000
# Columns: tag avg min 1st 5th 10th 90th 95th 99th qps target — see
# ConnectionStats::print_stats / mutilate.cc's --scan loop.
ROW_RE = re.compile(
    r'^read\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+'
    r'([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+(\d+)\s*$'
)
COLUMNS = ['avg', 'min', 'p1', 'p5', 'p10', 'p90', 'p95', 'p99', 'qps', 'target']


def load_scan_points(batch_size):
    rows = []
    for path in sorted(glob.glob(f'mutilate-upcall-{batch_size}-*.out')):
        print(f'loading {path} …', flush=True)
        with open(path) as f:
            for line in f:
                m = ROW_RE.match(line)
                if m:
                    rows.append([float(g) for g in m.groups()])
    return pd.DataFrame(rows, columns=COLUMNS) if rows else None


fig, ax_latency = plt.subplots()
ax_qps = ax_latency.twinx()
any_data = False

for color_index, batch_size in enumerate(BATCH_SIZES):
    df = load_scan_points(batch_size)
    if df is None:
        print(f'no scan output found for batch {batch_size}, skipping')
        continue

    any_data = True
    # Average across iterations at each target (requested) QPS point.
    grouped = df.groupby('target')[['qps', 'p99']].mean().sort_index()

    color = f'C{color_index}'
    ax_latency.plot(grouped.index / 1e6, grouped['p99'], marker='o',
                     color=color, linestyle='-', linewidth=1.5,
                     label=f'batch {batch_size} p99 latency')
    ax_qps.plot(grouped.index / 1e6, grouped['qps'] / 1e6, marker='s',
                color=color, linestyle='--', linewidth=1.5,
                label=f'batch {batch_size} achieved QPS')

if not any_data:
    print('no data found')
else:
    ax_latency.set_xlabel('Requested QPS, target (in Millions)')
    ax_latency.set_ylabel('p99 read latency (µs)')
    ax_qps.set_ylabel('Achieved QPS (in Millions)')
    ax_latency.set_title('Upcall batch size: latency and achieved throughput vs. requested load')

    handles1, labels1 = ax_latency.get_legend_handles_labels()
    handles2, labels2 = ax_qps.get_legend_handles_labels()
    ax_latency.legend(handles1 + handles2, labels1 + labels2, fontsize='small')

    plt.tight_layout()
    plt.savefig('batch-qps-latency.pdf')
    plt.close()
    print('wrote batch-qps-latency.pdf')
