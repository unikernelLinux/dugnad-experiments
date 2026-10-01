#!/usr/bin/python3

import glob
import re

import pandas as pd
import matplotlib.pyplot as plt

SYSTEMS = ['baseline', 'upcall']
COLORS = {'baseline': 'tab:blue', 'upcall': 'tab:orange'}

# One line per --scan QPS point, e.g.:
#   read      123.4   45.6   50.1   60.2   70.3  200.1  250.4  300.5   498234.5   500000
# Columns: tag avg min 1st 5th 10th 90th 95th 99th qps target — see
# ConnectionStats::print_stats / mutilate.cc's --scan loop.
ROW_RE = re.compile(
    r'^read\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+'
    r'([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+(\d+)\s*$'
)
COLUMNS = ['avg', 'min', 'p1', 'p5', 'p10', 'p90', 'p95', 'p99', 'qps', 'target']


def load_scan_points(system):
    rows = []
    for path in sorted(glob.glob(f'mutilate-{system}-*.out')):
        print(f'loading {path} …', flush=True)
        with open(path) as f:
            for line in f:
                m = ROW_RE.match(line)
                if m:
                    rows.append([float(g) for g in m.groups()])
    return pd.DataFrame(rows, columns=COLUMNS) if rows else None


fig, ax_latency = plt.subplots()
any_data = False

for system in SYSTEMS:
    df = load_scan_points(system)
    if df is None:
        print(f'no scan output found for {system}, skipping')
        continue

    any_data = True
    # Mean/std of 'avg' and mean of 'p99' across the ITERS repeats at each
    # target (requested) QPS point -- std is across iterations (run-to-run
    # variability of the mean), not per-request latency variability within
    # a run, since mutilate's --scan summary line carries no per-request
    # std-dev column and --scan/--save are mutually exclusive (so raw
    # per-request samples aren't available from this benchmark invocation).
    grouped = df.groupby('target').agg(
        avg_mean=('avg', 'mean'),
        avg_std=('avg', 'std'),
        p99_mean=('p99', 'mean'),
    ).sort_index()

    color = COLORS[system]
    x = grouped.index / 1e6

    ax_latency.plot(x, grouped['p99_mean'], marker='o', color=color,
                     linestyle='-', linewidth=1.5, label=f'{system} p99 latency')
    ax_latency.plot(x, grouped['avg_mean'], marker='s', color=color,
                     linestyle='--', linewidth=1.5, alpha=0.8,
                     label=f'{system} mean latency')
    ax_latency.fill_between(x, grouped['avg_mean'] - grouped['avg_std'],
                             grouped['avg_mean'] + grouped['avg_std'],
                             color=color, alpha=0.15)

if not any_data:
    print('no data found')
else:
    ax_latency.set_xlabel('Requested QPS, target (in Millions)')
    ax_latency.set_ylabel('Read latency (µs)')
    ax_latency.set_title('Latency vs. requested load — baseline vs upcall\n'
                          '(mean ±1 std dev across iterations, and p99)')
    ax_latency.legend(fontsize='small')
    ax_latency.set_ybound(lower=0, upper=2000)

    plt.axhline(y=1500, color='r', linestyle='--')
    plt.tight_layout()
    plt.savefig('qps-latency.pdf')
    plt.close()
    print('wrote qps-latency.pdf')
