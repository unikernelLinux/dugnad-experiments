#!/bin/python3

import seaborn as sns
import pandas as pd
import matplotlib.pyplot as plt
import numpy as np

import sys

sns.set(rc={'figure.figsize':(12,8)})

def load_data(path):
    raw = pd.read_csv(path, sep=' ', names=['event','count','time'],
            header=None)
    wakes = pd.DataFrame(raw.loc[raw['event'] == 'w'])
    reads = pd.DataFrame(raw.loc[raw['event'] == 'r'])
    wakes.drop(['event', 'count'], axis=1, inplace=True)
    reads.drop(['event', 'count'], axis=1, inplace=True)
    wakes = wakes.reset_index(drop=True)
    reads = reads.reset_index(drop=True)
    return reads.subtract(wakes)

if len(sys.argv) < 2:
    print("Missing path to data file.")
    exit(1)

times = load_data(sys.argv[1])
print(times.describe())
total = sns.histplot(data=times, x="time", binwidth=2000, log_scale=(False,10))
total.set(xlabel='Time (nanoseconds)')
fig = total.get_figure()
fig.savefig('all_times.png')
plt.clf()

bulk = times.drop(times.loc[times['time']>10000].index)
print(bulk.describe())

most = sns.histplot(data=bulk, x="time", binwidth=10)
most.set(xlabel='Time (nanoseconds)')
fig = most.get_figure()
fig.savefig('most_times.pdf')
plt.clf()

tail = times.drop(times.loc[times['time']<=10000].index)
print(tail.describe())

long = sns.histplot(data=tail, x="time", binwidth=100)
long.set(xlabel='Time (nanoseconds)')
fig = long.get_figure()
fig.savefig('long_tail.pdf')

