#!/usr/bin/env python3
"""Score a memcached-cotenant-perf directory: score-cotperf.py <dir>

Per-request counts use the per-pid pass. The system-wide pass also counts the
idle loop (max_cstate=0), so its hardware counts are not divided by requests."""
import collections, glob, os, re, sys

os.chdir(sys.argv[1])

def stat(f):
    d = {}
    for l in open(f):
        c = l.strip().split(',')
        if len(c) < 6 or l.startswith('#'):
            continue
        if c[4] != '100.00':
            sys.exit(f"{f}: {c[2]} counted {c[4]}%: not valid")
        d[c[2]] = float(c[0])
        if c[2] == 'task-clock':
            d['secs'] = float(c[0]) / 1000 / float(c[5])
    return d

def mut(f):
    t = open(f).read()
    n = int(re.search(r'Misses = (\d+)', t).group(1))
    if n:
        print(f"note: {f}: {n} misses", file=sys.stderr)
    return (float(re.search(r'Total QPS = (\S+)', t).group(1)),
            float(re.search(r'^read(?:\s+\S+){7}\s+(\S+)', t, re.M).group(1)))

R = collections.defaultdict(dict)
for f in glob.glob('perfstat-*.csv'):
    m = re.match(r'perfstat-(.+)-binary-(\d+)-(sys|a|b)\.csv', f)
    R[(m.group(1), int(m.group(2)))][m.group(3)] = stat(f)
systems = [s for s in ('dugnad-yield', 'dugnad', 'baseline-shared', 'baseline') if any(k[0] == s for k in R)]
levels = sorted({k[1] for k in R})

print("per instance, per-pid pass (softirq that interrupts the instance is included)")
print(f"{'arm':16s}{'load':>6s} i {'QPS':>8s}{'p99us':>7s}{'cores':>6s}{'cyc/rq':>8s}{'ins/rq':>8s}{'IPC':>6s}"
      f"{'LLC/rq':>8s}{'L1/rq':>7s}{'dTLB/rq':>8s}{'cs/rq':>7s}{'migr/s':>8s}")
for s in systems:
    for q in levels:
        for i in 'ab':
            p = R[(s, q)][i]
            qps, p99 = mut(f'mutilate-{s}-{i}-binary-{q}-pid.out')
            n = qps * p['secs']
            print(f"{s:16s}{q/1e6:5.2f}M {i} {qps:8.0f}{p99:7.0f}{p['task-clock']/1000/p['secs']:6.2f}"
                  f"{p['cycles']/n:8.0f}{p['instructions']/n:8.0f}{p['instructions']/p['cycles']:6.2f}"
                  f"{p['LLC-load-misses']/n:8.2f}{p['L1-dcache-load-misses']/n:7.1f}{p['dTLB-load-misses']/n:8.2f}"
                  f"{p['context-switches']/n:7.3f}{p['cpu-migrations']/p['secs']:8.0f}")

print("\nsystem pass; rest = sys - a - b of the pid pass, scaled by time: idle loop + softirq outside the instances")
print(f"{'arm':16s}{'load':>6s}{'QPS a+b':>9s}{'p99 a':>7s}{'p99 b':>7s}{'cs/s':>9s}{'migr/s':>8s}{'pf/s':>7s}"
      f"{'rest cores':>11s}{'rest cyc %':>11s}")
for s in systems:
    for q in levels:
        y, a, b = (R[(s, q)][k] for k in ('sys', 'a', 'b'))
        (qa, pa), (qb, pb) = (mut(f'mutilate-{s}-{i}-binary-{q}-sys.out') for i in 'ab')
        rate = lambda d, e: d[e] / d['secs']
        rest = lambda e: rate(y, e) - rate(a, e) - rate(b, e)
        print(f"{s:16s}{q/1e6:5.2f}M{qa+qb:9.0f}{pa:7.0f}{pb:7.0f}{rate(y,'context-switches'):9.0f}"
              f"{rate(y,'cpu-migrations'):8.0f}{rate(y,'page-faults'):7.0f}{rest('task-clock')/1000:11.2f}"
              f"{100*rest('cycles')/rate(y,'cycles'):11.1f}")
