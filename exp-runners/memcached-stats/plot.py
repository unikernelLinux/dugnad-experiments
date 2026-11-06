#!/usr/bin/python3

import glob
import os
import re

import numpy as np
import pandas as pd
import matplotlib.pyplot as plt

SYSTEMS = ['baseline', 'upcall']
# ascii vs binary wire protocol -- kept as fully separate plots (separate
# output files), not overlaid, so a protocol-driven shift in the
# baseline/upcall comparison itself isn't visually muddled together with it.
PROTOCOLS = ['ascii', 'binary']
COLORS = {'baseline': 'tab:blue', 'upcall': 'tab:orange'}

# Mirrors memcached.sh's own WARMUP_TIME -- samples before this cutoff (by
# the .stats file's own timestamp column) are the open-loop queue settling
# at this level's target rate, not steady state, so they're dropped here
# rather than at capture time: this cutoff can be revisited and replotted
# without rerunning the experiment.
WARMUP_TIME = 0

FILENAME_RE = re.compile(r'^mutilate-([a-z]+)-([a-z]+)-(\d+)-(\d+)\.stats$')


def load_latencies(path):
    # Two-column text: timestamp_s latency_µs.
    return pd.read_csv(path, sep=' ', header=None, names=['t', 'latency'],
                        dtype=np.float32)


def discover_qps_levels(system, protocol):
    # Filenames: mutilate-{system}-{protocol}-{iter}-{qps}.stats
    levels = set()
    for path in glob.glob(f'mutilate-{system}-{protocol}-*-*.stats'):
        m = FILENAME_RE.match(path)
        if m and m.group(1) == system and m.group(2) == protocol:
            levels.add(int(m.group(4)))
    return sorted(levels)


def load_level(system, protocol, qps):
    # One row per iteration: mean/p99 computed directly from that
    # iteration's raw per-request samples (post-warmup), not from
    # mutilate's own summary -- --scan's aggregated percentile line is
    # exactly what this experiment moved away from (see memcached.sh).
    rows = []
    for path in sorted(glob.glob(f'mutilate-{system}-{protocol}-*-{qps}.stats')):
        print(f'loading {path} …', flush=True)
        df = load_latencies(path)
        df = df[df['t'] >= WARMUP_TIME]
        if df.empty:
            continue
        rows.append({'avg': df['latency'].mean(), 'p99': df['latency'].quantile(0.99)})
    return pd.DataFrame(rows) if rows else None


for protocol in PROTOCOLS:
    fig, ax_latency = plt.subplots()
    any_data = False

    for system in SYSTEMS:
        levels = discover_qps_levels(system, protocol)
        if not levels:
            print(f'no stats files found for {system}/{protocol}, skipping')
            continue

        level_rows = []
        for qps in levels:
            per_iter = load_level(system, protocol, qps)
            if per_iter is None:
                continue
            level_rows.append({
                'target': qps,
                'avg_mean': per_iter['avg'].mean(),
                'avg_std': per_iter['avg'].std(),
                'p99_mean': per_iter['p99'].mean(),
            })
        if not level_rows:
            print(f'no usable samples (after WARMUP_TIME={WARMUP_TIME}s) for {system}/{protocol}, skipping')
            continue

        any_data = True
        # avg_std is across the ITERS repeats at each level (run-to-run
        # variability of the mean), not per-request latency variability
        # within a run -- that's a separate, real distinction worth having
        # in mind when reading the band below.
        grouped = pd.DataFrame(level_rows).set_index('target').sort_index()

        color = COLORS[system]
        x = grouped.index / 1e6

        ax_latency.plot(x, grouped['p99_mean'], marker='o', color=color,
                         linestyle='-', linewidth=1.5, label=f'{system} p99 latency')
        ax_latency.plot(x, grouped['avg_mean'], marker='s', color=color,
                         linestyle='--', linewidth=1.5, alpha=0.8,
                         label=f'{system} mean latency')
        ax_latency.fill_between(x, grouped['avg_mean'] - grouped['avg_std'],
                                 grouped['avg_mean'] + grouped['avg_std'],
                                 color=color, alpha=0.15)

    if not any_data:
        print(f'no data found for {protocol}')
        plt.close(fig)
        continue

    ax_latency.set_xlabel('Requested QPS, target (in Millions)')
    ax_latency.set_ylabel('Read latency (µs)')
    ax_latency.set_title(f'Latency vs. requested load — baseline vs upcall ({protocol})\n'
                          '(mean ±1 std dev across iterations, and p99)')
    ax_latency.legend(fontsize='small')
    ax_latency.set_ybound(lower=0, upper=2000)

    plt.axhline(y=1500, color='r', linestyle='--')
    plt.tight_layout()
    outname = f'qps-latency-{protocol}.pdf'
    plt.savefig(outname)
    plt.close(fig)
    print(f'wrote {outname}')


# --- upcall_submit() syscall-time histogram (upcall only) ---
#
# Reads submit_ns-{protocol}-{iter}-{qps}.txt: a dump of
# /sys/kernel/debug/upcall/submit_ns (log2(ns) buckets, "upper_ns count"),
# reset by memcached.sh right before each level so every file is just that
# level's own distribution, not cumulative since boot. No baseline
# counterpart -- the debugfs node only exists under the upcall kernel.
SUBMIT_NS_RE = re.compile(r'^submit_ns-([a-z]+)-(\d+)-(\d+)\.txt$')


def parse_buckets(path):
    buckets = []
    if not os.path.exists(path):
        return buckets
    for ln in open(path):
        p = ln.split()
        if len(p) == 2 and p[0].isdigit() and p[1].isdigit():
            buckets.append((int(p[0]), int(p[1])))
    buckets.sort()
    return buckets


def pctile_ns(buckets, p):
    total = sum(c for _, c in buckets)
    if total == 0:
        return np.nan
    thresh, c = p * total, 0
    for upper, cnt in buckets:
        c += cnt
        if c >= thresh:
            return upper
    return buckets[-1][0] if buckets else np.nan


def mean_ns(buckets):
    total = sum(c for _, c in buckets)
    if total == 0:
        return np.nan
    return sum(upper * c for upper, c in buckets) / total


def bucket_exp(upper_ns):
    # upper_ns = 2**(b + 1) -> b = log2(upper_ns) - 1 (kernel's own bucketing).
    return int(round(np.log2(upper_ns))) - 1


def discover_submit_ns_levels(protocol):
    levels = set()
    for path in glob.glob(f'submit_ns-{protocol}-*-*.txt'):
        m = SUBMIT_NS_RE.match(path)
        if m and m.group(1) == protocol:
            levels.add(int(m.group(3)))
    return sorted(levels)


for protocol in PROTOCOLS:
    levels = discover_submit_ns_levels(protocol)
    if not levels:
        print(f'no submit_ns files found for {protocol}, skipping submit_ns plot')
        continue

    per_level = {}  # qps -> summed {upper_ns: count}, across iters
    max_exp = 0
    for qps in levels:
        summed = {}
        for path in glob.glob(f'submit_ns-{protocol}-*-{qps}.txt'):
            for upper, cnt in parse_buckets(path):
                summed[upper] = summed.get(upper, 0) + cnt
                max_exp = max(max_exp, bucket_exp(upper))
        per_level[qps] = summed

    n_buckets = max_exp + 1
    rows = []
    pmfs = {}
    for qps in levels:
        buckets = sorted(per_level[qps].items())
        arr = np.zeros(n_buckets)
        for upper, cnt in buckets:
            arr[bucket_exp(upper)] = cnt
        pmfs[qps] = arr
        rows.append({
            'qps': qps,
            'n': sum(c for _, c in buckets),
            'mean_us': mean_ns(buckets) / 1e3,
            'p50_us': pctile_ns(buckets, 0.50) / 1e3,
            'p99_us': pctile_ns(buckets, 0.99) / 1e3,
            'p999_us': pctile_ns(buckets, 0.999) / 1e3,
        })

    if not any(pmfs[q].sum() for q in levels):
        print(f'submit_ns files for {protocol} had no samples, skipping submit_ns plot')
        continue

    df = pd.DataFrame(rows)

    fig, axes = plt.subplots(1, 2, figsize=(16, 6))

    ax = axes[0]
    ax.plot(df['qps'] / 1e6, df['mean_us'], marker='o', label='mean')
    ax.plot(df['qps'] / 1e6, df['p50_us'], marker='o', label='p50')
    ax.plot(df['qps'] / 1e6, df['p99_us'], marker='o', label='p99')
    ax.plot(df['qps'] / 1e6, df['p999_us'], marker='o', label='p999')
    ax.set_yscale('log')
    ax.set_xlabel('Requested QPS, target (in Millions)')
    ax.set_ylabel('upcall_submit() time (µs, log)')
    ax.set_title(f'upcall_submit() syscall time vs load ({protocol})')
    ax.legend(fontsize='small')

    # Heatmap: normalized PMF (rows=QPS level, cols=log2(ns) bucket), same
    # style as memcached-batch-hist's batch-size PMF panel.
    ax = axes[1]
    mat = np.array([pmfs[q] / pmfs[q].sum() if pmfs[q].sum() else pmfs[q]
                    for q in levels])
    im = ax.imshow(mat, aspect='auto', origin='lower',
                    extent=[0, n_buckets - 1, levels[0] / 1e6, levels[-1] / 1e6],
                    cmap='viridis')
    ax.set_xlabel('bucket (upper bound = 2^(x+1) ns)')
    ax.set_ylabel('Requested QPS (M)')
    ax.set_title(f'submit_ns PMF across load levels ({protocol})')
    fig.colorbar(im, ax=ax, label='fraction of calls')

    fig.suptitle(f'upcall_submit() time histogram vs load — upcall only ({protocol})')
    plt.tight_layout()
    outname = f'submit-ns-{protocol}.pdf'
    plt.savefig(outname)
    plt.close(fig)
    print(f'wrote {outname}')

    print()
    print(f'--- submit_ns {protocol} ---')
    print(df.to_string(index=False))


# --- Per-manager pull-model counters + completion-dwell histogram
# (upcall only) ---
#
# Reads managers-{protocol}-{iter}-{qps}.txt: one "=mgr <id>" section per
# event_manager (e.g. per NUMA domain) debugfs file under
# /sys/kernel/debug/upcall/managers/, each holding a per-cpu counters line
# and that cpu's non-empty dwell_ns buckets (upcalls.c's upcall_mgr_show).
# dwell is in-kernel completion latency (claim to delivery) -- distinct from
# submit_ns's userspace syscall-entry time above. Summed across every
# manager and cpu: this experiment isn't trying to localize behavior to one
# domain/core, just characterize it under load. Reset by memcached-stats.sh
# right before each level, same as submit_ns.
MANAGERS_RE = re.compile(r'^managers-([a-z]+)-(\d+)-(\d+)\.txt$')
COUNTER_NAMES = ['hunts_attempted', 'hunts_succeeded', 'stolen_events', 'seals',
                  'scale_up_woke', 'scale_up_nocore', 'local_wakes',
                  'worker_sleeps', 'backstop_hits']


def parse_managers(path):
    counters = {name: 0 for name in COUNTER_NAMES}
    dwell = {}
    if not os.path.exists(path):
        return counters, []
    for ln in open(path):
        p = ln.split()
        if len(p) >= 5 and p[0] == 'cpu' and p[2] == 'dwell_ns':
            upper, cnt = int(p[3]), int(p[4])
            dwell[upper] = dwell.get(upper, 0) + cnt
        elif len(p) >= 2 and p[0] == 'cpu':
            for i in range(2, len(p) - 1, 2):
                if p[i] in counters and p[i + 1].isdigit():
                    counters[p[i]] += int(p[i + 1])
    return counters, sorted(dwell.items())


def discover_managers_levels(protocol):
    levels = set()
    for path in glob.glob(f'managers-{protocol}-*-*.txt'):
        m = MANAGERS_RE.match(path)
        if m and m.group(1) == protocol:
            levels.add(int(m.group(3)))
    return sorted(levels)


for protocol in PROTOCOLS:
    levels = discover_managers_levels(protocol)
    if not levels:
        print(f'no managers files found for {protocol}, skipping managers plot')
        continue

    per_level_dwell = {}
    per_level_counters = {}
    max_exp = 0
    for qps in levels:
        summed_dwell = {}
        summed_counters = {name: 0 for name in COUNTER_NAMES}
        for path in glob.glob(f'managers-{protocol}-*-{qps}.txt'):
            counters, dwell = parse_managers(path)
            for name in COUNTER_NAMES:
                summed_counters[name] += counters[name]
            for upper, cnt in dwell:
                summed_dwell[upper] = summed_dwell.get(upper, 0) + cnt
                max_exp = max(max_exp, bucket_exp(upper))
        per_level_dwell[qps] = summed_dwell
        per_level_counters[qps] = summed_counters

    n_buckets = max_exp + 1
    rows = []
    pmfs = {}
    for qps in levels:
        buckets = sorted(per_level_dwell[qps].items())
        arr = np.zeros(n_buckets)
        for upper, cnt in buckets:
            arr[bucket_exp(upper)] = cnt
        pmfs[qps] = arr
        row = {
            'qps': qps,
            'n': sum(c for _, c in buckets),
            'mean_us': mean_ns(buckets) / 1e3,
            'p50_us': pctile_ns(buckets, 0.50) / 1e3,
            'p99_us': pctile_ns(buckets, 0.99) / 1e3,
            'p999_us': pctile_ns(buckets, 0.999) / 1e3,
        }
        row.update(per_level_counters[qps])
        rows.append(row)

    if not any(pmfs[q].sum() for q in levels):
        print(f'managers files for {protocol} had no dwell samples, skipping managers plot')
        continue

    df = pd.DataFrame(rows)

    fig, axes = plt.subplots(1, 2, figsize=(16, 6))

    ax = axes[0]
    ax.plot(df['qps'] / 1e6, df['mean_us'], marker='o', label='mean')
    ax.plot(df['qps'] / 1e6, df['p50_us'], marker='o', label='p50')
    ax.plot(df['qps'] / 1e6, df['p99_us'], marker='o', label='p99')
    ax.plot(df['qps'] / 1e6, df['p999_us'], marker='o', label='p999')
    ax.set_yscale('log')
    ax.set_xlabel('Requested QPS, target (in Millions)')
    ax.set_ylabel('completion dwell time (µs, log)')
    ax.set_title(f'completion dwell time vs load ({protocol})')
    ax.legend(fontsize='small')

    ax = axes[1]
    mat = np.array([pmfs[q] / pmfs[q].sum() if pmfs[q].sum() else pmfs[q]
                    for q in levels])
    im = ax.imshow(mat, aspect='auto', origin='lower',
                    extent=[0, n_buckets - 1, levels[0] / 1e6, levels[-1] / 1e6],
                    cmap='viridis')
    ax.set_xlabel('bucket (upper bound = 2^(x+1) ns)')
    ax.set_ylabel('Requested QPS (M)')
    ax.set_title(f'dwell PMF across load levels ({protocol})')
    fig.colorbar(im, ax=ax, label='fraction of completions')

    fig.suptitle(f'completion dwell time histogram vs load — upcall only ({protocol})')
    plt.tight_layout()
    outname = f'dwell-ns-{protocol}.pdf'
    plt.savefig(outname)
    plt.close(fig)
    print(f'wrote {outname}')

    # Pull-model behavior counters (hunts/steals/seals/scale-up/sleeps),
    # summed across every manager and cpu, same x-axis as above -- how
    # often the scheduler reaches for cross-cpu work vs scales up vs parks.
    fig, ax = plt.subplots()
    for name in COUNTER_NAMES:
        ax.plot(df['qps'] / 1e6, df[name], marker='o', label=name)
    ax.set_yscale('log')
    ax.set_xlabel('Requested QPS, target (in Millions)')
    ax.set_ylabel('count (log)')
    ax.set_title(f'pull-model counters vs load — upcall only ({protocol})')
    ax.legend(fontsize='small', ncol=2)
    plt.tight_layout()
    outname = f'mgr-counters-{protocol}.pdf'
    plt.savefig(outname)
    plt.close(fig)
    print(f'wrote {outname}')

    print()
    print(f'--- managers {protocol} ---')
    print(df.to_string(index=False))
