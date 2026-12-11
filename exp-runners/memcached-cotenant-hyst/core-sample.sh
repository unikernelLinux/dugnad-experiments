#!/bin/bash
# Every $1 seconds, dumps /sys/kernel/debug/dugnad/owners (per-core dugnad
# manager ownership) with a "T <t>" timestamp header, until killed.
# Dugnad-only -- the debugfs file doesn't exist under the baseline images.
#
# Also dumps each CPU's cumulative softirq jiffies from /proc/stat (field 8
# of each "cpuN ..." line), as separate "softirq N: S" lines in the same
# snapshot. Softirq time (NIC RX/TX packet processing) is NOT included in a
# process's own /proc/<pid>/stat utime+stime (see cpu-sample.sh) -- so a
# core can be doing real work attributable to an instance's traffic while
# looking idle from cpu-sample.sh's memcached-PID-only view. Recording it
# per core alongside ownership lets plot.py check whether "owns N cores but
# only shows M cores' worth of memcached CPU time" is explained by softirq
# load on the cores that instance actually owns.
interval=$1
t0=$EPOCHSECONDS
while true; do
	sleep "$interval"
	echo "T $((EPOCHSECONDS - t0))"
	cat /sys/kernel/debug/dugnad/owners 2>/dev/null
	awk '/^cpu[0-9]/ { sub(/^cpu/, "", $1); print "softirq " $1 ": " $8 }' /proc/stat
done
