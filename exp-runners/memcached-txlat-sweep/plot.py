#!/usr/bin/python3
#
# TX-path latency vs QPS, baseline vs upcall. Question: does the send side
# (create->xmit) or delivery (xmit->ACK) diverge between the two systems in the
# 900K-1.4M bump band, or are the distributions the same shape (ruling the send
# side out)? Reads per system and QPS:
#   txlat-<sys>-<qps>.txt      /sys/kernel/debug/tx_lat dump (=create / =ack)
#   mutilate-<sys>-<qps>.out   p99 + achieved QPS
#
# Dump sections hold "upper_ns count" log2 buckets; first line "on N" verifies
# the histogram was actually enabled for that run.

import os
import re

import numpy as np
import pandas as pd
import matplotlib.pyplot as plt

SYSTEMS = ['baseline', 'upcall']
COLORS = {'baseline': 'tab:blue', 'upcall': 'tab:orange'}
# Distinct marker shapes too, not just color -- readable in black and white.
MARKERS = {'baseline': 'o', 'upcall': 's'}
QPS_LEVELS = [900000, 1000000, 1100000, 1200000, 1300000, 1400000]

READ_ROW_RE = re.compile(
    r'^read\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+'
    r'([\d.]+)\s+([\d.]+)\s+([\d.]+)\s*$')
TOTAL_QPS_RE = re.compile(r'Total QPS = ([\d.]+)')


def load_latency(system, qps):
    path = f'mutilate-{system}-{qps}.out'
    if not os.path.exists(path):
        return np.nan, np.nan
    p99 = ach = np.nan
    for line in open(path):
        m = READ_ROW_RE.match(line)
        if m:
            p99 = float(m.group(8))
        m = TOTAL_QPS_RE.search(line)
        if m:
            ach = float(m.group(1))
    return p99, ach


def parse_sections(path):
    sect, cur, on = {}, None, np.nan
    if not os.path.exists(path):
        return sect, on
    for ln in open(path):
        ln = ln.strip()
        if ln.startswith('on '):
            on = int(ln.split()[1])
        elif ln.startswith('='):
            cur = ln[1:].split()[0]
            sect[cur] = []
        elif cur and ln:
            p = ln.split()
            if len(p) == 2 and p[0].isdigit() and p[1].isdigit():
                sect[cur].append((int(p[0]), int(p[1])))
    for k in sect:
        sect[k].sort()
    return sect, on


def pctile(buckets, total, p):
    if total == 0:
        return np.nan
    thresh, c = p * total, 0
    for upper, cnt in buckets:
        c += cnt
        if c >= thresh:
            return upper
    return buckets[-1][0] if buckets else np.nan


def summ(buckets, prefix):
    total = sum(c for _, c in buckets)
    if total == 0:
        return {}
    us = 1e-3
    return {
        f'{prefix}_n': total,
        f'{prefix}_p50_us': pctile(buckets, total, 0.50) * us,
        f'{prefix}_p99_us': pctile(buckets, total, 0.99) * us,
        f'{prefix}_p999_us': pctile(buckets, total, 0.999) * us,
        f'{prefix}_max_us': buckets[-1][0] * us,
    }


rows = []
for system in SYSTEMS:
    for qps in QPS_LEVELS:
        p99, ach = load_latency(system, qps)
        sect, on = parse_sections(f'txlat-{system}-{qps}.txt')
        row = {'system': system, 'qps': qps, 'p99': p99, 'achieved_qps': ach,
               'tx_lat_on': on}
        row.update(summ(sect.get('create', []), 'create'))
        row.update(summ(sect.get('ack', []), 'ack'))
        row.update(summ(sect.get('rx', []), 'rx'))
        row.update(summ(sect.get('app', []), 'app'))
        row.update(summ(sect.get('napi', []), 'napi'))
        row.update(summ(sect.get('deliver', []), 'deliver'))
        # Userspace batch-processing time (libupcall UPCALL_BATCH_CTL dump);
        # upcall only. Same log2(ns) "=section upper count" shape.
        bsect, _ = parse_sections(f'batchsnap-{system}-{qps}.txt')
        row.update(summ(bsect.get('utime', []), 'utime'))
        row.update(summ(bsect.get('ktime', []), 'ktime'))
        rows.append(row)

df = pd.DataFrame(rows)
piv = df.pivot(index='qps', columns='system', values='p99').sort_index()
crossover = piv.index[(piv.get('upcall') > piv.get('baseline'))].tolist() \
    if {'baseline', 'upcall'}.issubset(piv.columns) else []


def shade(ax):
    half = (QPS_LEVELS[1] - QPS_LEVELS[0]) / 2 / 1e6 if len(QPS_LEVELS) > 1 else 0.05
    for q in crossover:
        ax.axvspan(q / 1e6 - half, q / 1e6 + half, color='red', alpha=0.12, zorder=0)


def panel(ax, col, title, ylabel, logy=False):
    shade(ax)
    for system in SYSTEMS:
        sub = df[df['system'] == system].sort_values('qps')
        if col in sub and sub[col].notna().any():
            ax.plot(sub['qps'] / 1e6, sub[col], marker=MARKERS[system], color=COLORS[system], label=system)
    if logy:
        ax.set_yscale('log')
    ax.set_title(title)
    ax.set_xlabel('Requested QPS (M)')
    ax.set_ylabel(ylabel)
    ax.legend(fontsize='small')


fig, axes = plt.subplots(3, 4, figsize=(28, 15))
axes = axes.flatten()
panel(axes[0], 'p99', 'mutilate p99 latency (µs)', 'p99 (µs)')
panel(axes[1], 'app_p99_us', 'data-ready->response p99 (µs, log) — per-request app+wake', 'µs', logy=True)
panel(axes[2], 'app_p999_us', 'data-ready->response p99.9 (µs, log)', 'µs', logy=True)
panel(axes[3], 'rx_p99_us', 'arrival->socket p99 (µs, log) — RX processing', 'µs', logy=True)
# Worker-loop halves (upcall only): utime = userspace batch processing
# (return->next-entry), ktime = time inside upcall_submit (entry->return).
# If either p999 grows a ~2ms tail tracking the mutilate p99 bump (panel 0),
# that half of the loop holds the straggler.
panel(axes[4], 'utime_p99_us', 'userspace batch-processing p99 (µs, log) — upcall', 'µs', logy=True)
panel(axes[5], 'utime_p999_us', 'userspace batch-processing p99.9 (µs, log) — upcall', 'µs', logy=True)
panel(axes[6], 'ktime_p99_us', 'in-upcall_submit (kernel) p99 (µs, log) — upcall', 'µs', logy=True)
panel(axes[7], 'ktime_p999_us', 'in-upcall_submit (kernel) p99.9 (µs, log) — upcall', 'µs', logy=True)
# Event delivery delay (upcall only): post_event -> dequeue (the pure wait
# before processing). If its p99/p999 grows a ~2ms tail tracking the mutilate
# p99 bump (panel 0), the straggler is the internal channel/wake/delivery wait.
panel(axes[8], 'deliver_p99_us', 'event delivery delay p99 (µs, log) — post->dequeue, upcall', 'µs', logy=True)
panel(axes[9], 'deliver_p999_us', 'event delivery delay p99.9 (µs, log) — upcall', 'µs', logy=True)
for k in (10, 11):
    axes[k].axis('off')

fig.suptitle('TX-path latency vs QPS — baseline vs upcall (does the send side track the bump?)')
plt.tight_layout()
plt.savefig('txlat-vs-qps.pdf')
plt.close()
print('wrote txlat-vs-qps.pdf')

if crossover:
    print(f'\ncrossover (upcall p99 > baseline p99) at QPS: {crossover}')
print()
# Localization view: p99 AND p999 of every segment side by side, so at the
# straggler-regime load (~1100K) we can read off which segment's tail reaches
# ms-scale (~2000 us). A segment staying us-to-sub-ms at its p999 is exonerated;
# if NONE reaches ms-scale the delay is before stack entry (pre-softirq-dispatch).
cols = [c for c in ['system', 'qps', 'tx_lat_on', 'achieved_qps', 'p99',
                    'create_p99_us', 'create_p999_us',
                    'rx_p99_us', 'rx_p999_us',
                    'app_p99_us', 'app_p999_us',
                    'ack_p99_us', 'ack_p999_us',
                    'napi_p99_us', 'napi_p999_us',
                    'utime_p50_us', 'utime_p99_us', 'utime_p999_us',
                    'ktime_p50_us', 'ktime_p99_us', 'ktime_p999_us',
                    'deliver_p50_us', 'deliver_p99_us', 'deliver_p999_us']
        if c in df.columns]
print(df[cols].sort_values(['system', 'qps']).to_string(index=False))
