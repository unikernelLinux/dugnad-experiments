#!/bin/bash
# Every $1 seconds, dumps /sys/kernel/debug/upcall/owners (per-core upcall
# manager ownership) with a "T <t>" timestamp header, until killed.
# Upcall-only -- the debugfs file doesn't exist under the baseline images.
interval=$1
t0=$EPOCHSECONDS
while true; do
	sleep "$interval"
	echo "T $((EPOCHSECONDS - t0))"
	cat /sys/kernel/debug/upcall/owners 2>/dev/null
done
