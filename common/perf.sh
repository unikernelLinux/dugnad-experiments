#!/bin/bash
# common/perf.sh -- shared perf-record/perf-stat/FlameGraph helpers.
#
# Sourced by run-one.sh alongside common/baremetal-runner.sh and
# common/inventory.sh, so these functions are available to every
# exp-runner without any per-experiment sourcing.

# perf_record_start out_var target_ssh pid outfile
#
# Starts `perf record` on the target (via target_ssh, e.g.
# "sshpass -p root ssh ... root@$target_ip") sampling the given pid,
# backgrounded locally. --call-graph dwarf captures full stacks without
# requiring frame pointers. Writes the local ssh process's PID into
# out_var (a nameref to a variable in the CALLER's shell) -- pass it to
# perf_stop to wait for the remote perf to flush and exit.
#
# Must be called as a plain statement, e.g. `perf_record_start pid "$ssh"
# ...`, never via `pid=$(perf_record_start ...)`: command substitution
# runs the function in a subshell, and a background job started there is
# (a) not a real child of the caller's shell once that subshell exits, so
# perf_stop's later `wait "$ssh_pid"` silently fails instead of actually
# waiting, and (b) inherits the subshell's stdout, which is the pipe
# `$(...)` reads until EOF -- since perf keeps that pipe open for the
# entire capture (until perf_stop's SIGINT, well after the benchmark
# starts), the command substitution itself hangs. A nameref out-param
# avoids both: the background job is started directly in the caller's own
# shell, no subshell involved.
perf_record_start() {
	local -n _perf_record_start_out=$1
	local target_ssh=$2 pid=$3 outfile=$4
	$target_ssh "perf record -F 99 --call-graph dwarf -p $pid -o $outfile" >/dev/null 2>&1 &
	_perf_record_start_out=$!
	sleep 2
}

# perf_stat_start out_var target_ssh events pid outfile
#
# Same shape as perf_record_start (see its comment for why out_var is a
# nameref instead of an echoed/captured return value), but runs
# `perf stat -e $events` instead of `perf record`. -x, produces the
# machine-parseable comma-separated format common/perfstat.py's
# parse_perfstat_csv() expects (perf's own documented example for
# --field-separator).
perf_stat_start() {
	local -n _perf_stat_start_out=$1
	local target_ssh=$2 events=$3 pid=$4 outfile=$5
	$target_ssh "perf stat -e $events -p $pid -x, -o $outfile" >/dev/null 2>&1 &
	_perf_stat_start_out=$!
	sleep 2
}

# perf_stat_start_system out_var target_ssh events outfile
#
# System-wide sibling of perf_stat_start (same nameref/background contract --
# see perf_record_start's comment): counts $events across every CPU on the
# target with `perf stat -a` instead of attributing to a single pid. Used by
# the single-app perf experiments, where much of dugnad's work runs in the
# per-cpu kernel worker threads rather than the memcached process, so pid
# scoping would count a different fraction of the real work than it does for
# baseline. Stopped by perf_stop, same as the others.
perf_stat_start_system() {
	local -n _perf_stat_start_system_out=$1
	local target_ssh=$2 events=$3 outfile=$4
	$target_ssh "perf stat -e $events -a -x, -o $outfile" >/dev/null 2>&1 &
	_perf_stat_start_system_out=$!
	sleep 2
}

# perf_sched_start out_var target_ssh outfile
#
# Same background-with-nameref shape as perf_stat_start (see its comment for
# why out_var is a nameref, not a captured echo), but runs `perf sched record`
# -- a system-wide capture of the scheduler tracepoints
# (sched_switch/sched_wakeup/...) needed to reconstruct per-task wake-to-run
# (run-queue) latency offline with `perf sched latency`/`timehist`. Stopped by
# perf_stop (pkill -INT perf), same as the other captures.
perf_sched_start() {
	local -n _perf_sched_start_out=$1
	local target_ssh=$2 outfile=$3
	$target_ssh "perf sched record -o $outfile" >/dev/null 2>&1 &
	_perf_sched_start_out=$!
	sleep 2
}

# perf_stop target_ssh ssh_pid...
#
# Signals every backgrounded `perf` process on the target to stop and
# flush its output file, then waits for the local ssh process(es) that
# were driving it -- ssh_pid must have been captured directly in this
# same shell (see perf_record_start/perf_stat_start's comments), not
# through a subshell, or this wait is silently a no-op. A single
# `pkill -INT perf` on the target stops every perf process there at
# once, so this works unchanged whether one perf_*_start call preceded
# it (single-app experiments) or two (cotenant's concurrent per-instance
# captures, both literally named "perf" on the target).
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
