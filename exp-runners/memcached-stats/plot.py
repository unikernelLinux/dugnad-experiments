#!/usr/bin/python3

import glob
import os
import re
import sys

import numpy as np
import pandas as pd
import matplotlib.pyplot as plt

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..', 'common'))
from plotstyle import style  # noqa: E402

# ascii vs binary wire protocol -- kept as fully separate plots (separate
# output files), not overlaid, so a protocol-driven shift isn't visually
# muddled together with it.
PROTOCOLS = ['ascii', 'binary']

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
    for i, (col, lbl) in enumerate([('mean_us', 'mean'), ('p50_us', 'p50'),
                                     ('p99_us', 'p99'), ('p999_us', 'p999')]):
        color, marker = style(i)
        ax.plot(df['qps'] / 1e6, df[col], marker=marker, color=color, label=lbl)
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
# and that cpu's non-empty dwell_ns and sleep_ns buckets (upcalls.c's
# upcall_mgr_show). dwell is in-kernel completion latency (claim to
# delivery); sleep is how long a worker sat parked waiting for work --
# both distinct from submit_ns's userspace syscall-entry time above, which
# now excludes sleep (worker_sleep() subtracts parked time from the
# whole-syscall delta before recording it). Summed across every manager and
# cpu: this experiment isn't trying to localize behavior to one domain/core,
# just characterize it under load. Reset by memcached-stats.sh right before
# each level, same as submit_ns.
MANAGERS_RE = re.compile(r'^managers-([a-z]+)-(\d+)-(\d+)\.txt$')
COUNTER_NAMES = ['hunts_attempted', 'hunts_succeeded', 'stolen_events', 'seals',
                  'scale_up_woke', 'scale_up_nocore', 'local_wakes',
                  'worker_sleeps', 'backstop_hits', 'jitter_steals', 'idle_steals']


def parse_managers(path):
    counters = {name: 0 for name in COUNTER_NAMES}
    dwell = {}
    sleep = {}
    if not os.path.exists(path):
        return counters, [], []
    for ln in open(path):
        p = ln.split()
        if len(p) >= 5 and p[0] == 'cpu' and p[2] == 'dwell_ns':
            upper, cnt = int(p[3]), int(p[4])
            dwell[upper] = dwell.get(upper, 0) + cnt
        elif len(p) >= 5 and p[0] == 'cpu' and p[2] == 'sleep_ns':
            upper, cnt = int(p[3]), int(p[4])
            sleep[upper] = sleep.get(upper, 0) + cnt
        elif len(p) >= 2 and p[0] == 'cpu':
            for i in range(2, len(p) - 1, 2):
                if p[i] in counters and p[i + 1].isdigit():
                    counters[p[i]] += int(p[i + 1])
    return counters, sorted(dwell.items()), sorted(sleep.items())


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
    per_level_sleep = {}
    per_level_counters = {}
    max_exp = 0
    sleep_max_exp = 0
    for qps in levels:
        summed_dwell = {}
        summed_sleep = {}
        summed_counters = {name: 0 for name in COUNTER_NAMES}
        for path in glob.glob(f'managers-{protocol}-*-{qps}.txt'):
            counters, dwell, sleep = parse_managers(path)
            for name in COUNTER_NAMES:
                summed_counters[name] += counters[name]
            for upper, cnt in dwell:
                summed_dwell[upper] = summed_dwell.get(upper, 0) + cnt
                max_exp = max(max_exp, bucket_exp(upper))
            for upper, cnt in sleep:
                summed_sleep[upper] = summed_sleep.get(upper, 0) + cnt
                sleep_max_exp = max(sleep_max_exp, bucket_exp(upper))
        per_level_dwell[qps] = summed_dwell
        per_level_sleep[qps] = summed_sleep
        per_level_counters[qps] = summed_counters

    # Worker-parked-time histogram -- handled as its own block (not folded
    # into the dwell block below) since a level can have sleep samples with
    # no dwell samples, or vice versa, and the dwell block below `continue`s
    # the whole protocol iteration when it has nothing to plot.
    n_sleep_buckets = sleep_max_exp + 1
    if not any(per_level_sleep[q] for q in levels):
        print(f'managers files for {protocol} had no sleep samples, skipping sleep plot')
    else:
        sleep_rows = []
        sleep_pmfs = {}
        for qps in levels:
            buckets = sorted(per_level_sleep[qps].items())
            arr = np.zeros(n_sleep_buckets)
            for upper, cnt in buckets:
                arr[bucket_exp(upper)] = cnt
            sleep_pmfs[qps] = arr
            sleep_rows.append({
                'qps': qps,
                'n': sum(c for _, c in buckets),
                'mean_us': mean_ns(buckets) / 1e3,
                'p50_us': pctile_ns(buckets, 0.50) / 1e3,
                'p99_us': pctile_ns(buckets, 0.99) / 1e3,
                'p999_us': pctile_ns(buckets, 0.999) / 1e3,
            })

        sleep_df = pd.DataFrame(sleep_rows)

        fig, axes = plt.subplots(1, 2, figsize=(16, 6))

        ax = axes[0]
        for i, (col, lbl) in enumerate([('mean_us', 'mean'), ('p50_us', 'p50'),
                                         ('p99_us', 'p99'), ('p999_us', 'p999')]):
            color, marker = style(i)
            ax.plot(sleep_df['qps'] / 1e6, sleep_df[col], marker=marker,
                    color=color, label=lbl)
        ax.set_yscale('log')
        ax.set_xlabel('Requested QPS, target (in Millions)')
        ax.set_ylabel('worker parked time (µs, log)')
        ax.set_title(f'worker sleep duration vs load ({protocol})')
        ax.legend(fontsize='small')

        ax = axes[1]
        mat = np.array([sleep_pmfs[q] / sleep_pmfs[q].sum() if sleep_pmfs[q].sum() else sleep_pmfs[q]
                        for q in levels])
        im = ax.imshow(mat, aspect='auto', origin='lower',
                       extent=[0, n_sleep_buckets - 1, levels[0] / 1e6, levels[-1] / 1e6],
                       cmap='viridis')
        ax.set_xlabel('bucket (upper bound = 2^(x+1) ns)')
        ax.set_ylabel('Requested QPS (M)')
        ax.set_title(f'sleep PMF across load levels ({protocol})')
        fig.colorbar(im, ax=ax, label='fraction of parks')

        fig.suptitle(f'worker parked-time histogram vs load — upcall only ({protocol})')
        plt.tight_layout()
        outname = f'sleep-ns-{protocol}.pdf'
        plt.savefig(outname)
        plt.close(fig)
        print(f'wrote {outname}')

        print()
        print(f'--- managers sleep {protocol} ---')
        print(sleep_df.to_string(index=False))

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
        # Fraction of steals that raced a local arrival (jitter) vs. found the
        # stealer's own channel genuinely empty (idle) -- table-only, not one
        # of COUNTER_NAMES, since a 0-1 fraction doesn't belong on the log-
        # scale counters plot below.
        steals = row['jitter_steals'] + row['idle_steals']
        row['jitter_frac'] = row['jitter_steals'] / steals if steals else np.nan
        rows.append(row)

    if not any(pmfs[q].sum() for q in levels):
        print(f'managers files for {protocol} had no dwell samples, skipping managers plot')
        continue

    df = pd.DataFrame(rows)

    fig, axes = plt.subplots(1, 2, figsize=(16, 6))

    ax = axes[0]
    for i, (col, lbl) in enumerate([('mean_us', 'mean'), ('p50_us', 'p50'),
                                     ('p99_us', 'p99'), ('p999_us', 'p999')]):
        color, marker = style(i)
        ax.plot(df['qps'] / 1e6, df[col], marker=marker, color=color, label=lbl)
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
    for i, name in enumerate(COUNTER_NAMES):
        color, marker = style(i)
        ax.plot(df['qps'] / 1e6, df[name], marker=marker, color=color, label=name)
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
