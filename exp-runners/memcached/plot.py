#!/usr/bin/python3

import glob
import re

import numpy as np
import pandas as pd
import matplotlib.pyplot as plt

SYSTEMS = ['baseline', 'upcall', 'baseline-evict', 'upcall-evict']
# ascii vs binary wire protocol -- kept as fully separate plots (separate
# output files), not overlaid, so a protocol-driven shift in the
# baseline/upcall comparison itself isn't visually muddled together with it.
PROTOCOLS = ['ascii', 'binary']
COLORS = {'baseline': 'tab:blue', 'upcall': 'tab:orange',
          'baseline-evict': 'tab:purple', 'upcall-evict': 'tab:red'}

# Mirrors memcached.sh's own WARMUP_TIME -- samples before this cutoff (by
# the .stats file's own timestamp column) are the open-loop queue settling
# at this level's target rate, not steady state, so they're dropped here
# rather than at capture time: this cutoff can be revisited and replotted
# without rerunning the experiment.
WARMUP_TIME = 0

# System names can contain '-' (upcall-evict); the protocol cannot.
FILENAME_RE = re.compile(r'^mutilate-([a-z-]+)-([a-z]+)-(\d+)-(\d+)\.stats$')


def load_latencies(path):
    # Two-column text: timestamp_s latency_µs.
    return pd.read_csv(path, sep=' ', header=None, names=['t', 'latency'],
                        dtype=np.float32)


def discover_qps_levels(system, protocol):
    # Filenames: mutilate-{system}-{protocol}-{iter}-{qps}.stats
    levels = set()
    for path in glob.glob(f'mutilate-{system}-{protocol}-*-*.stats'):
        m = FILENAME_RE.match(path)
        if m and m.group(1) == system and m.group(2) == protocol:
            levels.add(int(m.group(4)))
    return sorted(levels)


def load_level(system, protocol, qps):
    # One row per iteration: mean/p99 computed directly from that
    # iteration's raw per-request samples (post-warmup), not from
    # mutilate's own summary -- --scan's aggregated percentile line is
    # exactly what this experiment moved away from (see memcached.sh).
    rows = []
    for path in sorted(glob.glob(f'mutilate-{system}-{protocol}-*-{qps}.stats')):
        print(f'loading {path} …', flush=True)
        df = load_latencies(path)
        df = df[df['t'] >= WARMUP_TIME]
        if df.empty:
            continue
        rows.append({'avg': df['latency'].mean(), 'p99': df['latency'].quantile(0.99)})
    return pd.DataFrame(rows) if rows else None


for protocol in PROTOCOLS:
    fig, ax_latency = plt.subplots()
    any_data = False

    for system in SYSTEMS:
        levels = discover_qps_levels(system, protocol)
        if not levels:
            print(f'no stats files found for {system}/{protocol}, skipping')
            continue

        level_rows = []
        for qps in levels:
            per_iter = load_level(system, protocol, qps)
            if per_iter is None:
                continue
            level_rows.append({
                'target': qps,
                'avg_mean': per_iter['avg'].mean(),
                'avg_std': per_iter['avg'].std(),
                'p99_mean': per_iter['p99'].mean(),
            })
        if not level_rows:
            print(f'no usable samples (after WARMUP_TIME={WARMUP_TIME}s) for {system}/{protocol}, skipping')
            continue

        any_data = True
        # avg_std is across the ITERS repeats at each level (run-to-run
        # variability of the mean), not per-request latency variability
        # within a run -- that's a separate, real distinction worth having
        # in mind when reading the band below.
        grouped = pd.DataFrame(level_rows).set_index('target').sort_index()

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
        print(f'no data found for {protocol}')
        plt.close(fig)
        continue

    ax_latency.set_xlabel('Requested QPS, target (in Millions)')
    ax_latency.set_ylabel('Read latency (µs)')
    ax_latency.set_title(f'Latency vs. requested load — baseline vs upcall ({protocol})\n'
                          '(mean ±1 std dev across iterations, and p99)')
    ax_latency.legend(fontsize='small')
    ax_latency.set_ybound(lower=0, upper=2000)

    plt.axhline(y=1500, color='r', linestyle='--')
    plt.tight_layout()
    outname = f'qps-latency-{protocol}.pdf'
    plt.savefig(outname)
    plt.close(fig)
    print(f'wrote {outname}')
