#!/usr/bin/python3

import os
import numpy as np
import pandas as pd
import matplotlib.pyplot as plt

SYSTEMS = ['baseline-static', 'baseline-shared', 'baseline-cgroup', 'upcall']
ITERS = [1, 2, 3]
INSTANCES = ['a', 'b']
CDF_POINTS = 2000
COLORS = {
    'baseline-static': 'tab:blue',
    'baseline-shared': 'tab:green',
    'baseline-cgroup': 'tab:purple',
    'upcall': 'tab:orange',
}


def load_latencies(path):
    # Two-column text: timestamp latency_µs — read only the latency column.
    return pd.read_csv(path, sep=' ', header=None, usecols=[1],
                       dtype=np.float32).to_numpy().ravel()


for instance in INSTANCES:
    fig, ax = plt.subplots()
    any_data = False

    for system in SYSTEMS:
        samples = []
        for it in ITERS:
            path = f'mutilate-{system}-{it}-{instance}.stats'
            if not os.path.exists(path):
                continue
            print(f'loading {path} …', flush=True)
            samples.append(load_latencies(path))

        if not samples:
            print(f'no stats files found for {system}/{instance}, skipping')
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
        print(f'no data found for instance {instance}')
        plt.close(fig)
        continue

    ax.set_xlabel('Read latency (µs)')
    ax.set_ylabel('Cumulative probability')
    ax.set_title(f'Latency CDF — instance {instance} — co-tenancy comparison')
    ax.legend(fontsize='small')
    plt.tight_layout()
    outname = f'cdf-comparison-{instance}.pdf'
    plt.savefig(outname)
    plt.close(fig)
    print(f'wrote {outname}')
