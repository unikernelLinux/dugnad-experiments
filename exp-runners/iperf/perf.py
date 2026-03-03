#!/usr/bin/python3

import seaborn as sns
import pandas as pd
import matplotlib.pyplot as plt
import numpy as np
import sys
from multiprocessing import Pool
import json

def get_stats(exp_tuple):
    (system, clients, size) = exp_tuple
    runs = [ 1, 2, 3, 4, 5 ]

    instructions = 0
    cycles = 0
    misses = 0
    i_misses = 0
    for run in runs:
        with open(f"perf-{system}-{clients}-{size}-{run}.tsv") as tsv:
            df = pd.read_csv(tsv, header=0, sep='\t')
        for idx,row in df.iterrows():
            instructions += row['INSTRUCTIONS']
            cycles += row['CYCLES']
            misses += row['CACHE_MISSES']
            i_misses += row['ICACHE_MISSES']
    return (instructions, cycles, misses, i_misses)

def plot_column(df, size, col):
    sns.lineplot(data=df, x='Clients', y=col, hue='System')
    plt.savefig(f'{col}-{size}.pdf')
    plt.clf()

dfs = {}
#for size in [ 32, 1024, 2048, 4096, 32768 ]:
for size in [ 32, 128, 512, 1024 ]:
    rows = []
    for system in  ['upcall', 'epoll', 'iouring' ]:
        for clients in [ 4, 40, 80, 120, 160, 200, 240, 280 ]:
            (inst, cycles, misses, i_misses) = get_stats((system, clients, size))
            rows.append({'Size':size, 'System': system, 'Clients': clients,
                         'Instructions per Transaction': inst / (clients * 100000),
                         'Cycles per Transaction': cycles / (clients * 100000),
                         'Instructions per Cycle': inst/cycles,
                         'Cache Misses per Transaction': misses / (clients * 100000),
                         'ICache Misses per Transaction': i_misses / (clients * 100000)})
    dfs[size] = pd.DataFrame(rows)

#for size in [ 32, 1024, 2048, 4096, 32768 ]:
for size in [ 32, 128, 512, 1024 ]:
    for col in ['Instructions per Transaction', 'Cycles per Transaction', 'Instructions per Cycle',
                'Cache Misses per Transaction', 'ICache Misses per Transaction']:
        plot_column(dfs[size], size, col)
