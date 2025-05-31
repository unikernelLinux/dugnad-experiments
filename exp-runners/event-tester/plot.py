#!/usr/bin/python3
import seaborn as sns
import pandas as pd
import matplotlib.pyplot as plt
import numpy as np
import sys
import time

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


    transactions.sort(key=lambda x:x.duration())
    return transactions

for sz in [ '32', '64', '128', '256', '512', '1024', '2048', '4096', '8192', '16384', '32768' ]:
    for system in [ 'upcall', 'ukl' ]:
        tr = load_data(f"timers-{system}-{sz}.tsv")
        durations = pd.DataFrame([ t.duration() for t in tr ], columns=['Latency in usec'])
        print(f"System {system} size {sz} latency min {durations.min(axis=0)['Latency in usec']} max {durations.max(axis=0)['Latency in usec']}")
        fig = plt.figure()
        plt.title(f"Latency with {sz} byte payload")
        sns.histplot(data=durations)
        plt.savefig(f"latency-{system}-{sz}.pdf")
        plt.close()
