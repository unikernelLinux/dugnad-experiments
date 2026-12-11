#!/usr/bin/env python3
"""Parse and analyze a libdugnad DUGNAD_BATCH_STATS CSV.

CSV format (one row per worker per sampling interval, per-interval deltas):
    time_ms,worker,submits,h0,h1,...,h{batch_size}
"""

import argparse
import sys

import numpy as np
import pandas as pd


def load(path):
    df = pd.read_csv(path)
    hist_cols = [c for c in df.columns if c.startswith('h')]
    hist_cols.sort(key=lambda c: int(c[1:]))
    return df, hist_cols


def bucket_values(hist_cols):
    return np.array([int(c[1:]) for c in hist_cols])


def overall_stats(df, hist_cols):
    buckets = bucket_values(hist_cols)
    counts = df[hist_cols].sum().to_numpy()
    total = counts.sum()
    if total == 0:
        return None

    mean = (buckets * counts).sum() / total
    cum = np.cumsum(counts) / total
    median = buckets[np.searchsorted(cum, 0.5)]
    p90 = buckets[np.searchsorted(cum, 0.9)]
    p99 = buckets[np.searchsorted(cum, 0.99)]
    max_nonzero = buckets[counts > 0].max() if (counts > 0).any() else 0

    return {
        'total_submits': int(df['submits'].sum()),
        'total_hist_samples': int(total),
        'workers': df['worker'].nunique(),
        'duration_s': (df['time_ms'].max() - df['time_ms'].min()) / 1000,
        'mean': mean,
        'median': int(median),
        'p90': int(p90),
        'p99': int(p99),
        'max_nonzero': int(max_nonzero),
        'batch_size': int(buckets.max()),
    }


def print_summary(stats):
    if stats is None:
        print('no histogram samples found')
        return
    print(f"workers={stats['workers']}  duration={stats['duration_s']:.1f}s  "
          f"batch_size={stats['batch_size']}")
    print(f"total submits={stats['total_submits']:,}  "
          f"hist samples={stats['total_hist_samples']:,}")
    print(f"mean={stats['mean']:.2f}  median={stats['median']}  "
          f"p90={stats['p90']}  p99={stats['p99']}  max_nonzero={stats['max_nonzero']}")


def print_distribution(df, hist_cols):
    counts = df[hist_cols].sum()
    total = counts.sum()
    print(f"\n{'bucket':>6} {'count':>14} {'pct':>8}")
    for c in hist_cols:
        if counts[c] == 0:
            continue
        print(f"{c:>6} {int(counts[c]):>14,} {100*counts[c]/total:>7.3f}%")


def print_over_time(df, hist_cols, window_ms):
    buckets = bucket_values(hist_cols)
    df = df.copy()
    df['window'] = (df['time_ms'] // window_ms).astype(int)

    print(f"\n{'window':>6} {'t_start_s':>10} {'submits':>12} "
          f"{'mean':>6} {'median':>6} {'p90':>6} {'max_nz':>7}")
    for w, g in df.groupby('window'):
        counts = g[hist_cols].sum().to_numpy()
        total = counts.sum()
        if total == 0:
            continue
        mean = (buckets * counts).sum() / total
        cum = np.cumsum(counts) / total
        median = buckets[np.searchsorted(cum, 0.5)]
        p90 = buckets[np.searchsorted(cum, 0.9)]
        max_nz = buckets[counts > 0].max() if (counts > 0).any() else 0
        t_start = w * window_ms / 1000
        print(f"{w:>6} {t_start:>10.1f} {int(g['submits'].sum()):>12,} "
              f"{mean:>6.2f} {int(median):>6} {int(p90):>6} {int(max_nz):>7}")


def print_per_worker(df, hist_cols):
    buckets = bucket_values(hist_cols)
    print(f"\n{'worker':>6} {'submits':>12} {'mean':>6} {'median':>6} {'p90':>6}")
    for w, g in df.groupby('worker'):
        counts = g[hist_cols].sum().to_numpy()
        total = counts.sum()
        if total == 0:
            continue
        mean = (buckets * counts).sum() / total
        cum = np.cumsum(counts) / total
        median = buckets[np.searchsorted(cum, 0.5)]
        p90 = buckets[np.searchsorted(cum, 0.9)]
        print(f"{w:>6} {int(g['submits'].sum()):>12,} {mean:>6.2f} "
              f"{int(median):>6} {int(p90):>6}")


def make_plots(df, hist_cols, window_ms, out_prefix):
    import matplotlib.pyplot as plt

    buckets = bucket_values(hist_cols)

    # Mean batch size over time.
    dfw = df.copy()
    dfw['window'] = (dfw['time_ms'] // window_ms).astype(int)
    rows = []
    for w, g in dfw.groupby('window'):
        counts = g[hist_cols].sum().to_numpy()
        total = counts.sum()
        if total == 0:
            continue
        rows.append((w * window_ms / 1000, (buckets * counts).sum() / total))
    if rows:
        t, mean = zip(*rows)
        fig, ax = plt.subplots()
        ax.plot(t, mean, marker='o', linewidth=1.5)
        ax.set_xlabel('Time (s)')
        ax.set_ylabel('Mean completions per submit')
        ax.set_title('Completion batch size over time')
        plt.tight_layout()
        fig.savefig(f'{out_prefix}-over-time.pdf')
        plt.close(fig)
        print(f'wrote {out_prefix}-over-time.pdf')

    # Overall distribution.
    counts = df[hist_cols].sum().to_numpy()
    total = counts.sum()
    if total > 0:
        fig, ax = plt.subplots()
        ax.bar(buckets, 100 * counts / total)
        ax.set_xlabel('Completions returned')
        ax.set_ylabel('% of submits')
        ax.set_title('Completion batch size distribution')
        plt.tight_layout()
        fig.savefig(f'{out_prefix}-distribution.pdf')
        plt.close(fig)
        print(f'wrote {out_prefix}-distribution.pdf')


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('csv', help='DUGNAD_BATCH_STATS CSV path')
    ap.add_argument('--window-ms', type=int, default=60000,
                     help='window size for the over-time breakdown (default 60000)')
    ap.add_argument('--per-worker', action='store_true',
                     help='also print a per-worker breakdown')
    ap.add_argument('--plot', metavar='PREFIX',
                     help='write PREFIX-over-time.pdf / PREFIX-distribution.pdf')
    args = ap.parse_args()

    df, hist_cols = load(args.csv)
    if not hist_cols:
        print('no h* histogram columns found in this CSV', file=sys.stderr)
        sys.exit(1)

    print_summary(overall_stats(df, hist_cols))
    print_distribution(df, hist_cols)
    print_over_time(df, hist_cols, args.window_ms)
    if args.per_worker:
        print_per_worker(df, hist_cols)
    if args.plot:
        make_plots(df, hist_cols, args.window_ms, args.plot)


if __name__ == '__main__':
    main()
