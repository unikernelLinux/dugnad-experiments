#!/bin/bash
# common/perf.sh -- shared perf-record/perf-stat/FlameGraph helpers.
#
# Sourced by run-one.sh alongside common/baremetal-runner.sh and
# common/esi-lease.sh, so these functions are available to every
# exp-runner without any per-experiment sourcing.

# perf_record_start target_ssh pid outfile
#
# Starts `perf record` on the target (via target_ssh, e.g.
# "sshpass -p root ssh ... root@$target_ip") sampling the given pid,
# backgrounded locally. --call-graph dwarf captures full stacks without
# requiring frame pointers. Echoes the local ssh process's PID -- pass it
# to perf_stop to wait for the remote perf to flush and exit.
perf_record_start() {
	local target_ssh=$1 pid=$2 outfile=$3
	$target_ssh "perf record -F 99 --call-graph dwarf -p $pid -o $outfile" &
	local ssh_pid=$!
	sleep 2
	echo "$ssh_pid"
}

# perf_stat_start target_ssh events pid outfile
#
# Same shape as perf_record_start, but runs `perf stat -e $events`
# instead of `perf record`. -x, produces the machine-parseable
# comma-separated format common/perfstat.py's parse_perfstat_csv()
# expects (perf's own documented example for --field-separator) --
# also avoids shipping a literal tab character through the ssh command
# string, which hung perf on real hardware (root cause not fully
# isolated, but the plain comma form needs no embedded-whitespace
# quoting at all).
perf_stat_start() {
	local target_ssh=$1 events=$2 pid=$3 outfile=$4
	$target_ssh "perf stat -e $events -p $pid -x, -o $outfile" &
	local ssh_pid=$!
	sleep 2
	echo "$ssh_pid"
}

# perf_stop target_ssh ssh_pid...
#
# Signals every backgrounded `perf` process on the target to stop and
# flush its output file, then waits for the local ssh process(es) that
# were driving it. A single `pkill -INT perf` on the target stops every
# perf process there at once, so this works unchanged whether one
# perf_*_start call preceded it (single-app experiments) or two
# (cotenant's concurrent per-instance captures, both literally named
# "perf" on the target).
perf_stop() {
	local target_ssh=$1
	shift
	$target_ssh "pkill -INT perf" || true
	for ssh_pid in "$@"; do
		wait "$ssh_pid" 2>/dev/null || true
	done
	sleep 3
}

# flamegraph_tool_path exp_dir
#
# Resolves Brendan Gregg's FlameGraph.pl toolchain, checking (in order)
# exp_dir/FlameGraph, ~/FlameGraph, /usr/share/flamegraph, and cloning
# into exp_dir/FlameGraph if none of those exist. Echoes the resolved
# directory.
flamegraph_tool_path() {
	local exp_dir=$1
	local candidate
	for candidate in "${exp_dir}/FlameGraph" ~/FlameGraph /usr/share/flamegraph; do
		if [ -x "${candidate}/flamegraph.pl" ]; then
			echo "$candidate"
			return 0
		fi
	done
	git clone --depth 1 https://github.com/brendangregg/FlameGraph "${exp_dir}/FlameGraph" >&2
	echo "${exp_dir}/FlameGraph"
}

# flamegraph_render datafile vmlinux binary svg_out title fg_dir
#
# Renders a `perf record` datafile into a flamegraph SVG. Runs entirely
# locally against an already-scp'd-back datafile -- no ssh wrapper
# needed. Registers `binary` in perf's build-id cache first: --symfs
# alone doesn't correctly resolve userspace symbols for a PIE binary
# (shows up as an unresolved block instead of real function names).
flamegraph_render() {
	local datafile=$1 vmlinux=$2 binary=$3 svg_out=$4 title=$5 fg_dir=$6
	perf buildid-cache -a "$binary"
	perf script -i "$datafile" --vmlinux "$vmlinux" | \
		"${fg_dir}/stackcollapse-perf.pl" | \
		"${fg_dir}/flamegraph.pl" --title "$title" --width 1600 > "$svg_out"
}
