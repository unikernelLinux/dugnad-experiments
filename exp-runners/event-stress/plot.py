#!/usr/bin/python3
import seaborn as sns
import pandas as pd
import matplotlib.pyplot as plt
import numpy as np
import sys
from multiprocessing import Pool
import json

def load_data(arg):
    (system, clients, size) = arg
    runs = [ '1', '2', '3', '4', '5' ]
    latencies = []
    tsc_khz = 0

    for run in runs:
        with open(f"timers-{system}-{clients}-{size}-{run}.json") as json_in:
            me = json.load(json_in)

        latencies.extend(me['transaction_latencies'])
    tsc_khz = me['tsc_khz']
    df = pd.DataFrame({'Latency in usec':latencies, 'System': system, 'Clients':clients})
    df['Latency in usec'] = df['Latency in usec'].map(lambda x: x * 1000 / tsc_khz)
    return df


if __name__ == '__main__':
    sz = sys.argv[1]
    systems = [ 'dugnad', 'epoll', 'iouring' ]
    clients = [ '1', '2', '3', '4', '8', '16', '32', '64', '128', '256' ]
    inputs = [ (sys, c, sz) for sys in systems for c in clients ]

    with Pool(15) as p:
        dfs = p.map(load_data, inputs)

    df = pd.concat(dfs).reset_index()
    sns.lineplot(data=df, x='Clients', y='Latency in usec', hue='System', errorbar='pi', err_style='band')
    plt.savefig(f"mean-latency-{sz}.pdf")
    plt.clf()


