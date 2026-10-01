#!/usr/bin/python3
#
# Visualize the completion-batch histogram across the QPS sweep (upcall only)
# next to upcall's own p99, to see whether the batch regime (empty submits /
# small batches, the park/wake proxy) shifts in step with the p99 crossover.
#
# Each batch-upcall-<qps>.csv is one memcached process's monitor output:
#   time_ms,worker,submits,h0,h1,...,hN
# per worker per BATCH_INTERVAL_MS interval, values already per-interval deltas.
# h_b = number of upcall_submit() calls that returned b completions; submits =
# total submits that interval (== sum of h_b). Since the process also served
# the keyspace load before the benchmark, only the final BENCH_TIME_S window
# (the benchmark, right before memcached was killed) is aggregated.

import os
import re

import numpy as np
import pandas as pd
import matplotlib.pyplot as plt

# Mirror memcached-batch-sweep.sh -- keep in sync.
QPS_LEVELS = [900000, 1000000, 1100000, 1200000, 1300000, 1400000, 1500000, 1600000]
BENCH_TIME_S = 20
# A little slack so a slightly-long benchmark window isn't clipped.
WINDOW_MS = (BENCH_TIME_S + 1) * 1000

READ_ROW_RE = re.compile(
    r'^read\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+'
    r'([\d.]+)\s+([\d.]+)\s+([\d.]+)\s*$')
TOTAL_QPS_RE = re.compile(r'Total QPS = ([\d.]+)')


def load_latency(qps):
    # mutilate-upcall-<qps>.out: plain (non --scan) summary --
    # "read avg std min 5th 10th 90th 95th 99th" + a "Total QPS =" line.
    path = f'mutilate-upcall-{qps}.out'
    if not os.path.exists(path):
        return None, None
    p99 = achieved = None
    with open(path) as f:
        for line in f:
            m = READ_ROW_RE.match(line)
            if m:
                p99 = float(m.group(8))
            m = TOTAL_QPS_RE.search(line)
            if m:
                achieved = float(m.group(1))
    return p99, achieved


def load_batch(qps):
    path = f'batch-upcall-{qps}.csv'
    if not os.path.exists(path):
        print(f'no batch file for {qps}, skipping')
        return None
    df = pd.read_csv(path)
    if df.empty:
        return None

    # Restrict to the benchmark window: the last WINDOW_MS of monitor time,
    # which is the benchmark run just before memcached was killed (earlier
    # rows are the keyspace-load phase).
    tmax = df['time_ms'].max()
    df = df[df['time_ms'] >= tmax - WINDOW_MS]

    hcols = [c for c in df.columns if re.fullmatch(r'h\d+', c)]
    hcols.sort(key=lambda c: int(c[1:]))
    buckets = np.array([int(c[1:]) for c in hcols])       # completion count per bucket
    totals = df[hcols].sum().to_numpy(dtype=float)        # summed over workers+intervals
    submits = totals.sum()
    if submits <= 0:
        return None

    completions = float((buckets * totals).sum())
    nonempty = submits - totals[0]                        # h0 = empty submits
    cap = int(buckets.max())

    return {
        'qps': qps,
        'submits_per_s': submits / BENCH_TIME_S,
        'pct_empty': 100.0 * totals[0] / submits,         # h0: park/idle proxy
        'pct_single': 100.0 * (totals[1] if len(totals) > 1 else 0) / submits,
        'pct_capped': 100.0 * totals[cap] / submits,      # batch hit the cap = fully batched
        'mean_batch': completions / submits,              # includes empty submits
        'mean_batch_nonempty': completions / nonempty if nonempty > 0 else np.nan,
        'hist': totals,                                   # for the stacked distribution panel
        'buckets': buckets,
    }


rows = []
hists = {}
for qps in QPS_LEVELS:
    b = load_batch(qps)
    if b is None:
        continue
    p99, achieved = load_latency(qps)
    b['p99'] = p99 if p99 is not None else np.nan
    b['achieved_qps'] = achieved if achieved is not None else np.nan
    hists[qps] = (b.pop('buckets'), b.pop('hist'))
    rows.append(b)

if not rows:
    print('no batch data found')
    raise SystemExit(0)

df = pd.DataFrame(rows).sort_values('qps')
xq = df['qps'] / 1e6

# --- Panel figure: p99 and the batch-regime metrics vs QPS ---
metrics = [
    ('p99', 'p99 read latency (µs)'),
    ('pct_empty', 'empty submits (h0) %\n(park/idle proxy)'),
    ('pct_single', 'single-completion submits (h1) %'),
    ('mean_batch_nonempty', 'mean non-empty batch size'),
    ('mean_batch', 'mean batch size (incl. empty)'),
    ('pct_capped', 'batch-cap-sized submits %\n(fully batched)'),
]

fig, axes = plt.subplots(2, 3, figsize=(16, 9))
axes = axes.flatten()
for ax, (col, label) in zip(axes, metrics):
    ax.plot(xq, df[col], marker='o', color='tab:orange')
    ax.set_xlabel('Requested QPS (Millions)')
    ax.set_ylabel(label)
    ax.set_title(label.split('\n')[0])
fig.suptitle('Upcall completion-batch regime vs QPS (does it track the p99 hump?)')
plt.tight_layout()
plt.savefig('batch-regime-vs-qps.pdf')
plt.close()
print('wrote batch-regime-vs-qps.pdf')

# --- Stacked batch-size distribution per level (share of submits per bucket) ---
all_buckets = sorted({int(b) for bk, _ in hists.values() for b in bk})
share = []
for qps in df['qps']:
    bk, h = hists[qps]
    tot = h.sum()
    m = {int(b): v / tot for b, v in zip(bk, h)}
    share.append([m.get(b, 0.0) for b in all_buckets])
share = np.array(share)                 # rows = levels, cols = buckets

fig, ax = plt.subplots(figsize=(11, 6))
bottom = np.zeros(len(df))
cmap = plt.get_cmap('viridis', len(all_buckets))
for j, b in enumerate(all_buckets):
    ax.bar(xq, share[:, j], bottom=bottom, width=0.07,
           color=cmap(j), label=f'{b}')
    bottom += share[:, j]
ax.set_xlabel('Requested QPS (Millions)')
ax.set_ylabel('share of upcall_submit() calls')
ax.set_title('Completion-batch-size distribution vs QPS')
ax.legend(title='completions\nper submit', bbox_to_anchor=(1.01, 1), loc='upper left',
          fontsize='small', ncol=2)
plt.tight_layout()
plt.savefig('batch-distribution-vs-qps.pdf')
plt.close()
print('wrote batch-distribution-vs-qps.pdf')

# --- Correlation of each batch metric with the p99 hump across levels ---
print('\n' + df[['qps', 'achieved_qps', 'p99', 'pct_empty', 'pct_single',
                 'mean_batch_nonempty', 'mean_batch', 'pct_capped',
                 'submits_per_s']].to_string(index=False))

if df['p99'].notna().sum() > 1:
    print('\ncorrelation with p99 across QPS levels '
          f'(n={df["p99"].notna().sum()}, suggestive not conclusive):')
    corr = {}
    for col, _ in metrics:
        if col == 'p99':
            continue
        aligned = df[['p99', col]].dropna()
        corr[col] = aligned['p99'].corr(aligned[col]) if len(aligned) > 1 else np.nan
    for col, r in sorted(corr.items(), key=lambda kv: abs(kv[1]) if pd.notna(kv[1]) else -1,
                         reverse=True):
        print(f'  {col:<22} r={r:+.3f}' if pd.notna(r) else f'  {col:<22} r=n/a')
