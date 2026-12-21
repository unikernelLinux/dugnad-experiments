#!/bin/bash
# Run one memcached experiment on CloudLab: memcached, memcached-perf,
# memcached-flame, memcached-stats, memcached-cotenant, memcached-cotenant-vary,
# memcached-cotenant-perf, memcached-cotenant-flame or
# memcached-cotenant-vary-perf.
#
# memcached-cotenant: two instances on one server, each with its own master
# (driver1, driver2) and half of the agents. Both get the same constant load;
# a level is named by the combined load. Binary protocol only. The systems are
# dugnad* (no CPU setting) and baseline-static, baseline-shared,
# baseline-cgroup, with the CPU modes of exp-runners/memcached-cotenant.
# ARM_KERNEL[<system>] in the parameter file: that system boots this kernel
# file, not the one of the build.
#
# memcached-cotenant-vary: the same two instances, one measurement for each
# arm. Instance a holds VARY_QPS. Instance b starts at VARY_QPS; at each
# VARY_PHASE s its agents get "add VARY_SHAPE", then "add -VARY_SHAPE", on the
# console of the mutilate variable-load branch, for VARY_PHASES phases. Each
# agent of b has one ssh connection for this, open for the whole arm.
# shape-*.txt has the time of each change, mutilate-*.start the start time of
# each master (the origin of the time in its .stats file).
#
# memcached-cotenant-perf, memcached-cotenant-flame: the two instances at the
# combined loads of COTENANT_PERF_QPS, with the load commands of
# memcached-cotenant and the perf settings of memcached-perf. perf: each load
# runs two times, with a "perf stat" for the system (perfstat-*-sys.csv), then
# with one for each instance (-a, -b): the hardware counters of the d430 do
# not serve the three together.
# flame: one system-wide "perf record"; its samples have the pid.
# memcached-cotenant-vary-perf: memcached-cotenant-vary with a "perf stat" for
# each instance, and one for the system with the software events only, in
# intervals of 1 s. perfstart-*.txt: uptime at their start.
#
# memcached-stats: the Dugnad arms on the CONFIG_DUGNAD_STATS kernel, at the
# load levels of memcached-perf. Its latency is not comparable with the others.
#
# Usage: cloudlab/run.sh <experiment> [parameter file]
#
# The workload parameters come from exp-runners/<experiment>/<experiment>.sh.
# The parameter file, if any, is read after them and can replace them.
# MAX_QPS in the parameter file replaces the load range.
# ANCHOR_DUMP=1 with memcached-stats: each level saves the state and trace of
# all anchors, with the fd and socket tables of the server, and the
# "stats conns" answer of memcached, 3 s before its end.
# TCP_DUMP=1 with TCP_QUEUES=1: each agent captures the packet headers of a
# level, and the sweep keeps those of the sockets that were idle at its end.
# TCP_QUEUES=1 in the parameter file: the sweep saves /proc/net/tcp of the
# server each 5 s in each level, to find connections with unread data.
# Results: experiments/cloudlab/<experiment>-<UTC time>/
#
# An arm that fails is logged in failures.log, its partial data is kept, and
# the run continues with the next arm. There are no retries.
[ $# -ge 1 ] || { grep '^# Usage' "$0"; exit 1; }
params=${2:+$(realpath "$2")}
cd "$(dirname "$0")/.." || exit 1
export SSH_CONFIG=${SSH_CONFIG:-$PWD/cloudlab/ssh_config}
source common/cloudlab-runner.sh
source common/inventory.sh
source common/perf.sh
runner=$1
[ "$1" == memcached-stats ] && runner=memcached-perf
[[ $1 == memcached-cotenant* ]] && runner=memcached cotenant=1
source "exp-runners/$runner/$runner.sh" || exit 1
EXP_NAME=$1
[[ $1 == memcached-cotenant-vary* ]] && vary=1
[[ $1 == memcached-cotenant*-perf || $1 == memcached-cotenant-flame ]] &&
	eval "$(source exp-runners/memcached-perf/memcached-perf.sh; declare -p PERF_EVENTS PERF_START_DELAY BENCH_TIME)"
COTENANT_PERF_QPS="1200000 1950000 2250000"
SYSTEMS="dugnad baseline dugnad-evict baseline-evict"
# ARM_KARGS[<system>]: kernel arguments for the arms of that system only.
declare -A ARM_KARGS ARM_KERNEL
protocols="ascii binary"
[ -z "$cotenant" ] || protocols=binary
# With fb_ia (shape 0.154971), 0.4225 more shape is half the rate.
VARY_QPS=900000 VARY_PHASE=140 VARY_PHASES=8 VARY_SHAPE=0.4225
[ -n "$params" ] && { source "$params" || exit 1; }
[ "$EXP_NAME" != memcached-stats ] || SYSTEMS=$(for s in $SYSTEMS; do [ "${s%%-*}" != dugnad ] || echo -n "$s "; done)
# MAX_QPS sets the load range: the sweep goes up to it in steps of 5%, and it
# is the 100% level of the perf and flame experiments.
[ -n "$MAX_QPS" ] &&
	QPS_SCAN_MIN=$((MAX_QPS / 20)) QPS_SCAN_STEP=$((MAX_QPS / 20)) QPS_SCAN_MAX=$MAX_QPS TARGET_QPS=$MAX_QPS

# ESTIMATE=1: print the expected run time in seconds, then stop. Measured in
# the xl170 run of 2026-12-14: an arm needs 600 s to boot and load the keys, a
# level needs 11 s more than its load time, and the copy of the perf data of a
# flame level needs 15 s.
if [ -n "$ESTIMATE" ]; then
	arms=$(wc -w <<< "$SYSTEMS")
	case $EXP_NAME in
	memcached|memcached-cotenant)
		arms=$((arms * $(wc -w <<< "$ITERS")))
		levels=$(seq $QPS_SCAN_MIN $QPS_SCAN_STEP $QPS_SCAN_MAX | wc -l)
		level=$((WARMUP_TIME + BENCH_TIME + 11)) ;;
	memcached-cotenant-vary)
		arms=$((arms * $(wc -w <<< "$ITERS")))
		levels=1 level=$((VARY_PHASE * VARY_PHASES + 11)) ;;
	memcached-perf)
		levels=${#LOAD_LEVEL_PCTS[@]} level=$((PERF_START_DELAY + BENCH_TIME + 11)) ;;
	memcached-flame)
		levels=${#LOAD_LEVEL_PCTS[@]} level=$((PERF_START_DELAY + BENCH_TIME + 11 + 15)) ;;
	memcached-stats)
		levels=${#LOAD_LEVEL_PCTS[@]} level=$((BENCH_TIME + 11)) ;;
	memcached-cotenant-perf)
		levels=$((2 * $(wc -w <<< "$COTENANT_PERF_QPS"))) level=$((PERF_START_DELAY + BENCH_TIME + 11)) ;;
	memcached-cotenant-flame)
		levels=$(wc -w <<< "$COTENANT_PERF_QPS") level=$((PERF_START_DELAY + BENCH_TIME + 11 + 15)) ;;
	memcached-cotenant-vary-perf)
		levels=1 level=$((VARY_PHASE * VARY_PHASES + 11)) ;;
	*) echo "no CloudLab support for $EXP_NAME" >&2; exit 1 ;;
	esac
	echo $((60 + arms * (600 + $(wc -w <<< "$protocols") * levels * level)))
	exit
fi

# IMAGES: a directory that cloudlab/build.sh made. schedule.sh sets it.
images=${IMAGES:?set IMAGES to the directory that cloudlab/build.sh prints}
kernel=$images/vmlinuz
[ "$EXP_NAME" != memcached-stats ] || kernel=$images/vmlinuz-stats
[ -f "$kernel" ] || { echo "no $kernel" >&2; exit 1; }
for s in "${!ARM_KERNEL[@]}"; do [ -f "${ARM_KERNEL[$s]}" ] || { echo "no ${ARM_KERNEL[$s]}" >&2; exit 1; }; done
target_ip=192.168.1.1
server_mem=4096
out=${OUT_DIR:-experiments/cloudlab/$EXP_NAME-$(date -u +%Y%m%dT%H%M%SZ)}
mkdir -p "$out" && cd "$out" || exit 1
exec > >(tee run.log) 2>&1

case $EXP_NAME in
memcached)       iters=$ITERS ;;
memcached-cotenant) iters=$ITERS ;;
memcached-cotenant-vary) iters=$ITERS ;;
memcached-perf)  iters=1 ;;
memcached-flame) iters=1 ;;
memcached-stats) iters=1 ;;
memcached-cotenant-perf|memcached-cotenant-flame|memcached-cotenant-vary-perf) iters=1 ;;
*) echo "no CloudLab support for $EXP_NAME" >&2; exit 1 ;;
esac

log() { echo "$(date -u +%FT%TZ) $*"; }
fail() { log "FAIL $arm: $*" | tee -a failures.log; }

# Longer keepalive limit than node_ssh: a short network fault between this
# host and CloudLab must not end a load level.
ssh_opts="-n -F $SSH_CONFIG -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=8"
target_ssh="sshpass -p root ssh $ssh_opts server-exp"
on() { ssh $ssh_opts -o BatchMode=yes "$@"; }

# Driver 1 is the mutilate master, the others are agents. memcached-cotenant:
# driver 2 is the master of instance b, and the agents alternate between the
# two instances.
drivers=($(awk '$1 == "Host" && $2 ~ /^driver[0-9]+$/ { print $2 }' "$SSH_CONFIG" | sort -V))
master=${drivers[0]}
masters=("$master")
[ -z "$cotenant" ] || masters+=("${drivers[1]}")
agents=("${drivers[@]:${#masters[@]}}")
[ ${#agents[@]} -ge ${#masters[@]} ] || { echo "needs one agent or more for each master" >&2; exit 1; }

# One shared connection to the jump node and to each driver for the whole run
# (ControlPath in the ssh config): later commands open no new connection.
shared=(jump "${drivers[@]}")
shared_close() { local h; for h in "${shared[@]}"; do ssh -F "$SSH_CONFIG" -O exit "$h" 2> /dev/null; done; }
trap shared_close EXIT
for h in "${shared[@]}"; do
	ssh -F "$SSH_CONFIG" -O check "$h" 2> /dev/null ||
	ssh $ssh_opts -o BatchMode=yes -o ControlMaster=yes -o ControlPersist=yes -Nf "$h" ||
		{ echo "$h: no shared connection" >&2; exit 1; }
done

log "install mutilate on ${#drivers[@]} drivers"
threads_per_agent=() agent_threads=0 agent_flags= pool_flags=("" "") agents_b=()
for d in "${drivers[@]}"; do
	ssh -F "$SSH_CONFIG" -o BatchMode=yes "$d" "sudo tar -C / -xz" < "$images/mutilate.tar.gz" &&
	n=$(on "$d" nproc) || { echo "$d: cannot prepare" >&2; exit 1; }
	[[ " ${masters[*]} " == *" $d "* ]] && { master_threads=$n; continue; }
	h=$(ssh -F "$SSH_CONFIG" -G "$d" | awk '$1 == "hostname" { print $2 }')
	pool_flags[$((${#threads_per_agent[@]} % 2))]+=" -a $h"
	[ $((${#threads_per_agent[@]} % 2)) -eq 0 ] || agents_b+=("$d")
	threads_per_agent+=("$n")
	agent_threads=$((agent_threads + n))
	agent_flags+=" -a $h"
done
# MASTER_LINK_SPEED (Mb/s) in the parameter file: stop if the LAN port of the
# master, which measures the latency, is on a different port than planned.
for i in "${!masters[@]}"; do
	f=nic-master.txt
	[ $i -eq 0 ] || f=nic-master$((i + 1)).txt
	on "${masters[$i]}" "d=\$(ip -o route get $target_ip | grep -o 'dev [^ ]*' | cut -d' ' -f2); sudo ethtool -i \$d; sudo ethtool \$d" > $f
	[ -z "$MASTER_LINK_SPEED" ] || grep -q "Speed: ${MASTER_LINK_SPEED}Mb/s" $f ||
		{ echo "the LAN port of ${masters[$i]} is not at $MASTER_LINK_SPEED Mb/s" >&2; exit 1; }
done

# A failed level can leave the agents in an unknown state, so each arm starts
# new ones. The agent console needs an input that stays open: a named pipe
# with a process that holds its write end.
start_agents() {
	local i
	for i in "${!agents[@]}"; do
		on "${agents[$i]}" "pkill -f '[/]opt/mutilate/mutilate'; kill \$(cat /tmp/mutilate-ctl.pid 2> /dev/null) 2> /dev/null; sleep 1
			rm -f /tmp/mutilate-ctl; mkfifo /tmp/mutilate-ctl; nohup sleep infinity < /dev/null > /tmp/mutilate-ctl 2> /dev/null & echo \$! > /tmp/mutilate-ctl.pid
			ulimit -n 65536; nohup mutilate -T ${threads_per_agent[$i]} -A < /tmp/mutilate-ctl > /tmp/mutilate-agent.log 2>&1 &
			sleep 1; pgrep -f '[/]opt/mutilate/mutilate' > /dev/null" || { echo "${agents[$i]}: no agent" >&2; return 1; }
	done
	for i in "${masters[@]}"; do
		on "$i" "pkill -f '[/]opt/mutilate/mutilate'; rm -f /tmp/mutilate-*; true"
	done
	[ -z "$vary" ] || ctl_open
}

# One held connection for each agent of b: a line written to ctl_fds[i] goes
# to the console of that agent, and its time comes back in ctl-$arm-<agent>.txt.
# Opened one after the other: CloudLab refuses a burst of new connections.
ctl_fds=() ctl_pids=()
ctl_close() {
	local fd
	for fd in "${ctl_fds[@]}"; do exec {fd}>&-; done
	[ ${#ctl_pids[@]} -eq 0 ] || kill "${ctl_pids[@]}" 2> /dev/null
	ctl_fds=() ctl_pids=()
}
ctl_open() {
	local h fd n
	ctl_close
	for h in "${agents_b[@]}"; do
		rm -f "ctl-$h.fifo"; mkfifo "ctl-$h.fifo" || return 1
		ssh -F "$SSH_CONFIG" -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=8 "$h" \
			'echo ready; while read -r l; do echo "$l" > /tmp/mutilate-ctl; date +%s.%N; done' < "ctl-$h.fifo" > "ctl-$arm-$h.txt" &
		ctl_pids+=($!)
		exec {fd}> "ctl-$h.fifo"
		ctl_fds+=($fd)
		rm "ctl-$h.fifo"
		for n in $(seq 20); do grep -q ready "ctl-$arm-$h.txt" && continue 2; sleep 1; done
		echo "$h: no control connection" >&2; return 1
	done
}

# Instance a on port 11211, b on 11212. Sets pid_a and pid_b.
start_pair() {
	local threads=$1 conns=$2 args pre_a= pre_b= groups quota
	args="-u root"
	[ "${system%%-*}" == baseline ] && args+=" -t $threads"
	args+=" -m $server_mem -c $conns -b $conns -o no_maxconns_fast,hashpower=19"
	if [ "$system" == baseline-static ]; then
		# Half of the cores of each socket for each instance; SMT siblings stay together.
		groups=$($target_ssh 'for c in /sys/devices/system/cpu/cpu[0-9]*; do echo "${c##*cpu} $(cat $c/topology/core_id) $(cat $c/topology/physical_package_id)"; done' | awk '
			{ k = $3 ":" $2
			  if (!(k in g)) { ord[$3, n[$3]++] = k; if (!($3 in seen)) { seen[$3]; so[ns++] = $3 } }
			  g[k] = g[k] (g[k] == "" ? "" : ",") $1 }
			END { for (i = 0; i < ns; i++) for (j = 0; j < n[so[i]]; j++) {
			        k = ord[so[i], j]
			        if (j < int(n[so[i]] / 2)) a = a (a == "" ? "" : ",") g[k]; else b = b (b == "" ? "" : ",") g[k] }
			      print a, b }') || return 1
		pre_a="taskset -c ${groups% *}" pre_b="taskset -c ${groups#* }"
		[ -n "${groups% *}" ] && [ "${groups#* }" != "$groups" ] || return 1
	fi
	log "memcached a: $pre_a memcached $args -p 11211"
	log "memcached b: $pre_b memcached $args -p 11212"
	$target_ssh "echo $conns > /proc/sys/net/core/somaxconn; ulimit -n 65536; $pre_a memcached $args -p 11211 > /tmp/memcached-a.log 2>&1 < /dev/null & $pre_b memcached $args -p 11212 > /tmp/memcached-b.log 2>&1 < /dev/null &" || return 1
	sleep 5
	pid_a=$($target_ssh "pgrep -f 'memcached.* -p 11211'") && pid_b=$($target_ssh "pgrep -f 'memcached.* -p 11212'") || return 1
	if [ "$system" == baseline-cgroup ]; then
		# Each instance: the CPU time of half of the CPUs, and 100 ms of saved quota as burst.
		quota=$((threads / 2 * 100000))
		$target_ssh "mount -t cgroup2 none /sys/fs/cgroup 2> /dev/null; echo +cpu > /sys/fs/cgroup/cgroup.subtree_control && mkdir -p /sys/fs/cgroup/mc0 /sys/fs/cgroup/mc1 &&
			for g in mc0 mc1; do echo '$quota 100000' > /sys/fs/cgroup/\$g/cpu.max && echo 100000 > /sys/fs/cgroup/\$g/cpu.max.burst || exit 1; done
			echo $pid_a > /sys/fs/cgroup/mc0/cgroup.procs && echo $pid_b > /sys/fs/cgroup/mc1/cgroup.procs && grep -H . /sys/fs/cgroup/mc[01]/cpu.max /sys/fs/cgroup/mc[01]/cpu.max.burst /sys/fs/cgroup/mc[01]/cgroup.procs" > "cgroup-$arm.txt" || return 1
	fi
}

# Same commands as the MOC runners, with ssh in place of the serial console.
start_memcached() {
	local threads conns mem=$server_mem args
	$target_ssh /exp/net-affinity.sh || return 1
	# Adaptive moderation changes the interrupt delay with the load, which
	# distorts the latency at low load.
	$target_ssh 'for d in /sys/class/net/eth*; do d=${d##*/}; ip -o -4 addr show dev $d | grep -q " '$target_ip'/" || continue; ethtool -C $d adaptive-rx off adaptive-tx off; ethtool -g $d; ethtool -c $d; ethtool -i $d; ethtool $d; done' | tee "nic-$arm.txt"
	grep -qi "^Adaptive RX: off  TX: off" "nic-$arm.txt" || return 1
	# SERVER_LINK_SPEED (Mb/s) in the parameter file: stop if the LAN is on a
	# different port than planned.
	[ -z "$SERVER_LINK_SPEED" ] || grep -q "Speed: ${SERVER_LINK_SPEED}Mb/s" "nic-$arm.txt" ||
		{ echo "the LAN port of the server is not at $SERVER_LINK_SPEED Mb/s" >&2; return 1; }
	threads=$($target_ssh nproc) || return 1
	conns=$(( (${DRIVER_CONNS:-1} + agent_threads * AGENT_CONNS + 3 * threads) * 2 ))
	[[ $system == *-evict ]] && mem=$EVICT_MEM
	if [ -n "$cotenant" ]; then start_pair "$threads" "$conns"; return; fi
	args="-u root"
	[ "${system%%-*}" == baseline ] && args+=" -t $threads"
	args+=" -m $mem -c $conns -b $conns -o no_maxconns_fast,hashpower=19"
	log "memcached $args"
	$target_ssh "echo $conns > /proc/sys/net/core/somaxconn; ulimit -n 65536; memcached $args > /tmp/memcached.log 2>&1 < /dev/null &" || return 1
	sleep 5
	$target_ssh "pgrep memcached > /dev/null"
}

# mutilate_level seconds output-name qps [args]: a lost agent makes the master
# wait forever, so the run time has a limit. ml_master, ml_server and ml_agents
# in the environment replace the master, the server address and the agents.
mutilate_level() {
	local secs=$1 name=$2 qps=$3; shift 3
	on "${ml_master:-$master}" "ulimit -n 65536; date +%s.%N > /tmp/mutilate-$name.start; timeout $((secs + 120)) mutilate $protocol_flag -s ${ml_server:-$target_ip} -D 96 -d 96 -c $AGENT_CONNS $* ${ml_agents:-$agent_flags} --noload -Q 1000 -u $UPDATE_FRAC -i fb_ia --keysize=$KEYSIZE --valuesize=$VALUESIZE -r $KEYSPACE -q $qps --time=$secs --save=/tmp/mutilate-$name.stats > /tmp/mutilate-$name.out 2>&1"
}

net_counters='cat /proc/net/netstat /proc/net/snmp; echo softnet_stat; cat /proc/net/softnet_stat; grep -H . /sys/class/net/*/statistics/*; for i in /sys/class/net/*; do ethtool -S ${i##*/} 2>/dev/null; ethtool -g ${i##*/} 2>/dev/null; done'
cpu_time="grep -E '^(cpu|softirq)' /proc/stat"

levels_memcached() {
	local qps name tcpq_pid d h filter
	$target_ssh "$net_counters" > "netcnt-target-$system-$protocol-$iter-pre.txt"
	on "$master" "$net_counters" > "netcnt-master-$system-$protocol-$iter-pre.txt"
	for qps in $(seq $QPS_SCAN_MIN $QPS_SCAN_STEP $QPS_SCAN_MAX); do
		name=$system-$protocol-$iter-$qps
		$target_ssh "$cpu_time" > "procstat-target-$name-pre.txt"
		tcpq_pid=
		if [ -n "$TCP_QUEUES" ]; then
			$target_ssh "i=0; while [ \$i -lt $(( (WARMUP_TIME + BENCH_TIME) / 5 + 2 )) ]; do echo \"== \$(cat /proc/uptime)\"; cat /proc/net/tcp; i=\$((i + 1)); sleep 5; done" > "tcpq-$name.txt" &
			tcpq_pid=$!
		fi
		if [ -n "$TCP_DUMP" ]; then
			for d in "${agents[@]}"; do
				on "$d" "sudo rm -f /tmp/dump.pcap; sudo nohup tcpdump -Z root -i any -s 80 -B 65536 -w /tmp/dump.pcap tcp port 11211 < /dev/null > /tmp/dump.log 2>&1 &"
			done
		fi
		mutilate_level $((WARMUP_TIME + BENCH_TIME)) "$name" "$qps" ||
			{ fail "$protocol $qps QPS: mutilate rc=$?"; return 1; }
		[ -z "$tcpq_pid" ] || wait "$tcpq_pid"
		if [ -n "$TCP_DUMP" ]; then
			# Keep only the connections that were idle on the server in their last 3 samples.
			filter=
			for h in $(awk '$2 ~ /:2BCB$/ && $4 == "01" { if ($5 == "00000000:00000000") r[$3]++; else r[$3] = 0 } END { for (c in r) if (r[c] >= 3) { split(c, a, ":"); print a[2] } }' "tcpq-$name.txt"); do
				filter+="${filter:+ or }port $((16#$h))"
			done
			for d in "${agents[@]}"; do
				on "$d" "sudo pkill -INT -x tcpdump; while pgrep -x tcpdump > /dev/null; do sleep 1; done; cat /tmp/dump.log" > "tcpdump-$d-$name.log"
				[ -z "$filter" ] || on "$d" "sudo tcpdump -r /tmp/dump.pcap -w - '$filter' 2> /dev/null" > "pcap-$d-$name.pcap"
			done
		fi
		$target_ssh "$cpu_time" > "procstat-target-$name-post.txt"
		$target_ssh "$net_counters" > "netcnt-target-$name.txt"
		on "$master" "$net_counters" > "netcnt-master-$name.txt"
	done
	# ethtool fails on some interfaces; that is not a failure of the arm.
	return 0
}

# A level is named by the combined load; each instance gets half of it.
levels_cotenant() {
	local qps name stat pid rc owners_pid
	stat="$cpu_time; cat /proc/$pid_a/stat /proc/$pid_b/stat"
	for qps in $(seq $QPS_SCAN_MIN $QPS_SCAN_STEP $QPS_SCAN_MAX); do
		name=$system-$protocol-$iter-$qps
		$target_ssh "$stat" > "procstat-target-$name-pre.txt"
		sample_owners "$name"
		ml_master=${masters[0]} ml_server=$target_ip:11211 ml_agents=${pool_flags[0]} \
			mutilate_level $((WARMUP_TIME + BENCH_TIME)) "$system-a-$protocol-$iter-$qps" $((qps / 2)) &
		pid=$!
		ml_master=${masters[1]} ml_server=$target_ip:11212 ml_agents=${pool_flags[1]} \
			mutilate_level $((WARMUP_TIME + BENCH_TIME)) "$system-b-$protocol-$iter-$qps" $((qps / 2)); rc=$?
		wait $pid || rc=$?
		[ -z "$owners_pid" ] || wait "$owners_pid"
		[ $rc -eq 0 ] || { fail "$protocol $qps QPS: mutilate rc=$rc"; return 1; }
		$target_ssh "$stat" > "procstat-target-$name-post.txt"
		$target_ssh "$net_counters" > "netcnt-target-$name.txt"
	done
	return 0
}

# perf_trio record <name>: one system-wide recording.
# perf_trio stat <name> <scopes> [perf stat option]: one session for each scope:
# sys, a, b, or sys-sw (the system, only the events that need no counter).
# The first line of perfstart-*.txt is the uptime at the start. Sets perf_pids.
perf_trio() {
	local s scope events
	perf_pids=()
	if [ "$1" == record ]; then
		$target_ssh "cat /proc/uptime; exec perf record -F 99 --call-graph dwarf -a -o /tmp/perf-$2.data" > "perfstart-$2.txt" 2>&1 &
		perf_pids=($!)
	else
		for s in $3; do
			events=$PERF_EVENTS
			case $s in
			sys) scope=-a ;;
			sys-sw) s=sys scope=-a events=$(tr , '\n' <<< "$PERF_EVENTS" | grep -xE 'task-clock|cpu-migrations|context-switches|page-faults' | paste -sd,) ;;
			a) scope="-p $pid_a" ;;
			b) scope="-p $pid_b" ;;
			esac
			$target_ssh "cat /proc/uptime; exec perf stat -e $events $scope $4 -x, -o /tmp/perfstat-$2-$s.csv" > "perfstart-$2-$s.txt" 2>&1 &
			perf_pids+=($!)
		done
	fi
	sleep 2
}

# perf at the combined loads of COTENANT_PERF_QPS; each instance gets half.
levels_cotenant_perf() {
	local qps pass passes=record run pid_ma pid_mb rc owners_pid perf_pids
	[ "$1" != stat ] || passes="sys pid"
	for qps in $COTENANT_PERF_QPS; do for pass in $passes; do
		run=$qps rc=0 owners_pid=
		[ $pass == record ] || run=$qps-$pass
		ml_master=${masters[0]} ml_server=$target_ip:11211 ml_agents=${pool_flags[0]} \
			mutilate_level $((PERF_START_DELAY + BENCH_TIME)) "$system-a-$protocol-$run" $((qps / 2)) &
		pid_ma=$!
		ml_master=${masters[1]} ml_server=$target_ip:11212 ml_agents=${pool_flags[1]} \
			mutilate_level $((PERF_START_DELAY + BENCH_TIME)) "$system-b-$protocol-$run" $((qps / 2)) &
		pid_mb=$!
		sleep $PERF_START_DELAY
		case $pass in
		record) perf_trio record "$system-$protocol-$qps" ;;
		sys) perf_trio stat "$system-$protocol-$qps" sys ;;
		pid) perf_trio stat "$system-$protocol-$qps" "a b" ;;
		esac
		[ $pass == record ] || sample_owners "$system-$protocol-$run"
		sleep $BENCH_TIME
		perf_stop "$target_ssh" "${perf_pids[@]}"
		[ -z "$owners_pid" ] || wait "$owners_pid"
		wait $pid_ma || rc=$?
		wait $pid_mb || rc=$?
		[ $rc -eq 0 ] || { fail "$protocol $qps QPS, $pass: mutilate rc=$rc"; return 1; }
	done; done
}

levels_vary() {
	local name=$system-$protocol-$iter secs=$((VARY_PHASE * VARY_PHASES)) t0 i d h fd pid_ma pid_mb rc=0 samplers perf_pids=()
	local sample="cat /proc/uptime /proc/$pid_a/stat /proc/$pid_b/stat"
	[ "${system%%-*}" != dugnad ] || sample+=" /sys/kernel/debug/dugnad/owners"
	# The appliance has no date: this line relates its uptime to UTC.
	echo "$(date +%s.%N) $($target_ssh "cat /proc/uptime") $(date +%s.%N)" > "uptime-$name.txt"
	$target_ssh "i=0; while [ \$i -lt $((secs + 20)) ]; do $sample; i=\$((i + 1)); sleep 1; done" > "sample-$name.txt" &
	samplers=($!)
	# Requests that each instance (fd 3: a, fd 4: b) counted, each second.
	on "${masters[1]}" "bash -c 'exec 3<>/dev/tcp/$target_ip/11211 4<>/dev/tcp/$target_ip/11212; for ((i = 0; i < $((secs + 20)); i++)); do for fd in 3 4; do printf \"stats\\r\\n\" >&\$fd; while read -t 5 -r l <&\$fd; do [[ \$l == STAT\ cmd_[gs]et* ]] && echo \"\$(date +%s.%N) \$fd \$l\"; [[ \$l == END* ]] && break; done; done; sleep 1; done'" > "mcrate-$name.txt" &
	samplers+=($!)
	[ "$EXP_NAME" != memcached-cotenant-vary-perf ] || perf_trio stat "$name" "sys-sw a b" "-I 1000"
	t0=$(date +%s)
	ml_master=${masters[0]} ml_server=$target_ip:11211 ml_agents=${pool_flags[0]} \
		mutilate_level $secs "$system-a-$protocol-$iter" $VARY_QPS &
	pid_ma=$!
	ml_master=${masters[1]} ml_server=$target_ip:11212 ml_agents=${pool_flags[1]} \
		mutilate_level $secs "$system-b-$protocol-$iter" $VARY_QPS &
	pid_mb=$!
	for ((i = 1; i < VARY_PHASES; i++)); do
		sleep $((t0 + i * VARY_PHASE - $(date +%s)))
		d=$VARY_SHAPE
		[ $((i % 2)) -eq 1 ] || d=-$VARY_SHAPE
		for fd in "${ctl_fds[@]}"; do echo "add $d" >&$fd; done
		sleep 3
		for h in "${agents_b[@]}"; do
			sed -n "$((i + 1))s/^/$i $d $h /p" "ctl-$arm-$h.txt" >> "shape-$name.txt"
		done
		[ "$(grep -c "^$i " "shape-$name.txt")" -eq ${#agents_b[@]} ] || { rc=1; break; }
	done
	[ $rc -eq 0 ] || { fail "phase $i: no shape change on some agent"; kill $pid_ma $pid_mb; return 1; }
	wait $pid_ma || rc=$?
	wait $pid_mb || rc=$?
	[ ${#perf_pids[@]} -eq 0 ] || perf_stop "$target_ssh" "${perf_pids[@]}"
	[ $rc -eq 0 ] || { fail "mutilate rc=$rc"; return 1; }
	wait "${samplers[@]}"
	return 0
}

# Core ownership of a Dugnad arm, one sample per second for BENCH_TIME. The
# first line of a sample is the uptime. Sets owners_pid.
sample_owners() {
	owners_pid=
	[ "${system%%-*}" == dugnad ] || return 0
	$target_ssh "i=0; while [ \$i -lt $BENCH_TIME ]; do cat /proc/uptime /sys/kernel/debug/dugnad/owners; i=\$((i + 1)); sleep 1; done" > "owners-$1.txt" &
	owners_pid=$!
}

# The file names and formats are those of exp-runners/memcached-stats, in one
# directory for each system, so its plot.py can run there.
levels_stats() {
	local pct qps name dbg=/sys/kernel/debug/dugnad owners_pid anchors_pid conns_pid
	mkdir -p "stats-$system"
	for pct in "${LOAD_LEVEL_PCTS[@]}"; do
		qps=$((TARGET_QPS * pct / 100)) name=$system-$protocol-p$pct
		$target_ssh "echo 1 > $dbg/submit_ns; for f in $dbg/managers/*; do echo 1 > \$f; done" ||
			{ fail "$protocol $pct%: no counters, is this the stats kernel?"; return 1; }
		sample_owners "$name"
		anchors_pid=
		if [ -n "$ANCHOR_DUMP" ]; then
			# Before the level ends: the connections close with it.
			$target_ssh "sleep $((BENCH_TIME - 3)); echo \"== \$(cat /proc/uptime)\"; ls -l /proc/\$(pgrep memcached)/fd; cat /proc/net/tcp $dbg/anchors" > "anchors-$name.txt" &
			anchors_pid=$!
			on "$master" "sleep $((BENCH_TIME - 3)); bash -c 'exec 3<>/dev/tcp/$target_ip/11211; printf \"stats conns\\r\\n\" >&3; while read -t 5 -r l <&3; do echo \"\$l\"; [[ \$l == END* ]] && break; done'" > "conns-$name.txt" 2> /dev/null &
			conns_pid=$!
		fi
		mutilate_level $BENCH_TIME "$name" $qps -C $DRIVER_CONNS ||
			{ fail "$protocol $pct%: mutilate rc=$?"; return 1; }
		[ -z "$anchors_pid" ] || wait "$anchors_pid" "$conns_pid"
		$target_ssh "cat $dbg/submit_ns" > "stats-$system/submit_ns-$protocol-1-$qps.txt"
		$target_ssh "for f in $dbg/managers/*; do echo \"=mgr \${f##*/}\"; cat \$f; done" > "stats-$system/managers-$protocol-1-$qps.txt"
		wait "$owners_pid"
	done
	return 0
}

# levels_perf stat|record
levels_perf() {
	local pct name bench_pid perf_pid owners_pid rc events=$PERF_EVENTS
	# AMD Zen has no core LLC event. Its L3 PMU counts L3 misses (event 0x06, umask 0x01).
	[ "$1" == stat ] && $target_ssh 'test -d /sys/bus/event_source/devices/amd_l3' && events+=,amd_l3/config=0x106/
	for pct in "${LOAD_LEVEL_PCTS[@]}"; do
		name=$system-$protocol-p$pct
		mutilate_level $((PERF_START_DELAY + BENCH_TIME)) "$name" $((TARGET_QPS * pct / 100)) -C $DRIVER_CONNS &
		bench_pid=$!
		sleep $PERF_START_DELAY
		if [ "$1" == stat ]; then
			perf_stat_start_system perf_pid "$target_ssh" "$events" "/tmp/perfstat-$name.csv"
			sample_owners "$name"
		else
			perf_record_start perf_pid "$target_ssh" '$(pgrep memcached)' "/tmp/perf-$name.data"
		fi
		sleep $BENCH_TIME
		perf_stop "$target_ssh" "$perf_pid"
		[ -z "$owners_pid" ] || wait "$owners_pid"
		wait "$bench_pid"; rc=$?
		[ $rc -eq 0 ] || { fail "$protocol $pct%: mutilate rc=$rc"; return 1; }
	done
}

run_arm() {
	boot server - "${ARM_KERNEL[$system]:-$kernel}" "$images/memcached-${system%%-*}-initrd.cpio.gz" "$arm" "$TARGET_KARGS ${ARM_KARGS[$system]}" 1 ||
		{ fail "boot"; return 1; }
	$target_ssh "cat /proc/version" > "version-$arm.txt"
	start_memcached || { fail "start of memcached"; return 1; }
	start_agents || { fail "start of the agents"; return 1; }
	on "$master" "ulimit -n 65536; timeout 300 mutilate --binary -s $target_ip -T $master_threads -c 1 -d 64 --keysize=$KEYSIZE --valuesize=$VALUESIZE -r $KEYSPACE --loadonly" ||
		{ fail "load of the keys"; return 1; }
	[ -z "$cotenant" ] ||
		on "${masters[1]}" "ulimit -n 65536; timeout 300 mutilate --binary -s $target_ip:11212 -T $master_threads -c 1 -d 64 --keysize=$KEYSIZE --valuesize=$VALUESIZE -r $KEYSPACE --loadonly" ||
		{ fail "load of the keys of instance b"; return 1; }
	for protocol in $protocols; do
		protocol_flag=
		[ $protocol == binary ] && protocol_flag=--binary
		log "$arm $protocol"
		case $EXP_NAME in
		memcached)       levels_memcached ;;
		memcached-cotenant) levels_cotenant ;;
		memcached-cotenant-vary|memcached-cotenant-vary-perf) levels_vary ;;
		memcached-cotenant-perf) levels_cotenant_perf stat ;;
		memcached-cotenant-flame) levels_cotenant_perf record ;;
		memcached-perf)  levels_perf stat ;;
		memcached-flame) levels_perf record ;;
		memcached-stats) levels_stats ;;
		esac || return 1
	done
}

# Copy everything that the arm left, also after a failure.
collect() {
	on "$master" "bash -c 'exec 3<>/dev/tcp/$target_ip/11211; printf \"stats\\r\\n\" >&3; while read -t 5 -r l <&3; do echo \"\$l\"; [[ \$l == END* ]] && break; done'" > "mcstats-$arm.txt" 2> /dev/null
	[ -z "$cotenant" ] ||
		on "$master" "bash -c 'exec 3<>/dev/tcp/$target_ip/11212; printf \"stats\\r\\n\" >&3; while read -t 5 -r l <&3; do echo \"\$l\"; [[ \$l == END* ]] && break; done'" > "mcstats-b-$arm.txt" 2> /dev/null
	$target_ssh 'for f in /tmp/memcached*.log; do echo "== $f"; cat $f; done' > "memcached-$arm.log" 2>&1
	for d in "${masters[@]}"; do
		scp -qC -F "$SSH_CONFIG" -o BatchMode=yes "$d:/tmp/mutilate-*" . || fail "copy of the mutilate results of $d"
	done
	[ "$EXP_NAME" == memcached ] || [ "$EXP_NAME" == memcached-stats ] || [ "$EXP_NAME" == memcached-cotenant ] || [ "$EXP_NAME" == memcached-cotenant-vary ] ||
		sshpass -p root scp -qC -F "$SSH_CONFIG" "server-exp:/tmp/perf*-$system-*" . || fail "copy of the perf results"
}

{ echo "experiment $EXP_NAME, systems $SYSTEMS, iterations $iters"
  echo "kernel arguments $TARGET_KARGS AFFINITY=1"
  for s in $SYSTEMS; do [ -z "${ARM_KARGS[$s]}" ] || echo "kernel arguments, $s only: ${ARM_KARGS[$s]}"; done
  for s in $SYSTEMS; do [ -z "${ARM_KERNEL[$s]}" ] || echo "kernel, $s only: $(sha256sum "${ARM_KERNEL[$s]}")"; done
  [ ${#masters[@]} -eq 1 ] || echo "masters ${masters[*]}, agents of a:${pool_flags[0]}, agents of b:${pool_flags[1]}"
  echo "drivers ${drivers[*]}, agent threads ${threads_per_agent[*]}, master threads $master_threads"
  [ -n "$params" ] && { echo "parameter file $params:"; cat "$params"; }
  cat "$images/SOURCES"
  echo "kernel ${kernel##*/}"
  (cd "$images" && sha256sum vmlinuz* *.gz); } | tee setup.txt

for iter in $iters; do
	for system in $SYSTEMS; do
		arm=$system-$iter
		log "START $arm"
		run_arm && log "PASS $arm"
		collect
	done
done
ctl_close
cleanup server
log "DONE, failures: $(cat failures.log 2> /dev/null | wc -l)"
