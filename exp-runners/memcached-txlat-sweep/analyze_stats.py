#!/usr/bin/python3
"""Distribution / tail / warmup analysis of mutilate --save latency dumps.

Reproduces the analysis behind section 2.3 of the p99-bump investigation
(~/upcalls/p99-bump-investigation.md): the steady-state (warmup-excluded)
correction, per-request straggler rate, temporal clustering of stragglers,
and tail percentiles -- from the raw mutilate `.stats` sample dumps.

Input files (in the directory given, default cwd):
    mutilate-<system>-<qps>.stats   two columns: timestamp_s  latency_us
                                    (mutilate --save format)

Why this matters: aggregate p99 is contaminated by a ~1s warmup burst that
inflates baseline's tail (85-94% of baseline's stragglers land in the first
second). Comparing systems on aggregate p99 is therefore misleading; compare
the warmup-excluded steady state.

Usage:
    ./analyze_stats.py [results_dir] [--warmup SEC] [--straggler-us US]
                       [--temporal-qps QPS]
"""
import argparse
import glob
import os
import re

import numpy as np

STATS_RE = re.compile(r'mutilate-([A-Za-z0-9]+)-(\d+)\.stats$')


def load(path):
    """Return (timestamps_s_from_zero, latencies_us), time-sorted."""
    d = np.loadtxt(path)
    if d.ndim != 2 or d.shape[1] < 2:
        return np.array([]), np.array([])
    order = np.argsort(d[:, 0])
    t = d[order, 0]
    return t - t[0], d[order, 1]


def pct(a, p):
    return float(np.percentile(a, p)) if len(a) else float('nan')


def discover(results_dir):
    """{(system, qps): path} for every mutilate-*-*.stats in results_dir."""
    found = {}
    for path in glob.glob(os.path.join(results_dir, 'mutilate-*-*.stats')):
        m = STATS_RE.search(os.path.basename(path))
        if m:
            found[(m.group(1), int(m.group(2)))] = path
    return found


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('results_dir', nargs='?', default='.')
    ap.add_argument('--warmup', type=float, default=1.0,
                    help='seconds treated as warmup / excluded for steady state (default 1.0)')
    ap.add_argument('--straggler-us', type=float, default=1500.0,
                    help='latency (us) above which a request counts as a straggler (default 1500)')
    ap.add_argument('--temporal-qps', type=int, default=None,
                    help='if set, print the per-second straggler histogram for this QPS level')
    args = ap.parse_args()

    files = discover(args.results_dir)
    if not files:
        print(f'no mutilate-*-*.stats under {args.results_dir!r}')
        return

    systems = sorted({s for (s, _) in files})
    qpss = sorted({q for (_, q) in files})
    thr = args.straggler_us

    # Per-(system,qps) summary: aggregate vs warmup-excluded p99, straggler
    # rate (all vs steady), and how much of the tail is warmup.
    print(f'# warmup={args.warmup}s  straggler>{thr:.0f}us\n')
    hdr = (f"{'QPS':>7} {'sys':>8} | {'p99_all':>8} {'p99_ss':>8} | "
           f"{'strag%_all':>10} {'strag%_ss':>10} {'%strag_warm':>11} | "
           f"{'p999':>8} {'max':>8}")
    print(hdr)
    print('-' * len(hdr))
    for q in qpss:
        for s in systems:
            if (s, q) not in files:
                continue
            t, l = load(files[(s, q)])
            if not len(l):
                continue
            ss = t >= args.warmup
            strag = l > thr
            n_str = int(strag.sum())
            pct_warm = 100.0 * np.sum(strag & (t < args.warmup)) / max(1, n_str)
            print(f"{q // 1000:>6}K {s:>8} | "
                  f"{pct(l, 99):>8.0f} {pct(l[ss], 99):>8.0f} | "
                  f"{100 * strag.mean():>9.2f}% {100 * (l[ss] > thr).mean():>9.2f}% "
                  f"{pct_warm:>10.0f}% | "
                  f"{pct(l, 99.9):>8.0f} {np.max(l):>8.0f}")
        print()

    # Cross-system: fraction of each system's requests above BASELINE's p99
    # (baseline is 1.00% by definition; upcall above it = the crossover).
    if 'baseline' in systems:
        print("# fraction of requests above baseline's p99 (baseline == 1.00% by definition)")
        for q in qpss:
            if ('baseline', q) not in files:
                continue
            _, bl = load(files[('baseline', q)])
            bp99 = pct(bl, 99)
            parts = []
            for s in systems:
                if (s, q) in files:
                    _, l = load(files[(s, q)])
                    parts.append(f"{s}={100 * np.mean(l > bp99):.2f}%")
            print(f"  {q // 1000:>5}K (base p99={bp99:.0f}us): " + '  '.join(parts))
        print()

    # Temporal clustering for one QPS level: are stragglers uniform in time
    # (per-request independent) or front-loaded (warmup) / bursty (periodic)?
    if args.temporal_qps is not None:
        q = args.temporal_qps
        print(f"# temporal straggler histogram at {q // 1000}K "
              f"(20 bins over the run; front-loaded = warmup, flat = steady-state)")
        for s in systems:
            if (s, q) not in files:
                continue
            t, l = load(files[(s, q)])
            ts = t[l > thr]
            if not len(t):
                continue
            bins = np.linspace(t[0], t[-1], 21)
            hist, _ = np.histogram(ts, bins=bins)
            print(f"  {s:>8}: {hist.astype(int).tolist()}")


if __name__ == '__main__':
    main()
