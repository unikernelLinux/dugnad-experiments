#!/usr/bin/python3
import seaborn as sns
import pandas as pd
import matplotlib.pyplot as plt
import numpy as np
import sys
import time
from multiprocessing import Pool

class Transaction:
    labels=["CONNECT START", "CONNECT DONE", "SEND START", "SEND DONE", "RECV START", "RECV DONE"]
    
    class Event:
        def __init__(self, label, time):
            self._label = label
            self._time = time

    def __init__(self, tsc_khz):
        self._events = []
        self._start_time = 0
        self._end_time = 0
        self._tsc_khz = tsc_khz

    def add_event(self, event):
        if self._start_time == 0 or self._start_time > event._time:
            self._start_time = event._time
        if self._end_time == 0 or self._end_time < event._time:
            self._end_time = event._time
        self._events.append(event)
        self._events.sort(key=lambda x:x._time)
        
    def duration(self):
        return ((float)(self._end_time - self._start_time) / self._tsc_khz) * 1000


def load_data(path):
    transactions = []
    raw = pd.read_csv(path, sep="\t")
    raw.sort_values(['WORKER', 'CLIENT', 'TRANSACTION ID', 'EVENT ID', 'TSC'], ascending=[True, True, True, True, True], inplace=True)
    maxes = raw.max(axis=0)
    worker = 0
    client = 0
    transaction = 0
    tsc_khz = raw['TSC_KHZ'][0]

    while worker <= maxes["WORKER"] or client <= maxes["CLIENT"] or transaction <= maxes["TRANSACTION ID"]:
        df = raw.loc[(raw['WORKER'] == worker) & (raw['CLIENT'] == client) & (raw['TRANSACTION ID'] == transaction)]
        tr = Transaction(tsc_khz)

        for row in df.iterrows():
            tr.add_event(Transaction.Event(row[1]['EVENT ID'], row[1]['TSC']))
            
        transactions.append(tr)

        transaction += 1
        if transaction > maxes['TRANSACTION ID']:
            transaction = 0
            client += 1
            if client > maxes['CLIENT']:
                client = 0
                worker += 1
                if worker > maxes['WORKER']:
                    break

    return transactions


def gen_frame(arg):
    (system, size) = arg
    frames = []
    for run in [ '1', '2', '3', '4', '5']:
        frames.append(load_data(f"timers-{system}-{size}-{run}.tsv"))
    df = pd.DataFrame({'System': system, 'Payload Size (bytes)': int(size),
                         'Latency (usec)': [x.duration() for frame in frames for x in frame]})
    return df


systems = [ 'upcall', 'threads', 'ukl' ]
sizes = [ '32', '64', '128', '256', '512', '1024', '2048', '4096', '8192', '16384', '32768' ]
inputs = [ (sys, sz) for sys in systems for sz in sizes ]
with Pool(len(inputs)) as p:
    dfs = p.map(gen_frame, inputs)

xmax = 0
for df in dfs:
    local = df['Latency (usec)'].max()
    if local > xmax:
        xmax = local

#leave a little room to the right for max
xmax = xmax * 1.01

width = xmax / 200
bins = []
for i in range(1,200):
    bins.append(width * i)
    
for df in dfs:
    system = df['System'][0]
    size = df['Payload Size (bytes)'][0]
    fig = sns.histplot(data=df['Latency (usec)'], stat='count', bins=bins)
    plt.axis([0,xmax, 0, 80000])
    fig.axvline(df['Latency (usec)'].max(), color='red', label='p100')
    plt.legend()
    plt.savefig(f"latency-{system}-{size}-histogram.pdf")
    plt.clf()

all = pd.concat(dfs, axis=0)
# Print some stats on the collection
print(all.groupby(['Payload Size (bytes)', 'System']).agg(
        {
            'Latency (usec)': ['min', 'max', 'mean', 'median'],
        }).sort_values(['Payload Size (bytes)', 'System']))
sns.boxplot(data=all, x='Payload Size (bytes)', y='Latency (usec)', hue='System', linewidth=0.4)
plt.savefig("echo-latency.pdf")
plt.clf()

quantiles = pd.DataFrame(columns=['Payload', 'System', 'p0', 'p10', 'p50', 'p90', 'p99', 'p99.9', 'p99.99', 'p100'])
for df in dfs:
    p0 = df['Latency (usec)'].quantile(0)
    p10 = df['Latency (usec)'].quantile(0.1)
    p50 = df['Latency (usec)'].quantile(0.5)
    p90 = df['Latency (usec)'].quantile(0.9)
    p99 = df['Latency (usec)'].quantile(0.99)
    p999 = df['Latency (usec)'].quantile(0.999)
    p9999 = df['Latency (usec)'].quantile(0.9999)
    p100 = df['Latency (usec)'].quantile(1.0)
    quantiles.loc[len(quantiles)] = {'Payload': df['Payload Size (bytes)'][0], 'System': df['System'][0],
                                    'p0': p0, 'p10': p10 - p0, 'p50': p50 - p10, 'p90': p90 - p50,
                                    'p99': p99 - p90, 'p99.9': p999 - p99, 'p99.99': p9999 - p999, 'p100': p100 - p9999}
quantiles.sort_values(by=['Payload', 'System'], inplace=True)
quantiles.set_index(['Payload', 'System'], inplace=True)
quantiles.plot(kind='bar', stacked=True, width=0.95, log=True)
plt.ylim((0,10000000))
plt.ylabel('Latency in usec (Log Scale)')
plt.savefig('latency-stacked-bar.pdf',dpi=300, bbox_inches = "tight")
plt.clf()
