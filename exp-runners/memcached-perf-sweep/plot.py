#!/usr/bin/python3

import os
import re
import sys

import numpy as np
import pandas as pd
import matplotlib.pyplot as plt

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..', 'common'))
from perfstat import parse_perfstat_csv, compute_ipc  # noqa: E402

SYSTEMS = ['baseline', 'upcall']
COLORS = {'baseline': 'tab:blue', 'upcall': 'tab:orange'}

# Mirrors memcached-perf-sweep.sh's QPS_LEVELS/BENCH_TIME -- keep in sync.
QPS_LEVELS = [900000, 1000000, 1100000, 1200000, 1300000, 1400000]
BENCH_TIME_S = 20

# Metrics derived from the raw counters, one small-multiple panel each.
# Miss counters are normalized per 1000 instructions (comparable across
# load levels, unlike a raw count which just grows with more work done);
# context-switches/cpu-migrations/page-faults are normalized to a rate
# (per second) via the fixed capture duration, same reasoning.
MISS_EVENTS = ['LLC-load-misses', 'L1-dcache-load-misses', 'dTLB-load-misses']
RATE_EVENTS = ['context-switches', 'cpu-migrations', 'page-faults']

READ_ROW_RE = re.compile(
    r'^read\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+'
    r'([\d.]+)\s+([\d.]+)\s+([\d.]+)\s*$')
TOTAL_QPS_RE = re.compile(r'Total QPS = ([\d.]+)')


def load_out_summary(system, qps):
    # mutilate-{system}-{qps}.out: the plain (non --scan) summary format --
    # "read avg std min 5th 10th 90th 95th 99th" row plus a "Total QPS ="
    # line. This is what actually defines the crossover this experiment
    # exists to explain -- the perf counters alone don't show *where* it is.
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


rows = []
for system in SYSTEMS:
    for qps in QPS_LEVELS:
        path = f'perfstat-{system}-{qps}.csv'
        if not os.path.exists(path):
            print(f'no perfstat file found for {system}/{qps}, skipping')
            continue
        print(f'loading {path} …', flush=True)
        c = parse_perfstat_csv(path)
        row = {'system': system, 'qps': qps, 'ipc': compute_ipc(c)}
        instructions = c.get('instructions', np.nan)
        for e in MISS_EVENTS:
            row[e] = 1000 * c.get(e, np.nan) / instructions if instructions else np.nan
        for e in RATE_EVENTS:
            row[e] = c.get(e, np.nan) / BENCH_TIME_S
        p99, achieved = load_out_summary(system, qps)
        row['p99'] = p99 if p99 is not None else np.nan
        row['achieved_qps'] = achieved if achieved is not None else np.nan
        rows.append(row)

if not rows:
    print('no data found')
else:
    df = pd.DataFrame(rows)

    metrics = ['p99', 'ipc'] + MISS_EVENTS + RATE_EVENTS
    labels = {
        'p99': 'p99 read latency (µs)',
        'ipc': 'IPC (instructions/cycle)',
        'LLC-load-misses': 'LLC-load-misses\nper 1000 instructions',
        'L1-dcache-load-misses': 'L1-dcache-load-misses\nper 1000 instructions',
        'dTLB-load-misses': 'dTLB-load-misses\nper 1000 instructions',
        'context-switches': 'context-switches/s',
        'cpu-migrations': 'cpu-migrations/s',
        'page-faults': 'page-faults/s',
    }

    # The actual crossover this experiment exists to explain: QPS levels
    # where upcall's own p99 is worse than baseline's. Computed from the
    # data, not assumed -- shaded on every panel below so a counter that
    # also diverges there is immediately visible next to the interval it
    # needs to explain, instead of making the reader eyeball 8 separate
    # x-axes against a number they have to remember from elsewhere.
    pivot = df.pivot(index='qps', columns='system', values='p99').sort_index()
    crossover_qps = []
    if 'baseline' in pivot and 'upcall' in pivot:
        crossover_qps = pivot.index[(pivot['upcall'] > pivot['baseline'])].tolist()

    fig, axes = plt.subplots(3, 3, figsize=(15, 12))
    axes = axes.flatten()

    def _shade_crossover(ax):
        # QPS_LEVELS is an even grid, so half the step on either side of a
        # crossover point covers it without overlapping its neighbors.
        if len(QPS_LEVELS) > 1:
            half_step = (QPS_LEVELS[1] - QPS_LEVELS[0]) / 2 / 1e6
        else:
            half_step = 0.05
        for q in crossover_qps:
            ax.axvspan((q / 1e6) - half_step, (q / 1e6) + half_step,
                       color='red', alpha=0.12, zorder=0)

    for ax, metric in zip(axes, metrics):
        _shade_crossover(ax)
        for system in SYSTEMS:
            sub = df[df['system'] == system].sort_values('qps')
            if sub.empty:
                continue
            ax.plot(sub['qps'] / 1e6, sub[metric], marker='o',
                    color=COLORS[system], label=system)
        ax.set_xlabel('Requested QPS (Millions)')
        ax.set_ylabel(labels[metric])
        ax.set_title(labels[metric].split('\n')[0])

    # Unused 9th subplot slot -- shared legend instead of a duplicate one
    # per panel.
    axes[-1].axis('off')
    handles, plot_labels = axes[0].get_legend_handles_labels()
    if crossover_qps:
        handles.append(plt.Rectangle((0, 0), 1, 1, color='red', alpha=0.12))
        plot_labels.append('upcall p99 > baseline p99')
    axes[-1].legend(handles, plot_labels, loc='center', fontsize='large')

    fig.suptitle('perf stat counters vs requested QPS — baseline vs upcall (900K-1.4M)')
    plt.tight_layout()
    plt.savefig('perf-counters-vs-qps.pdf')
    plt.close()
    print('wrote perf-counters-vs-qps.pdf')

    if crossover_qps:
        print(f'\ncrossover (upcall p99 > baseline p99) at QPS: {crossover_qps}')
    else:
        print('\nno crossover found in this run (upcall p99 <= baseline p99 at every level)')

    # Also print the raw table for quick eyeballing without opening the PDF.
    print()
    print(df.sort_values(['system', 'qps']).to_string(index=False))

    # --- Divergence view: which counter's own upcall-vs-baseline gap
    # actually tracks the latency gap, instead of leaving that to eyeballing
    # two overlaid absolute-value curves per panel above. For each metric,
    # pct_diff(qps) = (upcall - baseline) / baseline * 100 at that QPS level
    # -- p99's own pct_diff *is* the crossover signal (positive = upcall
    # worse), so correlating every other counter's pct_diff against it
    # across QPS levels gives a ranked, computed answer for "which counter
    # moves like the latency does" rather than a visual guess. n is just
    # len(QPS_LEVELS) here (6) -- a real signal, not statistical proof. ---
    counter_metrics = ['ipc'] + MISS_EVENTS + RATE_EVENTS
    pct = {}
    for metric in ['p99'] + counter_metrics:
        piv = df.pivot(index='qps', columns='system', values=metric).sort_index()
        if 'baseline' not in piv or 'upcall' not in piv:
            continue
        pct[metric] = (piv['upcall'] - piv['baseline']) / piv['baseline'] * 100

    if 'p99' not in pct:
        print('\nno divergence view -- missing baseline or upcall p99 data')
    else:
        p99_pct = pct['p99']
        corr = {}
        for metric in counter_metrics:
            if metric not in pct:
                continue
            aligned = pd.concat([p99_pct, pct[metric]], axis=1, keys=['p99', metric]).dropna()
            corr[metric] = aligned['p99'].corr(aligned[metric]) if len(aligned) > 1 else np.nan

        ranked = sorted(corr.items(), key=lambda kv: abs(kv[1]) if pd.notna(kv[1]) else -1,
                         reverse=True)
        print(f'\ncorrelation with p99 latency divergence (n={len(QPS_LEVELS)} QPS levels, suggestive not conclusive):')
        for metric, r in ranked:
            print(f'  {metric:<26} r={r:+.3f}' if pd.notna(r) else f'  {metric:<26} r=n/a')

        fig, axes = plt.subplots(2, 4, figsize=(18, 8))
        axes = axes.flatten()
        for ax, (metric, r) in zip(axes, ranked):
            _shade_crossover(ax)
            ax.axhline(0, color='0.7', linewidth=1)
            ax.plot(p99_pct.index / 1e6, p99_pct.values, color='0.2',
                    linestyle='--', linewidth=1.5, label='p99 latency')
            if metric in pct:
                ax.plot(pct[metric].index / 1e6, pct[metric].values,
                        color='tab:red', marker='o', label=metric)
            ax.set_xlabel('Requested QPS (Millions)')
            ax.set_ylabel('upcall vs baseline, % diff')
            r_label = f'r={r:+.2f}' if pd.notna(r) else 'r=n/a'
            ax.set_title(f'{labels[metric].split(chr(10))[0]} ({r_label})')
        for ax in axes[len(ranked):]:
            ax.axis('off')
        axes[0].legend(fontsize='small')

        fig.suptitle('Divergence vs p99 latency (ranked by correlation, most likely cause first)')
        plt.tight_layout()
        plt.savefig('perf-counters-divergence.pdf')
        plt.close()
        print('wrote perf-counters-divergence.pdf')
