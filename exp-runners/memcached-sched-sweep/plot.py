#!/usr/bin/python3
#
# Fair (uninstrumented) dugnad-vs-baseline p99 crossover, alongside system-wide
# TCP counter deltas per level, both systems. If retransmits / timeouts /
# out-of-order / backlog-drops rise in the crossover band, the bump is a TCP
# send/receive interaction rather than the dugnad call path.
#
# Reads: mutilate-<sys>-<qps>.out   p99 + achieved QPS
#        net-<sys>-<qps>-{pre,post}.txt   net-snap.sh (Tcp: / TcpExt: rows)

import os
import re

import numpy as np
import pandas as pd
import matplotlib.pyplot as plt

SYSTEMS = ['baseline', 'dugnad']
COLORS = {'baseline': 'tab:blue', 'dugnad': 'tab:orange'}
# Distinct marker shapes too, not just color -- readable in black and white.
MARKERS = {'baseline': 'o', 'dugnad': 's'}
QPS_LEVELS = [900000, 1000000, 1100000, 1200000, 1300000, 1400000, 1500000]
BENCH_TIME_S = 20

# Counters to delta (whichever are present). Tcp: RetransSegs; the rest TcpExt:.
COUNTERS = ['RetransSegs', 'TCPTimeouts', 'TCPLostRetransmit', 'TCPSynRetrans',
            'TCPOFOQueue', 'TCPBacklogDrop', 'TCPBacklogCoalesce']

READ_ROW_RE = re.compile(
    r'^read\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+'
    r'([\d.]+)\s+([\d.]+)\s+([\d.]+)\s*$')
TOTAL_QPS_RE = re.compile(r'Total QPS = ([\d.]+)')


def load_latency(system, qps):
    path = f'mutilate-{system}-{qps}.out'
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


def parse_counters(path):
    """Parse net-snap.sh output (paired header/value rows) into {name: int}."""
    vals = {}
    if not os.path.exists(path):
        return vals
    lines = [ln.split() for ln in open(path) if ln.strip()]
    for i in range(len(lines) - 1):
        hdr, val = lines[i], lines[i + 1]
        if hdr and val and hdr[0] == val[0] and hdr[0].endswith(':') \
                and len(hdr) == len(val):
            for name, v in zip(hdr[1:], val[1:]):
                if v.lstrip('-').isdigit():
                    vals[name] = int(v)
    return vals


def load_net(system, qps):
    pre = parse_counters(f'net-{system}-{qps}-pre.txt')
    post = parse_counters(f'net-{system}-{qps}-post.txt')
    out = {}
    for c in COUNTERS:
        if c in pre and c in post:
            out[c] = (post[c] - pre[c]) / BENCH_TIME_S   # per second
    return out


rows = []
for system in SYSTEMS:
    for qps in QPS_LEVELS:
        p99, ach = load_latency(system, qps)
        row = {'system': system, 'qps': qps,
               'p99': p99 if p99 is not None else np.nan,
               'achieved_qps': ach if ach is not None else np.nan}
        row.update(load_net(system, qps))
        rows.append(row)

df = pd.DataFrame(rows)
piv = df.pivot(index='qps', columns='system', values='p99').sort_index()
crossover = piv.index[(piv.get('dugnad') > piv.get('baseline'))].tolist() \
    if {'baseline', 'dugnad'}.issubset(piv.columns) else []

present = [c for c in COUNTERS if c in df.columns and df[c].notna().any()]


def shade(ax):
    half = (QPS_LEVELS[1] - QPS_LEVELS[0]) / 2 / 1e6 if len(QPS_LEVELS) > 1 else 0.05
    for q in crossover:
        ax.axvspan(q / 1e6 - half, q / 1e6 + half, color='red', alpha=0.12, zorder=0)


panels = ['p99'] + present
n = len(panels)
ncol = 3
nrow = (n + ncol - 1) // ncol
fig, axes = plt.subplots(nrow, ncol, figsize=(5 * ncol, 4 * nrow), squeeze=False)
axes = axes.flatten()
labels = {'p99': 'p99 read latency (µs)'}
for ax, metric in zip(axes, panels):
    shade(ax)
    for system in SYSTEMS:
        sub = df[df['system'] == system].sort_values('qps')
        if sub.empty or sub[metric].isna().all():
            continue
        ax.plot(sub['qps'] / 1e6, sub[metric], marker=MARKERS[system], color=COLORS[system], label=system)
    ax.set_xlabel('Requested QPS (M)')
    ax.set_ylabel(labels.get(metric, f'{metric}/s'))
    ax.set_title(labels.get(metric, metric))
    ax.legend(fontsize='small')
for ax in axes[n:]:
    ax.axis('off')

fig.suptitle('Fair p99 crossover + TCP counters vs QPS — baseline vs dugnad')
plt.tight_layout()
plt.savefig('net-vs-qps.pdf')
plt.close()
print('wrote net-vs-qps.pdf')

if crossover:
    print(f'\ncrossover (dugnad p99 > baseline p99) at QPS: {crossover}')
else:
    print('\nno crossover this run')
print()
cols = ['system', 'qps', 'achieved_qps', 'p99'] + present
print(df[cols].sort_values(['system', 'qps']).to_string(index=False))
