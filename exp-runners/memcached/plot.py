#!/usr/bin/python3

import os
import numpy as np
import matplotlib.pyplot as plt

SYSTEMS = ['baseline', 'upcall']
ITERS = [1, 2, 3, 4, 5]

# Number of quantile points used to draw the CDF curve
CDF_POINTS = 2000


def load_latencies(path):
    """Read the latency column (µs) from a mutilate stats file (timestamp latency)."""
    return np.loadtxt(path, usecols=1, dtype=np.float32)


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

    lat = np.concatenate(samples)
    quantiles = np.linspace(0, 1, CDF_POINTS)
    cdf_vals = np.quantile(lat, quantiles)

    avg_val = lat.mean()
    p99_val = np.quantile(lat, 0.99)

    fig, ax = plt.subplots()
    ax.plot(cdf_vals, quantiles, linewidth=1.5)
    ax.axvline(avg_val, linestyle='--', color='tab:orange',
               label=f'avg = {avg_val:.1f} µs')
    ax.axvline(p99_val, linestyle=':', color='tab:red',
               label=f'p99 = {p99_val:.1f} µs')

    ax.set_xlabel('Read latency (µs)')
    ax.set_ylabel('Cumulative probability')
    ax.set_title(f'Latency CDF — {system}')
    ax.legend()
    plt.tight_layout()
    plt.savefig(f'cdf-{system}.pdf')
    plt.close()
    print(f'wrote cdf-{system}.pdf')
