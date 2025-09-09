import seaborn as sns
import pandas as pd
import matplotlib.pyplot as plt
import numpy as np
import sys
from multiprocessing import Pool
import json

def get_stats(exp_tuple):
    (system, threads, size) = exp_tuple
    runs = [ 1, 2, 3, 4, 5 ]

    instructions = 0
    cycles = 0
    misses = 0
    i_misses = 0
    for run in runs:
        with open(f"perf-{system}-{threads}-{size}-{run}.tsv") as tsv:
            df = pd.read_csv(tsv, header=0, sep='\t')
        for idx,row in df.iterrows():
            #if row['ACCEPT_COUNT'] == 0 and row['CONNECTION_COUNT'] == 0:
                #continue
            instructions += row['INSTRUCTIONS']
            cycles += row['CYCLES']
            misses += row['CACHE_MISSES']
            i_misses += row['ICACHE_MISSES']
    return (instructions, cycles, misses, i_misses)

def plot_column(df, size, col):
    sns.lineplot(data=df, x='Thread Count', y=col, hue='System')
    plt.savefig(f'{col}-{size}.pdf')
    plt.clf()

dfs = {}
for size in [ 32, 64, 128, 256, 512, 1024, 2048, 4096, 8192, 16384, 32768 ]:
    rows = []
    for system in  ['upcall', 'threads', 'epoll', 'iouring' ]:
        for threads in [ 1, 10, 20, 30, 40, 50, 60, 70 ]:
            (inst, cycles, misses, i_misses) = get_stats((system, threads, size))
            rows.append({'Size':size, 'System': system, 'Thread Count': threads,
                         'Instructions per Transaction': inst / (threads * 200000),
                         'Cycles per Transaction': cycles / (threads * 200000),
                         'Instructions per Cycle': inst/cycles,
                         'Cache Misses per Transaction': misses / (threads * 200000),
                         'ICache Misses per Transaction': i_misses / (threads * 200000)})
    dfs[size] = pd.DataFrame(rows)

for size in [ 32, 64, 128, 256, 512, 1024, 2048, 4096, 8192, 16384, 32768 ]:
    for col in ['Instructions per Transaction', 'Cycles per Transaction', 'Instructions per Cycle',
                'Cache Misses per Transaction', 'ICache Misses per Transaction']:
        plot_column(dfs[size], size, col)
