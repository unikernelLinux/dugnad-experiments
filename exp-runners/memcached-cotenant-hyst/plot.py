#!/usr/bin/python3
#
# Steal hold-down sweep. Per swept window value <hold> (ns):
#   core-<hold>.stats            core-sample.sh ownership snapshots (thrash)
#   mutilate-upcall-<hold>-{a,b}.out   throughput + p99 per instance
#   steal-age-<hold>.txt         age-at-steal histogram + committed/deferred,
#                                first line echoes the steal_hold_ns in effect
#
# Thrash = core-ownership transitions/s. The age-at-steal distribution answers
# the timescale question: how long a core sits idle before it's stolen, hence
# what hold window could ever matter. steals_deferred shows whether the gate
# fired at all; the "steal_hold_ns" line verifies the knob was actually applied.

import glob
import os
import re
import sys

import numpy as np
import pandas as pd
import matplotlib.pyplot as plt

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..', 'common'))
from plotstyle import style  # noqa: E402

# ascii vs binary wire protocol -- kept as fully separate analyses/plots
# (separate output files per protocol), not overlaid, so a protocol-driven
# shift in the sweep itself isn't visually muddled together with it.
PROTOCOLS = ['ascii', 'binary']
CORE_SAMPLE_INTERVAL = 2

READ_ROW_RE = re.compile(
    r'^read\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+'
    r'([\d.]+)\s+([\d.]+)\s+([\d.]+)\s*$')
TOTAL_QPS_RE = re.compile(r'Total QPS = ([\d.]+)')


def load_mutilate(path):
    if not os.path.exists(path):
        return np.nan, np.nan
    p99 = qps = np.nan
    for line in open(path):
        m = READ_ROW_RE.match(line)
        if m:
            p99 = float(m.group(8))
        m = TOTAL_QPS_RE.search(line)
        if m:
            qps = float(m.group(1))
    return qps, p99


def load_thrash(hold, protocol):
    path = f'core-{hold}-{protocol}.stats'
    if not os.path.exists(path):
        return np.nan
    samples, cur = [], None
    for ln in open(path):
        ln = ln.strip()
        if ln.startswith('T '):
            if cur is not None:
                samples.append(cur)
            cur = {}
        elif cur is not None:
            m = re.match(r'^cpu\s+(\d+):\s+(free|mgr\s+\d+)', ln)
            if m:
                cur[int(m.group(1))] = m.group(2).replace(' ', '')
    if cur is not None:
        samples.append(cur)
    if len(samples) < 2:
        return np.nan
    tr = sum(a.get(c) != b.get(c)
             for a, b in zip(samples, samples[1:]) for c in set(a) | set(b))
    span = (len(samples) - 1) * CORE_SAMPLE_INTERVAL
    return tr / span if span else np.nan


def pctile(buckets, total, p):
    if total == 0:
        return np.nan
    thresh, c = p * total, 0
    for upper, cnt in buckets:
        c += cnt
        if c >= thresh:
            return upper
    return buckets[-1][0] if buckets else np.nan


def load_stealage(hold, protocol):
    path = f'steal-age-{hold}-{protocol}.txt'
    out = {'hold_seen': np.nan, 'committed': np.nan, 'deferred': np.nan,
           'age_p50_us': np.nan, 'age_p99_us': np.nan, 'age_max_us': np.nan,
           'buckets': []}
    if not os.path.exists(path):
        return out
    buckets = []
    for ln in open(path):
        p = ln.split()
        if len(p) == 2 and p[0] == 'steal_hold_ns':
            out['hold_seen'] = int(p[1])
        elif len(p) == 2 and p[0] == 'steals_committed':
            out['committed'] = int(p[1])
        elif len(p) == 2 and p[0] == 'steals_deferred':
            out['deferred'] = int(p[1])
        elif len(p) == 2 and p[0].isdigit() and p[1].isdigit():
            buckets.append((int(p[0]), int(p[1])))
    buckets.sort()
    total = sum(c for _, c in buckets)
    if total:
        out['age_p50_us'] = pctile(buckets, total, 0.50) / 1e3
        out['age_p99_us'] = pctile(buckets, total, 0.99) / 1e3
        out['age_max_us'] = buckets[-1][0] / 1e3
    out['buckets'] = buckets
    return out


for protocol in PROTOCOLS:
    holds = sorted(int(re.search(rf'core-(\d+)-{protocol}\.stats', p).group(1))
                   for p in glob.glob(f'core-*-{protocol}.stats'))
    if not holds:
        holds = sorted(int(re.search(rf'steal-age-(\d+)-{protocol}\.txt', p).group(1))
                       for p in glob.glob(f'steal-age-*-{protocol}.txt'))
    if not holds:
        print(f'no data found for {protocol}')
        continue

    rows, ages = [], {}
    for h in holds:
        qa, pa = load_mutilate(f'mutilate-upcall-{h}-{protocol}-a.out')
        qb, pb = load_mutilate(f'mutilate-upcall-{h}-{protocol}-b.out')
        sa = load_stealage(h, protocol)
        ages[h] = sa['buckets']
        rows.append({
            'hold_ns': h, 'hold_us': h / 1e3, 'hold_seen_ns': sa['hold_seen'],
            'thrash_per_s': load_thrash(h, protocol),
            'agg_qps': (0 if np.isnan(qa) else qa) + (0 if np.isnan(qb) else qb),
            'p99_a': pa, 'p99_b': pb,
            'committed': sa['committed'], 'deferred': sa['deferred'],
            'age_p50_us': sa['age_p50_us'], 'age_p99_us': sa['age_p99_us'],
            'age_max_us': sa['age_max_us'],
        })
    df = pd.DataFrame(rows).sort_values('hold_ns')
    x = df['hold_us']

    fig, axes = plt.subplots(2, 2, figsize=(15, 10))
    axes = axes.flatten()

    axes[0].plot(x, df['thrash_per_s'], marker='o', color='tab:red')
    axes[0].set_title('core-ownership transitions / s (thrash)')
    axes[0].set_xlabel('steal hold-down window (µs)'); axes[0].set_ylabel('transitions/s')

    axes[1].plot(x, df['agg_qps'] / 1e6, marker='o', color='tab:green')
    axes[1].set_title('aggregate throughput (A+B)')
    axes[1].set_xlabel('steal hold-down window (µs)'); axes[1].set_ylabel('QPS (M)')

    color, marker = style(0)
    axes[2].plot(x, df['p99_a'], marker=marker, color=color, label='A p99')
    color, marker = style(1)
    axes[2].plot(x, df['p99_b'], marker=marker, color=color, label='B p99')
    axes[2].set_title('per-instance p99 latency')
    axes[2].set_xlabel('steal hold-down window (µs)'); axes[2].set_ylabel('p99 (µs)')
    axes[2].legend()

    # The key panel: age-at-steal distribution for the eager (smallest) window --
    # how long cores sit idle before being stolen, i.e. the timescale a hold must
    # reach to matter. Cumulative share of steals vs age.
    base = holds[0]
    bk = ages.get(base, [])
    if bk:
        tot = sum(c for _, c in bk)
        xs = [u / 1e3 for u, _ in bk]                 # upper_ns -> µs
        cum = np.cumsum([c for _, c in bk]) / tot
        axes[3].step(xs, cum, where='post', marker='o')
        axes[3].set_xscale('log')
        axes[3].set_title(f'age-at-steal CDF (window={base/1e3:.0f} µs, eager)')
        axes[3].set_xlabel('core idle time before steal (µs, log)')
        axes[3].set_ylabel('cumulative share of steals')
        for w in df['hold_us']:
            if w > 0:
                axes[3].axvline(w, color='0.8', linewidth=0.8)
    else:
        axes[3].axis('off')
        axes[3].text(0.1, 0.5, 'no steal-age data', family='monospace')

    fig.suptitle(f'Steal hold-down sweep — thrash, throughput, latency, and steal timescale ({protocol})')
    plt.tight_layout()
    outname = f'hyst-sweep-{protocol}.pdf'
    plt.savefig(outname)
    plt.close(fig)
    print(f'wrote {outname}')
    print()
    cols = ['hold_ns', 'hold_seen_ns', 'thrash_per_s', 'agg_qps', 'p99_a', 'p99_b',
            'committed', 'deferred', 'age_p50_us', 'age_p99_us', 'age_max_us']
    print(f'--- {protocol} ---')
    print(df[cols].to_string(index=False))
