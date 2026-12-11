#!/usr/bin/python3

import os
import numpy as np
import pandas as pd
import matplotlib.pyplot as plt

SYSTEMS = ['baseline-static', 'baseline-shared', 'baseline-cgroup', 'dugnad']
# ascii vs binary wire protocol -- kept as fully separate plots (separate
# output files per protocol), not overlaid, so a protocol-driven shift in
# the baseline/dugnad comparison itself isn't visually muddled together
# with it.
PROTOCOLS = ['ascii', 'binary']
ITERS = [1, 2, 3]
INSTANCES = ['a', 'b']
CDF_POINTS = 2000
# Bucket width for the latency/throughput-over-time views -- independent of
# (and narrower than) the SHAPE_* step cadence in memcached-cotenant.sh,
# just needs to be fine enough to resolve the oscillation shape.
TIME_BUCKET_SECONDS = 5

# Mirrors the oscillate()/_dir_at() step schedule in memcached-cotenant.sh --
# keep these in sync with that script's SHAPE_* constants. Used to derive
# the requested-QPS-over-time reference curve below (see
# requested_qps_schedule()) for the demand panel.
SHAPE_DELTA = 0.075
SHAPE_INTERVAL = 10
SHAPE_RAMP_STEPS = 12
SHAPE_DWELL_STEPS = 2
SHAPE_CYCLE_STEPS = (SHAPE_RAMP_STEPS + SHAPE_DWELL_STEPS) * 2
PHASE_OFFSET_STEPS = SHAPE_CYCLE_STEPS // 2  # anti-phase
BENCH_TIME = SHAPE_INTERVAL * SHAPE_CYCLE_STEPS * 4

# Mirrors memcached-cotenant.sh's -q/-Q values and fb_ia's own baseline shape
# (Generator.cc: createFacebookIA() = GPareto(0, 16.0292, 0.154971) -- the
# 16.0292 is irrelevant, GPareto::set_lambda() overwrites scale at
# connection-construction time). Used only by requested_qps_schedule().
# TARGET_QPS is the wave's midpoint, set so the combined A+B total (constant
# at 2*TARGET_QPS under true anti-phase) lands at 1.2M -- see
# memcached-cotenant.sh's TARGET_QPS comment for the derivation.
TARGET_QPS = 600000
MEASURE_QPS = 1000
FB_IA_SHAPE = 0.154971

# Read latency SLO reference line for the redistribution figure's latency
# panel. Provisional -- set before the -D 32 -d 64 open-loop depth fix
# landed in memcached-cotenant.sh, using p99s of 228-458µs from an earlier,
# depth-throttled run. Real load after that fix may look very different;
# revisit this number once a post-fix run's numbers are in.
SLO_US = 1500

# USER_HZ -- the units /proc/<pid>/stat's utime/stime fields are reported
# in. Near-universal on Linux (kernel HZ can vary, USER_HZ effectively
# never does, since changing it breaks the ABI a lot of tooling assumes) --
# but this stack runs a heavily customized kernel, so if the CPU-allocation
# panel ever looks implausible (e.g. a system reporting far more than its
# physical core count), check `getconf CLK_TCK` on the target before
# assuming the redistribution behavior itself is wrong.
CLK_TCK = 100

COLORS = {
    'baseline-static': 'tab:blue',
    'baseline-shared': 'tab:green',
    'baseline-cgroup': 'tab:purple',
    'dugnad': 'tab:orange',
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
    if agg == 'p999':
        return grouped.quantile(0.999)
    return grouped.mean()


def _wave_at(s):
    # Recentered trapezoid (-H..+H, not a one-sided 0..2H pulse) so that
    # phase-shifting it (for instance 'b') preserves the same peak/trough
    # instead of sampling a different slice of a one-sided pulse -- see
    # memcached-cotenant.sh's oscillate() for the full reasoning (and its
    # priming-loop implementation of this same recentered wave via
    # incremental "add" commands, since it can't just evaluate a closed
    # form like this).
    H = SHAPE_RAMP_STEPS * SHAPE_DELTA / 2
    m = s % SHAPE_CYCLE_STEPS
    if m < SHAPE_RAMP_STEPS:
        return -H + m * SHAPE_DELTA
    elif m < SHAPE_RAMP_STEPS + SHAPE_DWELL_STEPS:
        return H
    elif m < SHAPE_RAMP_STEPS * 2 + SHAPE_DWELL_STEPS:
        return H - (m - SHAPE_RAMP_STEPS - SHAPE_DWELL_STEPS) * SHAPE_DELTA
    return -H


def shape_schedule(instance):
    # Applied shape value as a step function over [0, BENCH_TIME), one point
    # per SHAPE_INTERVAL tick -- instance 'b' lags instance 'a' by
    # PHASE_OFFSET_STEPS, matching oscillate() in memcached-cotenant.sh.
    lag = 0 if instance == 'a' else PHASE_OFFSET_STEPS
    total_steps = BENCH_TIME // SHAPE_INTERVAL
    times = [0]
    values = [_wave_at(-lag)]
    for step in range(total_steps):
        times.append((step + 1) * SHAPE_INTERVAL)
        values.append(_wave_at(step + 1 - lag))
    return times, values


def requested_qps_schedule(instance):
    # Converts the applied-shape schedule into an actual requested-QPS
    # curve. Derivation: GPareto's construction-time scale is fixed at
    # scale = (1 - FB_IA_SHAPE) / lambda_per_conn (loc=0, so the -loc term
    # in set_lambda() drops out), and the GPD mean (for shape < 1) is
    # scale / (1 - shape(t)). Combining per-connection rate 1/mean with the
    # same lambda_denom used to derive lambda_per_conn from the aggregate
    # qps, lambda_denom cancels exactly -- the result doesn't depend on how
    # many connections are actually in play:
    #   requested_qps(t) = (TARGET_QPS - MEASURE_QPS) * (1 - shape(t))
    #                      / (1 - FB_IA_SHAPE)
    # Only valid while shape(t) < 1 (the GPD mean is undefined/infinite at
    # or above that boundary -- this was the root cause of a real run's
    # instance A vs B throughput asymmetry, see memcached-cotenant.sh's
    # SHAPE_DELTA comment) -- clamped to 0 there as a defensive fallback,
    # though SHAPE_DELTA is chosen to keep shape(t) comfortably below 1.
    # Protocol-independent (ascii/binary don't change the requested load).
    times, deltas = shape_schedule(instance)
    base = TARGET_QPS - MEASURE_QPS
    values = [max(0.0, base * (1 - (FB_IA_SHAPE + d)) / (1 - FB_IA_SHAPE))
              for d in deltas]
    return times, values


def load_cpu_samples(path):
    # Five-column text: t utime_stime_a utime_stime_b reqs_a reqs_b (raw
    # cumulative jiffies and raw cumulative cmd_get+cmd_set), written by
    # cpu-sample.sh.
    return pd.read_csv(path, sep=' ', header=None,
                        names=['t', 'jiffies_a', 'jiffies_b',
                               'reqs_a', 'reqs_b'],
                        dtype=np.float64)


def _bucket_rate_from_cpu_sample(system, protocol, col):
    # Shared helper: diff a cumulative column from cpu-sample.sh's output
    # between consecutive raw samples, divide by wall-clock time elapsed,
    # bucket by TIME_BUCKET_SECONDS, and average across the iterations
    # present at each bucket -- rather than pooling raw counts across
    # iterations first, which would silently under- or over-count a bucket
    # that fewer iterations actually reached (e.g. one that ended early).
    rates = []
    for it in ITERS:
        path = f'cpu-{system}-{it}-{protocol}.stats'
        if not os.path.exists(path):
            continue
        df = load_cpu_samples(path)
        rate = df[col].diff() / df['t'].diff()
        bucket = (df['t'] // TIME_BUCKET_SECONDS) * TIME_BUCKET_SECONDS
        s = pd.Series(rate.to_numpy(), index=bucket.to_numpy()).dropna()
        rates.append(s.groupby(level=0).mean())
    if not rates:
        return None
    # pd.concat(axis=1) doesn't sort the resulting index -- a bucket present
    # in a later iteration's series but not the first gets appended at the
    # end instead of inserted in order, which made ax.plot() draw a line
    # back across the whole figure from the last real point to that
    # out-of-place one (looked like a stray right-to-left line).
    return pd.concat(rates, axis=1).mean(axis=1).sort_index()


def bucket_cpu_cores(system, protocol, instance):
    # Converts cumulative /proc/<pid>/stat utime+stime jiffies into cores
    # used per TIME_BUCKET_SECONDS bucket.
    col = 'jiffies_a' if instance == 'a' else 'jiffies_b'
    rate = _bucket_rate_from_cpu_sample(system, protocol, col)
    return None if rate is None else rate / CLK_TCK


def bucket_real_qps(system, protocol, instance):
    # Achieved QPS per TIME_BUCKET_SECONDS bucket, from each memcached
    # instance's own real cumulative cmd_get+cmd_set counters (polled by
    # cpu-sample.sh via the memcached "stats" protocol) -- ground truth,
    # independent of mutilate's master/agent split. This replaces an
    # earlier version of this function that counted rows in the mutilate
    # .stats files: those only ever contain the master's own -Q-throttled
    # measurement-connection samples, not the sub-cluster's real aggregate
    # (confirmed 2026-08-29 -- see memcached-cotenant.sh's TARGET_QPS
    # comment history).
    col = 'reqs_a' if instance == 'a' else 'reqs_b'
    return _bucket_rate_from_cpu_sample(system, protocol, col)


def load_all_iters(system, protocol, instance):
    frames = []
    for it in ITERS:
        path = f'mutilate-{system}-{it}-{protocol}-{instance}.stats'
        if not os.path.exists(path):
            continue
        print(f'loading {path} …', flush=True)
        frames.append(load_samples(path))
    return pd.concat(frames, ignore_index=True) if frames else None


def load_core_samples(it, protocol):
    # core-{it}-{protocol}.stats: "T <t>" header, then per-CPU lines from
    # core-sample.sh: "cpu N: free|mgr M[ (flag)]" (ownership) and
    # "softirq N: S" (cumulative /proc/stat softirq jiffies for that CPU at
    # the same snapshot) -- merged into one row per (t, cpu). Dugnad-only.
    path = f'core-{it}-{protocol}.stats'
    if not os.path.exists(path):
        return None
    owners = {}
    softirqs = {}
    t = None
    with open(path) as f:
        for line in f:
            line = line.rstrip('\n')
            if line.startswith('T '):
                t = float(line.split()[1])
            elif line.startswith('cpu '):
                head, _, rest = line.partition(':')
                cpu = int(head.split()[1])
                rest = rest.strip()
                owner = None if rest == 'free' else int(rest.split()[1])
                owners[(t, cpu)] = owner
            elif line.startswith('softirq '):
                head, _, rest = line.partition(':')
                cpu = int(head.split()[1])
                softirqs[(t, cpu)] = float(rest.strip())
    rows = [(t, cpu, owner, softirqs.get((t, cpu)))
            for (t, cpu), owner in owners.items()]
    return pd.DataFrame(rows, columns=['t', 'cpu', 'owner', 'softirq'])


def _mgr_ab(df):
    # Manager ids reset on target reboot and A always launches before B, so
    # the lower id each iteration = instance a (same convention used
    # throughout this file).
    ids = sorted(df['owner'].dropna().unique())
    if len(ids) > 2:
        print(f'saw {len(ids)} manager ids {ids}, expected 2 -- a/b mapping may be wrong')
    mgr_a = ids[0] if len(ids) > 0 else None
    mgr_b = ids[1] if len(ids) > 1 else None
    return mgr_a, mgr_b


def bucket_softirq_cores(system, protocol):
    # Per-instance cores'-worth of softirq (NIC RX/TX processing) time,
    # attributed by whichever manager owned each CPU at each core-sample.sh
    # snapshot. Not included in bucket_cpu_cores (memcached's own
    # /proc/pid/stat utime+stime never counts softirq work) -- comparing the
    # two checks whether "owns N cores but only shows M cores' worth of its
    # own CPU time" is explained by softirq load on the cores it owns,
    # rather than by memcached/dugnad failing to actually use them.
    if system != 'dugnad':
        return None, None
    a_rates, b_rates = [], []
    for it in ITERS:
        df = load_core_samples(it, protocol)
        if df is None or df['softirq'].isna().all():
            continue
        mgr_a, mgr_b = _mgr_ab(df)
        df = df.sort_values(['cpu', 't']).copy()
        df['rate'] = df.groupby('cpu')['softirq'].diff() / df.groupby('cpu')['t'].diff()
        bucket = (df['t'] // TIME_BUCKET_SECONDS) * TIME_BUCKET_SECONDS
        a = df[df['owner'] == mgr_a].groupby(bucket)['rate'].sum().dropna()
        a_rates.append(a)
        if mgr_b is not None:
            b = df[df['owner'] == mgr_b].groupby(bucket)['rate'].sum().dropna()
            b_rates.append(b)
    a_out = pd.concat(a_rates, axis=1).mean(axis=1).sort_index() / CLK_TCK if a_rates else None
    b_out = pd.concat(b_rates, axis=1).mean(axis=1).sort_index() / CLK_TCK if b_rates else None
    return a_out, b_out


for protocol in PROTOCOLS:
    # --- Latency CDF (aggregate over the whole run), one plot per instance,
    # all 4 systems overlaid. ---
    for instance in INSTANCES:
        fig, ax = plt.subplots()
        any_data = False

        for system in SYSTEMS:
            df = load_all_iters(system, protocol, instance)
            if df is None:
                print(f'no stats files found for {system}/{protocol}/{instance}, skipping')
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
            print(f'no data found for instance {instance}/{protocol}')
            plt.close(fig)
        else:
            ax.set_xlabel('Read latency (µs)')
            ax.set_ylabel('Cumulative probability')
            ax.set_title(f'Latency CDF — instance {instance} — co-tenancy comparison ({protocol})')
            ax.legend(fontsize='small')
            plt.tight_layout()
            outname = f'cdf-comparison-{instance}-{protocol}.pdf'
            plt.savefig(outname)
            plt.close(fig)
            print(f'wrote {outname}')

    # --- Latency over time, one plot per instance, all 4 systems overlaid.
    # This is the plot that actually shows whether dugnad tracks the
    # oscillating, anti-phase load better than a fixed CPU split -- the CDF
    # above pools the whole run together and hides exactly this. ---
    for instance in INSTANCES:
        fig, ax = plt.subplots()
        any_data = False

        for system in SYSTEMS:
            df = load_all_iters(system, protocol, instance)
            if df is None:
                continue
            any_data = True
            p99_by_bucket = bucket_latency(df, agg='p99')
            p999_by_bucket = bucket_latency(df, agg='p999')
            color = COLORS[system]
            ax.plot(p99_by_bucket.index, p99_by_bucket.values, color=color,
                     linewidth=1.5, label=system)
            ax.plot(p999_by_bucket.index, p999_by_bucket.values, color=color,
                     linewidth=1, linestyle='--', label=f'{system} p999')

        if not any_data:
            print(f'no data found for instance {instance}/{protocol} time series')
            plt.close(fig)
        else:
            ax.set_xlabel('Time since iteration start (s)')
            ax.set_ylabel(f'read latency per {TIME_BUCKET_SECONDS}s bucket (µs)')
            ax.set_title(f'Latency over time (p99 solid, p999 dashed) — instance {instance} — co-tenancy comparison ({protocol})')
            ax.legend(fontsize='small')
            plt.tight_layout()
            outname = f'latency-over-time-{instance}-{protocol}.pdf'
            plt.savefig(outname)
            plt.close(fig)
            print(f'wrote {outname}')

    # --- Achieved throughput over time, one plot per instance, all 4 systems
    # overlaid, with the requested-QPS schedule drawn as a reference curve on a
    # secondary axis (identical across systems by construction -- drawn once,
    # not per system). This is the plot that most directly speaks to the
    # redistribution hypothesis: if dugnad can shift capacity between the two
    # instances faster/more dynamically than a static or cgroup split, its
    # achieved-QPS curve should track the requested-QPS schedule more tightly
    # (less lag, less clipping at the peaks/troughs) than the baselines' do. ---
    for instance in INSTANCES:
        fig, ax = plt.subplots()
        any_data = False

        for system in SYSTEMS:
            qps_by_bucket = bucket_real_qps(system, protocol, instance)
            if qps_by_bucket is None:
                continue
            any_data = True
            color = COLORS[system]
            ax.plot(qps_by_bucket.index, qps_by_bucket.values, color=color,
                     linewidth=1.5, label=system)

        if not any_data:
            print(f'no data found for instance {instance}/{protocol} throughput time series')
            plt.close(fig)
        else:
            sched_t, sched_v = requested_qps_schedule(instance)
            ax2 = ax.twinx()
            ax2.plot(sched_t, sched_v, color='0.4', linestyle='--', linewidth=1,
                      label='requested QPS (schedule)')
            ax2.set_ylabel('requested QPS')

            ax.set_xlabel('Time since iteration start (s)')
            ax.set_ylabel(f'achieved QPS per {TIME_BUCKET_SECONDS}s bucket')
            ax.set_title(f'Throughput over time — instance {instance} — co-tenancy comparison ({protocol})')
            lines1, labels1 = ax.get_legend_handles_labels()
            lines2, labels2 = ax2.get_legend_handles_labels()
            ax.legend(lines1 + lines2, labels1 + labels2, fontsize='small')
            plt.tight_layout()
            outname = f'throughput-over-time-{instance}-{protocol}.pdf'
            plt.savefig(outname)
            plt.close(fig)
            print(f'wrote {outname}')

    # --- Redistribution figure, one per system: demand, achieved throughput,
    # p99 latency (with an SLO line), and actual CPU allocation, stacked on a
    # shared time axis, instances A/B overlaid on each panel. This is the plot
    # built specifically to speak to the redistribution hypothesis -- the panels
    # above compare systems one signal at a time; this compares signals within
    # one system so a reader can see whether a demand change is actually
    # followed (not just "does latency look different between systems") by a
    # throughput response, a CPU reallocation, and only a latency cost where the
    # other two lag. Kept alongside the plots above rather than replacing them --
    # those are still the easier way to compare all 4 systems on one signal. ---
    for system in SYSTEMS:
        qps_a = bucket_real_qps(system, protocol, 'a')
        qps_b = bucket_real_qps(system, protocol, 'b')
        if qps_a is None and qps_b is None:
            print(f'no data found for system {system}/{protocol} redistribution figure')
            continue

        lat_a_df = load_all_iters(system, protocol, 'a')
        lat_b_df = load_all_iters(system, protocol, 'b')
        p99_a = bucket_latency(lat_a_df, agg='p99') if lat_a_df is not None else None
        p99_b = bucket_latency(lat_b_df, agg='p99') if lat_b_df is not None else None
        p999_a = bucket_latency(lat_a_df, agg='p999') if lat_a_df is not None else None
        p999_b = bucket_latency(lat_b_df, agg='p999') if lat_b_df is not None else None

        cpu_a = bucket_cpu_cores(system, protocol, 'a')
        cpu_b = bucket_cpu_cores(system, protocol, 'b')

        demand_a_t, demand_a_v = requested_qps_schedule('a')
        demand_b_t, demand_b_v = requested_qps_schedule('b')

        fig, (ax_demand, ax_qps, ax_lat, ax_cpu) = plt.subplots(
            4, 1, sharex=True, figsize=(8, 11))

        ax_demand.plot(demand_a_t, demand_a_v, color=INSTANCE_COLORS['a'], label='instance a')
        ax_demand.plot(demand_b_t, demand_b_v, color=INSTANCE_COLORS['b'], label='instance b')
        ax_demand.set_ylabel('requested QPS')
        ax_demand.legend(fontsize='small')

        if qps_a is not None:
            ax_qps.plot(qps_a.index, qps_a.values, color=INSTANCE_COLORS['a'], label='instance a')
        if qps_b is not None:
            ax_qps.plot(qps_b.index, qps_b.values, color=INSTANCE_COLORS['b'], label='instance b')
        ax_qps.set_ylabel(f'achieved QPS\nper {TIME_BUCKET_SECONDS}s bucket')

        if p99_a is not None:
            ax_lat.plot(p99_a.index, p99_a.values, color=INSTANCE_COLORS['a'], label='instance a')
        if p99_b is not None:
            ax_lat.plot(p99_b.index, p99_b.values, color=INSTANCE_COLORS['b'], label='instance b')
        if p999_a is not None:
            ax_lat.plot(p999_a.index, p999_a.values, color=INSTANCE_COLORS['a'],
                        linestyle='--', linewidth=1, label='instance a p999')
        if p999_b is not None:
            ax_lat.plot(p999_b.index, p999_b.values, color=INSTANCE_COLORS['b'],
                        linestyle='--', linewidth=1, label='instance b p999')
        ax_lat.axhline(SLO_US, color='0.3', linestyle=':', linewidth=1,
                        label=f'SLO = {SLO_US}µs')
        ax_lat.set_ylabel('latency (µs, p99 solid / p999 dashed)')

        if cpu_a is not None:
            ax_cpu.plot(cpu_a.index, cpu_a.values, color=INSTANCE_COLORS['a'], label='instance a')
        else:
            print(f'no cpu-{system}-*-{protocol}.stats found, CPU panel will be empty')
        if cpu_b is not None:
            ax_cpu.plot(cpu_b.index, cpu_b.values, color=INSTANCE_COLORS['b'], label='instance b')

        # +softirq overlay (dugnad only, dashed): memcached's own CPU time
        # (solid lines above) never includes softirq (NIC RX/TX processing) --
        # this adds it back in, per instance, attributed by whichever manager
        # owned each core at each core-sample.sh snapshot. Compares against
        # core-ownership-dugnad.pdf's cores-owned count: if "process + softirq"
        # tracks ownership much better than "process" alone did, the gap
        # between owned and used cores is softirq load, not wasted allocation.
        softirq_a, softirq_b = bucket_softirq_cores(system, protocol)
        if cpu_a is not None and softirq_a is not None:
            total_a = cpu_a.add(softirq_a, fill_value=0)
            ax_cpu.plot(total_a.index, total_a.values, color=INSTANCE_COLORS['a'],
                        linestyle='--', linewidth=1, label='instance a (+softirq)')
        if cpu_b is not None and softirq_b is not None:
            total_b = cpu_b.add(softirq_b, fill_value=0)
            ax_cpu.plot(total_b.index, total_b.values, color=INSTANCE_COLORS['b'],
                        linestyle='--', linewidth=1, label='instance b (+softirq)')

        ax_cpu.set_ylabel('CPU cores used')
        ax_cpu.set_xlabel('Time since iteration start (s)')
        ax_cpu.legend(fontsize='small')

        fig.suptitle(f'{system} — demand, throughput, latency, CPU allocation over time ({protocol})')
        plt.tight_layout()
        outname = f'redistribution-{system}-{protocol}.pdf'
        plt.savefig(outname)
        plt.close(fig)
        print(f'wrote {outname}')

    # --- Instance A vs instance B, one plot per system -- verifies the
    # phase-offset relationship actually materialized (A's and B's curves
    # should move together for half of each ramp and apart for the other half,
    # per the quarter-period offset in memcached-cotenant.sh) independent of
    # the baseline/dugnad comparison above. ---
    for system in SYSTEMS:
        fig, ax = plt.subplots()
        any_data = False

        for instance in INSTANCES:
            df = load_all_iters(system, protocol, instance)
            if df is None:
                continue
            any_data = True
            mean_by_bucket = bucket_latency(df, agg='mean')
            ax.plot(mean_by_bucket.index, mean_by_bucket.values,
                     color=INSTANCE_COLORS[instance], linewidth=1.5,
                     label=f'instance {instance}')

        if not any_data:
            print(f'no data found for system {system}/{protocol} instance comparison')
            plt.close(fig)
        else:
            ax.set_xlabel('Time since iteration start (s)')
            ax.set_ylabel(f'mean read latency per {TIME_BUCKET_SECONDS}s bucket (µs)')
            ax.set_title(f'Instance A vs B over time — {system} (phase-offset check, {protocol})')
            ax.legend(fontsize='small')
            plt.tight_layout()
            outname = f'instance-comparison-{system}-{protocol}.pdf'
            plt.savefig(outname)
            plt.close(fig)
            print(f'wrote {outname}')

    # --- Core ownership over time (dugnad only): cores currently owned by each
    # instance's dugnad manager, vs free. Manager ids reset on target reboot and
    # A always launches before B, so the lower id each iteration = instance a. ---
    core_frames = []
    for it in ITERS:
        df = load_core_samples(it, protocol)
        if df is None:
            continue
        mgr_a, mgr_b = _mgr_ab(df)
        if mgr_a is None:
            continue
        counts = df.groupby('t')['owner'].agg(
            a=lambda s, m=mgr_a: (s == m).sum(),
            b=lambda s, m=mgr_b: (s == m).sum() if m is not None else 0,
            free=lambda s: s.isna().sum(),
        )
        core_frames.append(counts)

    if core_frames:
        combined = pd.concat(core_frames).groupby(level=0).mean()
        fig, ax = plt.subplots()
        ax.plot(combined.index, combined['a'], color=INSTANCE_COLORS['a'], label='instance a')
        ax.plot(combined.index, combined['b'], color=INSTANCE_COLORS['b'], label='instance b')
        ax.plot(combined.index, combined['free'], color='0.5', linestyle='--', label='free')
        ax.set_xlabel('Time since iteration start (s)')
        ax.set_ylabel('cores owned')
        ax.set_title(f'dugnad — core ownership over time ({protocol})')
        ax.legend(fontsize='small')
        plt.tight_layout()
        outname = f'core-ownership-dugnad-{protocol}.pdf'
        plt.savefig(outname)
        plt.close(fig)
        print(f'wrote {outname}')
    else:
        print(f'no core-*-{protocol}.stats found, skipping core-ownership plot')
