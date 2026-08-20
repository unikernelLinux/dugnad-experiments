#!/usr/bin/python3

import os
import numpy as np
import pandas as pd
import matplotlib.pyplot as plt

SYSTEMS = ['baseline-static', 'baseline-shared', 'baseline-cgroup', 'upcall']
ITERS = [1, 2, 3]
INSTANCES = ['a', 'b']
CDF_POINTS = 2000
# Bucket width for the latency-over-time view -- independent of (and
# narrower than) OSC_HALF_PERIOD/OSC_FULL_PERIOD in memcached-cotenant.sh,
# just needs to be fine enough to resolve the oscillation shape.
TIME_BUCKET_SECONDS = 5
COLORS = {
    'baseline-static': 'tab:blue',
    'baseline-shared': 'tab:green',
    'baseline-cgroup': 'tab:purple',
    'upcall': 'tab:orange',
}
INSTANCE_COLORS = {'a': 'tab:blue', 'b': 'tab:orange'}


def load_samples(path):
    # Two-column text: timestamp_s latency_µs.
    df = pd.read_csv(path, sep=' ', header=None, names=['t', 'latency'],
                      dtype=np.float32)
    return df


def bucket_latency(df, agg='mean'):
    # Bucket samples pooled from all iterations by time-since-start, so
    # each iteration's own oscillation cycle (which restarts at t=0) lines
    # up with the others rather than drifting across a long combined axis.
    bucket = (df['t'] // TIME_BUCKET_SECONDS) * TIME_BUCKET_SECONDS
    grouped = df.groupby(bucket)['latency']
    if agg == 'p99':
        return grouped.quantile(0.99)
    return grouped.mean()


def load_all_iters(system, instance):
    frames = []
    for it in ITERS:
        path = f'mutilate-{system}-{it}-{instance}.stats'
        if not os.path.exists(path):
            continue
        print(f'loading {path} …', flush=True)
        frames.append(load_samples(path))
    return pd.concat(frames, ignore_index=True) if frames else None


# --- Latency CDF (aggregate over the whole run), one plot per instance,
# all 4 systems overlaid -- unchanged from before. ---
for instance in INSTANCES:
    fig, ax = plt.subplots()
    any_data = False

    for system in SYSTEMS:
        df = load_all_iters(system, instance)
        if df is None:
            print(f'no stats files found for {system}/{instance}, skipping')
            continue

        any_data = True
        lat = df['latency'].to_numpy()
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

# --- Latency over time, one plot per instance, all 4 systems overlaid.
# This is the plot that actually shows whether upcall tracks the
# oscillating, anti-phase load better than a fixed CPU split -- the CDF
# above pools the whole run together and hides exactly this. ---
for instance in INSTANCES:
    fig, ax = plt.subplots()
    any_data = False

    for system in SYSTEMS:
        df = load_all_iters(system, instance)
        if df is None:
            continue
        any_data = True
        p99_by_bucket = bucket_latency(df, agg='p99')
        color = COLORS[system]
        ax.plot(p99_by_bucket.index, p99_by_bucket.values, color=color,
                 linewidth=1.5, label=system)

    if not any_data:
        print(f'no data found for instance {instance} time series')
        plt.close(fig)
        continue

    ax.set_xlabel('Time since iteration start (s)')
    ax.set_ylabel(f'p99 read latency per {TIME_BUCKET_SECONDS}s bucket (µs)')
    ax.set_title(f'Latency over time — instance {instance} — co-tenancy comparison')
    ax.legend(fontsize='small')
    plt.tight_layout()
    outname = f'latency-over-time-{instance}.pdf'
    plt.savefig(outname)
    plt.close(fig)
    print(f'wrote {outname}')

# --- Instance A vs instance B, one plot per system -- verifies the
# anti-phase offset actually worked (A's peaks should line up with B's
# troughs) independent of the baseline/upcall comparison above. ---
for system in SYSTEMS:
    fig, ax = plt.subplots()
    any_data = False

    for instance in INSTANCES:
        df = load_all_iters(system, instance)
        if df is None:
            continue
        any_data = True
        mean_by_bucket = bucket_latency(df, agg='mean')
        ax.plot(mean_by_bucket.index, mean_by_bucket.values,
                 color=INSTANCE_COLORS[instance], linewidth=1.5,
                 label=f'instance {instance}')

    if not any_data:
        print(f'no data found for system {system} instance comparison')
        plt.close(fig)
        continue

    ax.set_xlabel('Time since iteration start (s)')
    ax.set_ylabel(f'mean read latency per {TIME_BUCKET_SECONDS}s bucket (µs)')
    ax.set_title(f'Instance A vs B over time — {system} (anti-phase check)')
    ax.legend(fontsize='small')
    plt.tight_layout()
    outname = f'instance-comparison-{system}.pdf'
    plt.savefig(outname)
    plt.close(fig)
    print(f'wrote {outname}')
