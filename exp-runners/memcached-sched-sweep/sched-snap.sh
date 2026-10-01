#!/bin/bash
# One-shot snapshot of scheduler/softirq accounting, dumped to stdout. Taken
# before and after each benchmark level and diffed by plot.py to attribute
# softirq (NIC RX/TX) work and ksoftirqd deferral to that level:
#
#   sirq  <core> <jiffies>   per-core cumulative softirq time (/proc/stat fld 8)
#   ksoft <pid>  <jiffies>   per-ksoftirqd-thread cumulative utime+stime
#
# Jiffies are USER_HZ; only deltas across a fixed-duration level are used, so
# the absolute unit doesn't matter for the cross-level comparison.
awk '/^cpu[0-9]/ { sub(/^cpu/, "", $1); print "sirq " $1 " " $8 }' /proc/stat
for p in $(pgrep ksoftirqd); do
	awk -v p="$p" '{ print "ksoft " p " " ($14 + $15) }' "/proc/$p/stat" 2>/dev/null
done
