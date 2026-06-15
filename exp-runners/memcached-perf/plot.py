#!/usr/bin/python3

import os
import numpy as np
import pandas as pd
import matplotlib.pyplot as plt

SYSTEMS = ['baseline', 'upcall']
ITERS = [1, 2, 3, 4, 5]
CDF_POINTS = 2000
COLORS = {'baseline': 'tab:blue', 'upcall': 'tab:orange'}


def load_latencies(path):
    # Two-column text: timestamp latency_µs — read only the latency column.
    return pd.read_csv(path, sep=' ', header=None, usecols=[1],
                       dtype=np.float32).to_numpy().ravel()


fig, ax = plt.subplots()
any_data = False

for system in SYSTEMS:
    samples = []
    for it in ITERS:
        path = f'mutilate-{system}-{it}.stats'
        if not os.path.exists(path):
            continue
        print(f'loading {path} …', flush=True)
        samples.append(load_latencies(path))

    if not samples:
        print(f'no stats files found for {system}, skipping')
        continue

    any_data = True
    lat = np.concatenate(samples)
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
    print('no data found')
else:
    ax.set_xlabel('Read latency (µs)')
    ax.set_ylabel('Cumulative probability')
    ax.set_title('Latency CDF — baseline vs upcall')
    ax.legend()
    plt.tight_layout()
    plt.savefig('cdf-comparison.pdf')
    plt.close()
    print('wrote cdf-comparison.pdf')
