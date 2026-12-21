#!/usr/bin/env python3
"""Score a memcached-cotenant-vary run directory.

Usage: score-vary.py <run directory>

A phase is the time between two shape changes of instance b (the median of
the times that its agents recorded). Phase 1 starts at the first latency
sample. No time is cut at the phase limits. p99 is of all sampled operations
of the master of that instance. Owned cores: the manager with the lower id is
taken as instance a (it starts first); this is not checked.
"""
import glob
import os
import re
import statistics
import sys


def pct(v, p):
    v = sorted(v)
    return v[min(len(v) - 1, int(len(v) * p / 100))] if v else float("nan")


def mean(v):
    return sum(v) / len(v) if v else float("nan")


def arm(d, name):
    """name is <system>-binary-<iter>. Returns the rows of the 8 phases."""
    system, it = re.match(r"(.+)-binary-(\d+)$", name).groups()
    lat = {}
    for inst in "ab":
        base = f"{d}/mutilate-{system}-{inst}-binary-{it}"
        t0 = float(open(base + ".start").read())
        lat[inst] = [(t0 + float(t), float(v)) for t, v in (l.split() for l in open(base + ".stats"))]
    by_phase = {}
    for l in open(f"{d}/shape-{name}.txt"):
        i, _, _, t = l.split()
        by_phase.setdefault(int(i), []).append(float(t))
    spread = max(max(v) - min(v) for v in by_phase.values())
    start = min(t for t, _ in lat["a"] + lat["b"])
    end = max(t for t, _ in lat["a"] + lat["b"])
    limits = [start] + [statistics.median(by_phase[i]) for i in sorted(by_phase)] + [end]

    # Requests per second of each instance, from its own counters.
    count = {"3": {}, "4": {}}
    for l in open(f"{d}/mcrate-{name}.txt"):
        t, fd, _, _, n = l.split()
        count[fd][round(float(t), 1)] = count[fd].get(round(float(t), 1), 0) + int(n)
    rate = {}
    for fd, inst in (("3", "a"), ("4", "b")):
        ts = sorted(count[fd])
        # The two counters of one sample can fall in two 0.1 s slots: join them.
        pts = []
        for t in ts:
            if pts and t - pts[-1][0] < 0.5:
                pts[-1][1] += count[fd][t]
            else:
                pts.append([t, count[fd][t]])
        rate[inst] = [((t1 + t2) / 2, (n2 - n1) / (t2 - t1)) for (t1, n1), (t2, n2) in zip(pts, pts[1:])]

    # Processor time and owned cores, each second, with the uptime as clock.
    cpu, own = {"a": [], "b": []}, {"a": [], "b": []}
    sample = f"{d}/sample-{name}.txt"
    if os.path.exists(sample):
        e1, up, _, e2 = open(f"{d}/uptime-{name}.txt").read().split()
        off = (float(e1) + float(e2)) / 2 - float(up)
        recs, cur = [], None
        for l in open(sample):
            f = l.split()
            if len(f) == 2 and re.match(r"^\d+\.\d+$", f[0]):
                cur = {"t": float(f[0]) + off, "ticks": [], "mgr": {}}
                recs.append(cur)
            elif cur is None:
                continue
            elif len(f) > 20 and f[1].startswith("("):
                cur["ticks"].append(int(f[13]) + int(f[14]))
            elif f and f[0] == "cpu" and "mgr" in f:
                m = int(f[f.index("mgr") + 1])
                cur["mgr"][m] = cur["mgr"].get(m, 0) + 1
        mgrs = sorted({m for r in recs for m in r["mgr"]})
        for r1, r2 in zip(recs, recs[1:]):
            if len(r1["ticks"]) == 2 and len(r2["ticks"]) == 2:
                for k, inst in enumerate("ab"):
                    cpu[inst].append((r2["t"], (r2["ticks"][k] - r1["ticks"][k]) / 100 / (r2["t"] - r1["t"])))
        for r in recs:
            for k, inst in enumerate("ab"):
                if k < len(mgrs):
                    own[inst].append((r["t"], r["mgr"].get(mgrs[k], 0)))

    rows = []
    for p in range(len(limits) - 1):
        lo, hi = limits[p], limits[p + 1]
        sel = lambda v: [x for t, x in v if lo <= t < hi]
        rows.append({"phase": p + 1, "b": "high" if p % 2 == 0 else "low", "secs": hi - lo,
                     **{f"{k}_{i}": f(sel(src[i])) for i in "ab" for k, f, src in
                        (("qps", mean, rate), ("p99", lambda v: pct(v, 99), lat), ("n", len, lat),
                         ("cpu", mean, cpu), ("own", mean, own))},
                     "lat": {i: sel(lat[i]) for i in "ab"}})
    return rows, spread


def main():
    d = sys.argv[1]
    names = sorted(re.match(r".*/shape-(.+)\.txt", f).group(1) for f in glob.glob(f"{d}/shape-*.txt"))
    summary = {}
    for name in names:
        try:
            rows, spread = arm(d, name)
        except (OSError, ValueError, AttributeError) as e:
            print(f"\n{name}: cannot score ({e})")
            continue
        print(f"\n{name}   (spread of one shape change over the agents: at most {spread:.2f} s)")
        print("phase  b     secs    a kQPS  b kQPS   a p99  b p99   a cpu  b cpu   a own  b own   samples a/b")
        for r in rows:
            print(f"{r['phase']:>5}  {r['b']:<4} {r['secs']:6.1f}   {r['qps_a']/1e3:6.0f}  {r['qps_b']/1e3:6.0f}  "
                  f"{r['p99_a']:6.0f} {r['p99_b']:6.0f}  {r['cpu_a']:6.2f} {r['cpu_b']:6.2f}  "
                  f"{r['own_a']:6.2f} {r['own_b']:6.2f}   {r['n_a']}/{r['n_b']}")
        system, it = name.rsplit("-binary-", 1)
        for state in ("high", "low"):
            for i in "ab":
                v = [x for r in rows if r["b"] == state for x in r["lat"][i]]
                summary.setdefault(system, {}).setdefault((state, i), {})[it] = pct(v, 99)
    print("\np99 (us) over all phases of one kind, one value for each iteration")
    print(f"{'system':<18}{'a, b high':>22}{'a, b low':>22}{'b, b high':>22}{'b, b low':>22}")
    for system, v in summary.items():
        cells = ["/".join(f"{v[k][it]:.0f}" for it in sorted(v[k])) for k in
                 (("high", "a"), ("low", "a"), ("high", "b"), ("low", "b"))]
        print(f"{system:<18}" + "".join(f"{c:>22}" for c in cells))


if __name__ == "__main__":
    main()
