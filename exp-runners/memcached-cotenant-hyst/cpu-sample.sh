#!/bin/bash
# Polls, every $5 seconds: /proc/<pid>/stat for two memcached instances, and
# each instance's own memcached "stats" protocol response (for real,
# ground-truth cumulative request counts -- independent of anything about
# mutilate's master/agent split or --measure_qps, unlike the mutilate-side
# .stats files). Prints "t utime_stime_a utime_stime_b reqs_a reqs_b" (raw
# cumulative jiffies and cumulative cmd_get+cmd_set, not rates -- that
# division happens client-side in plot.py, same as every other stats file
# in this experiment) until killed. Run in the background on the target for
# the duration of one timed benchmark window; see memcached-cotenant.sh's
# run().
pid_a=$1
pid_b=$2
port_a=$3
port_b=$4
interval=$5
t0=$EPOCHSECONDS

# Opens a raw TCP connection to a local memcached instance via bash's
# built-in /dev/tcp (no nc/netcat needed, matching this image's otherwise
# very minimal userland), sends the classic text-protocol "stats" command,
# and sums cmd_get+cmd_set from the response into a single cumulative
# request count. -t 1 per line read bounds how long a stuck/slow response
# can hold this sampler up.
# Prints "nan" (not a fake 0) on any connect/timeout/partial failure --
# reqs_a/reqs_b are cumulative counters, so a bogus 0 would poison the
# diff-based rate on both sides of it. plot.py's pandas pipeline already
# treats "nan" as a missing sample and skips it.
_mc_reqs() {
	local port=$1 get=0 set=0 line ok=0
	exec 3<>"/dev/tcp/127.0.0.1/$port" 2>/dev/null || { echo nan; return; }
	printf 'stats\r\n' >&3
	while IFS= read -r -t 1 line <&3; do
		line=${line%$'\r'}
		if [ "$line" = "END" ]; then ok=1; break; fi
		case "$line" in
			"STAT cmd_get "*) get=${line##* } ;;
			"STAT cmd_set "*) set=${line##* } ;;
		esac
	done
	exec 3<&- 3>&-
	if [ "$ok" = "1" ]; then echo $((get + set)); else echo nan; fi
}

while true; do
	sleep "$interval"
	# Fields 14/15 (utime/stime) by plain whitespace split -- valid as long
	# as field 2 (comm) has no embedded space/paren, true for the literal
	# "memcached" this is pointed at, but not proc(5) in general.
	ua=$(awk '{print $14+$15}' /proc/$pid_a/stat 2>/dev/null)
	ub=$(awk '{print $14+$15}' /proc/$pid_b/stat 2>/dev/null)
	ra=$(_mc_reqs "$port_a")
	rb=$(_mc_reqs "$port_b")
	echo "$((EPOCHSECONDS - t0)) ${ua:-0} ${ub:-0} ${ra:-nan} ${rb:-nan}"
done
