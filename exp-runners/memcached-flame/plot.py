#!/usr/bin/python3

import os
import numpy as np
import pandas as pd
import matplotlib.pyplot as plt

SYSTEMS = ['baseline', 'upcall', 'baseline-evict', 'upcall-evict']
# ascii vs binary wire protocol -- kept as fully separate plots (separate
# output files), not overlaid, so a protocol-driven shift in the
# baseline/upcall comparison itself isn't visually muddled together with it.
PROTOCOLS = ['ascii', 'binary']
CDF_POINTS = 2000
COLORS = {'baseline': 'tab:blue', 'upcall': 'tab:orange',
          'baseline-evict': 'tab:purple', 'upcall-evict': 'tab:red'}

# Mirrors memcached-flame.sh's own LOAD_LEVEL_PCTS/WARMUP_TIME.
LOAD_LEVEL_PCTS = [25, 50, 75, 90, 95, 100]
WARMUP_TIME = 0


def load_latencies(path):
    # Two-column text: timestamp_s latency_µs. perf started only after
    # WARMUP_TIME, but mutilate's --save capture runs the full
    # WARMUP_TIME+BENCH_TIME window, so the pre-warmup samples here still
    # need dropping by timestamp, same as memcached.sh.
    df = pd.read_csv(path, sep=' ', header=None, names=['t', 'latency'],
                      dtype=np.float32)
    df = df[df['t'] >= WARMUP_TIME]
    return df['latency'].to_numpy()


for protocol in PROTOCOLS:
    for pct in LOAD_LEVEL_PCTS:
        fig, ax = plt.subplots()
        any_data = False

        for system in SYSTEMS:
            # memcached-flame is single-pass (no ITERS), unlike memcached:
            # one mutilate-{system}-{protocol}-p{pct}.stats file per
            # system/protocol/level, no iteration suffix.
            path = f'mutilate-{system}-{protocol}-p{pct}.stats'
            if not os.path.exists(path):
                print(f'no stats file found for {system}/{protocol}/p{pct}, skipping')
                continue

            print(f'loading {path} …', flush=True)
            lat = load_latencies(path)
            if lat.size == 0:
                continue
            any_data = True
            quantiles = np.linspace(0, 1, CDF_POINTS)
            cdf_vals = np.quantile(lat, quantiles)
            avg_val = float(lat.mean())
            p99_val = float(np.quantile(lat, 0.99))

            color = COLORS[system]
            ax.plot(cdf_vals, quantiles, color=color, linewidth=1.5, label=system)
            ax.axvline(avg_val, color=color, linestyle='--', alpha=0.7,
                       label=f'{system} avg = {avg_val:.1f} µs')
            ax.axvline(p99_val, color=color, linestyle=':', alpha=0.7,
                       label=f'{system} p99 = {p99_val:.1f} µs')

        if not any_data:
            print(f'no data found for {protocol}/p{pct}')
            plt.close(fig)
            continue

        ax.set_xlabel('Read latency (µs)')
        ax.set_ylabel('Cumulative probability')
        ax.set_title(f'Latency CDF — baseline vs upcall ({protocol}, {pct}% load)')
        ax.legend()
        plt.tight_layout()
        outname = f'cdf-comparison-{protocol}-p{pct}.pdf'
        plt.savefig(outname)
        plt.close(fig)
        print(f'wrote {outname}')
