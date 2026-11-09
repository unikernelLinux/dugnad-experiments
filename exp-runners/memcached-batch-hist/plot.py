#!/usr/bin/python3
#
# Upcall completion-batch-size histogram vs QPS (single-app performance
# sweep, upcall only -- baseline isn't linked against libupcall). Reads per
# iteration/QPS level:
#   batchhist-<iter>-<qps>.txt   libupcall UPCALL_BATCH_CTL dump
#                                ("=batch size count" section, linear
#                                buckets 0..batch_size; also "=utime"/
#                                "=ktime" log2(ns) sections, unused here)
#   mutilate-<iter>-<qps>.out    achieved QPS, for the x-axis sanity check

import glob
import os
import re
import sys

import numpy as np
import pandas as pd
import matplotlib.pyplot as plt

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..', 'common'))
from plotstyle import style  # noqa: E402

ITERS = [1, 2, 3]
QPS_SCAN_MIN, QPS_SCAN_MAX, QPS_SCAN_STEP = 80000, 1600000, 80000
QPS_LEVELS = list(range(QPS_SCAN_MIN, QPS_SCAN_MAX + 1, QPS_SCAN_STEP))

TOTAL_QPS_RE = re.compile(r'Total QPS = ([\d.]+)')


def load_achieved_qps(it, qps):
    path = f'mutilate-{it}-{qps}.out'
    if not os.path.exists(path):
        return np.nan
    for line in open(path):
        m = TOTAL_QPS_RE.search(line)
        if m:
            return float(m.group(1))
    return np.nan


def parse_sections(path):
    """Same dump shape as memcached-txlat-sweep.sh's plot.py parses."""
    sect, cur = {}, None
    if not os.path.exists(path):
        return sect
    for ln in open(path):
        ln = ln.strip()
        if ln.startswith('='):
            cur = ln[1:].split()[0]
            sect[cur] = []
        elif cur and ln:
            p = ln.split()
            if len(p) == 2 and p[0].isdigit() and p[1].isdigit():
                sect[cur].append((int(p[0]), int(p[1])))
    for k in sect:
        sect[k].sort()
    return sect


def pmf(buckets, n_buckets):
    """Dense array of length n_buckets from sparse (bucket, count) pairs."""
    arr = np.zeros(n_buckets)
    for b, c in buckets:
        if b < n_buckets:
            arr[b] = c
    return arr


def pctile_linear(counts, p):
    total = counts.sum()
    if total == 0:
        return np.nan
    thresh, c = p * total, 0.0
    for b, cnt in enumerate(counts):
        c += cnt
        if c >= thresh:
            return b
    return len(counts) - 1


# Size the dense array off the highest batch-size bucket seen anywhere in
# the sweep -- buckets are 1-indexed batch sizes, not a dense 0..count
# range, and a low-QPS level's dump can legitimately top out lower than a
# high-QPS level's.
max_bucket = -1
for f in glob.glob('batchhist-*-*.txt'):
    sect = parse_sections(f)
    buckets = sect.get('batch', [])
    if buckets:
        max_bucket = max(max_bucket, buckets[-1][0])

if max_bucket < 0:
    print('No batchhist-*.txt files found (or none had a "batch size" '
          'section) -- nothing to plot.')
    raise SystemExit(0)

n_buckets = max_bucket + 1

rows = []
pmfs = {}  # qps -> summed counts array across iters
for qps in QPS_LEVELS:
    summed = np.zeros(n_buckets)
    achieved = []
    for it in ITERS:
        sect = parse_sections(f'batchhist-{it}-{qps}.txt')
        summed += pmf(sect.get('batch', []), n_buckets)
        achieved.append(load_achieved_qps(it, qps))
    pmfs[qps] = summed
    total = summed.sum()
    mean_batch = (np.arange(n_buckets) * summed).sum() / total if total else np.nan
    rows.append({
        'qps': qps,
        'achieved_qps': np.nanmean(achieved),
        'n_batches': total,
        'mean_batch': mean_batch,
        'p50_batch': pctile_linear(summed, 0.50),
        'p99_batch': pctile_linear(summed, 0.99),
        'max_batch': n_buckets - 1,
    })

df = pd.DataFrame(rows)

fig, axes = plt.subplots(1, 2, figsize=(16, 6))

ax = axes[0]
for i, (col, lbl) in enumerate([('mean_batch', 'mean'), ('p50_batch', 'p50'), ('p99_batch', 'p99')]):
    color, marker = style(i)
    ax.plot(df['qps'] / 1e6, df[col], marker=marker, color=color, label=lbl)
ax.set_xlabel('Requested QPS (M)')
ax.set_ylabel('Completion batch size')
ax.set_title('Upcall completion-batch size vs QPS')
ax.legend(fontsize='small')

# Heatmap: normalized PMF (rows=QPS level, cols=batch size bucket), so the
# whole sweep's distribution shift is visible in one panel.
ax = axes[1]
mat = np.array([pmfs[q] / pmfs[q].sum() if pmfs[q].sum() else pmfs[q]
                for q in QPS_LEVELS])
im = ax.imshow(mat, aspect='auto', origin='lower',
               extent=[0, n_buckets - 1, QPS_LEVELS[0] / 1e6, QPS_LEVELS[-1] / 1e6],
               cmap='viridis')
ax.set_xlabel('Completion batch size')
ax.set_ylabel('Requested QPS (M)')
ax.set_title('Batch-size PMF across the QPS sweep')
fig.colorbar(im, ax=ax, label='fraction of completions')

fig.suptitle('Upcall completion-batch-size histogram -- single-app QPS sweep')
plt.tight_layout()
plt.savefig('batch-hist-vs-qps.pdf')
plt.close()
print('wrote batch-hist-vs-qps.pdf')

print()
print(df.to_string(index=False))


# --- Per-manager event-placement counters (upcall only) ---
#
# Reads mgrstats-<iter>-<qps>.txt: a dump of
# /sys/kernel/debug/upcall/managers/<id> ("local"/"remote_not_ours"/
# "remote_full"/"place_lost", each a running total since manager creation).
# The counters have no reset, so each level's own contribution is the delta
# against the previous cumulative snapshot -- mgrstats-<iter>-0.txt (taken
# before the first level ran) is that delta's zero point.
MGR_COUNTERS = ['local', 'remote_not_ours', 'remote_full', 'place_lost']


def parse_mgrstats(path):
    counters = {}
    if not os.path.exists(path):
        return counters
    for ln in open(path):
        p = ln.split()
        if len(p) == 2 and p[1].isdigit():
            counters[p[0]] = int(p[1])
    return counters


mgr_rows = []
for it in ITERS:
    prev = parse_mgrstats(f'mgrstats-{it}-0.txt')
    if not prev:
        continue
    for qps in QPS_LEVELS:
        cur = parse_mgrstats(f'mgrstats-{it}-{qps}.txt')
        if not cur:
            break
        mgr_rows.append({'iter': it, 'qps': qps,
                          **{k: cur.get(k, 0) - prev.get(k, 0) for k in MGR_COUNTERS}})
        prev = cur

if not mgr_rows:
    print('No mgrstats-*.txt files found -- skipping per-manager placement plot.')
else:
    mgr_df = pd.DataFrame(mgr_rows)
    grouped = mgr_df.groupby('qps')[MGR_COUNTERS].sum().reset_index()
    grouped['total'] = grouped[MGR_COUNTERS].sum(axis=1)

    fig, axes = plt.subplots(1, 2, figsize=(16, 6))

    ax = axes[0]
    for i, k in enumerate(MGR_COUNTERS):
        color, marker = style(i)
        ax.plot(grouped['qps'] / 1e6, grouped[k], marker=marker, color=color, label=k)
    ax.set_yscale('log')
    ax.set_xlabel('Requested QPS (M)')
    ax.set_ylabel('events this level, summed across iters (log)')
    ax.set_title('Upcall event-placement counters vs QPS')
    ax.legend(fontsize='small')

    # Stacked fraction of placement outcomes per level -- local is the
    # design-intent path (delivered to a core the manager already owns);
    # the other three are all some form of fallback/miss.
    ax = axes[1]
    frac = grouped[MGR_COUNTERS].div(grouped['total'].replace(0, np.nan), axis=0)
    bar_width = QPS_SCAN_STEP / 1e6 * 0.8
    bottom = np.zeros(len(grouped))
    for k in MGR_COUNTERS:
        vals = frac[k].fillna(0).to_numpy()
        ax.bar(grouped['qps'] / 1e6, vals, bottom=bottom, width=bar_width, label=k)
        bottom += vals
    ax.set_xlabel('Requested QPS (M)')
    ax.set_ylabel('fraction of placement events')
    ax.set_title('Placement outcome mix vs QPS')
    ax.legend(fontsize='small')

    fig.suptitle('Upcall per-manager event-placement counters -- single-app QPS sweep')
    plt.tight_layout()
    plt.savefig('mgrstats-vs-qps.pdf')
    plt.close()
    print('wrote mgrstats-vs-qps.pdf')

    print()
    print(grouped.to_string(index=False))
