#!/bin/bash
# Run one single-application memcached experiment on CloudLab:
# memcached, memcached-perf, memcached-flame or memcached-stats.
#
# memcached-stats: the Dugnad arms on the CONFIG_DUGNAD_STATS kernel, at the
# load levels of memcached-perf. Its latency is not comparable with the others.
#
# Usage: cloudlab/run.sh <experiment> [parameter file]
#
# The workload parameters come from exp-runners/<experiment>/<experiment>.sh.
# The parameter file, if any, is read after them and can replace them.
# MAX_QPS in the parameter file replaces the load range.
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
source "exp-runners/$runner/$runner.sh" || exit 1
EXP_NAME=$1
SYSTEMS="dugnad baseline dugnad-evict baseline-evict"
# ARM_KARGS[<system>]: kernel arguments for the arms of that system only.
declare -A ARM_KARGS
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
	memcached)
		arms=$((arms * $(wc -w <<< "$ITERS")))
		levels=$(seq $QPS_SCAN_MIN $QPS_SCAN_STEP $QPS_SCAN_MAX | wc -l)
		level=$((WARMUP_TIME + BENCH_TIME + 11)) ;;
	memcached-perf)
		levels=${#LOAD_LEVEL_PCTS[@]} level=$((PERF_START_DELAY + BENCH_TIME + 11)) ;;
	memcached-flame)
		levels=${#LOAD_LEVEL_PCTS[@]} level=$((PERF_START_DELAY + BENCH_TIME + 11 + 15)) ;;
	memcached-stats)
		levels=${#LOAD_LEVEL_PCTS[@]} level=$((BENCH_TIME + 11)) ;;
	*) echo "no CloudLab support for $EXP_NAME" >&2; exit 1 ;;
	esac
	echo $((60 + arms * (600 + 2 * levels * level)))
	exit
fi

# IMAGES: a directory that cloudlab/build.sh made. schedule.sh sets it.
images=${IMAGES:?set IMAGES to the directory that cloudlab/build.sh prints}
kernel=$images/vmlinuz
[ "$EXP_NAME" != memcached-stats ] || kernel=$images/vmlinuz-stats
[ -f "$kernel" ] || { echo "no $kernel" >&2; exit 1; }
target_ip=192.168.1.1
server_mem=4096
out=${OUT_DIR:-experiments/cloudlab/$EXP_NAME-$(date -u +%Y%m%dT%H%M%SZ)}
mkdir -p "$out" && cd "$out" || exit 1
exec > >(tee run.log) 2>&1

case $EXP_NAME in
memcached)       iters=$ITERS ;;
memcached-perf)  iters=1 ;;
memcached-flame) iters=1 ;;
memcached-stats) iters=1 ;;
*) echo "no CloudLab support for $EXP_NAME" >&2; exit 1 ;;
esac

log() { echo "$(date -u +%FT%TZ) $*"; }
fail() { log "FAIL $arm: $*" | tee -a failures.log; }

# Longer keepalive limit than node_ssh: a short network fault between this
# host and CloudLab must not end a load level.
ssh_opts="-n -F $SSH_CONFIG -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=8"
target_ssh="sshpass -p root ssh $ssh_opts server-exp"
on() { ssh $ssh_opts -o BatchMode=yes "$@"; }

# Driver 1 is the mutilate master, the others are agents.
drivers=($(awk '$1 == "Host" && $2 ~ /^driver[0-9]+$/ { print $2 }' "$SSH_CONFIG" | sort -V))
master=${drivers[0]}
agents=("${drivers[@]:1}")
[ ${#agents[@]} -ge 1 ] || { echo "needs two drivers or more" >&2; exit 1; }

log "install mutilate on ${#drivers[@]} drivers"
threads_per_agent=() agent_threads=0 agent_flags=
for d in "${drivers[@]}"; do
	ssh -F "$SSH_CONFIG" -o BatchMode=yes "$d" "sudo tar -C / -xz" < "$images/mutilate.tar.gz" &&
	n=$(on "$d" nproc) || { echo "$d: cannot prepare" >&2; exit 1; }
	[ "$d" == "$master" ] && { master_threads=$n; continue; }
	threads_per_agent+=("$n")
	agent_threads=$((agent_threads + n))
	agent_flags+=" -a $(ssh -F "$SSH_CONFIG" -G "$d" | awk '$1 == "hostname" { print $2 }')"
done
# MASTER_LINK_SPEED (Mb/s) in the parameter file: stop if the LAN port of the
# master, which measures the latency, is on a different port than planned.
on "$master" "d=\$(ip -o route get $target_ip | grep -o 'dev [^ ]*' | cut -d' ' -f2); sudo ethtool -i \$d; sudo ethtool \$d" > nic-master.txt
[ -z "$MASTER_LINK_SPEED" ] || grep -q "Speed: ${MASTER_LINK_SPEED}Mb/s" nic-master.txt ||
	{ echo "the LAN port of the master is not at $MASTER_LINK_SPEED Mb/s" >&2; exit 1; }

# A failed level can leave the agents in an unknown state, so each arm starts
# new ones.
start_agents() {
	local i
	for i in "${!agents[@]}"; do
		on "${agents[$i]}" "pkill -f '[/]opt/mutilate/mutilate'; sleep 1; ulimit -n 65536; nohup mutilate -T ${threads_per_agent[$i]} -A < /dev/null > /tmp/mutilate-agent.log 2>&1 &
			sleep 1; pgrep -f '[/]opt/mutilate/mutilate' > /dev/null" || { echo "${agents[$i]}: no agent" >&2; return 1; }
	done
	on "$master" "pkill -f '[/]opt/mutilate/mutilate'; rm -f /tmp/mutilate-*; true"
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
	args="-u root"
	[ "${system%%-*}" == baseline ] && args+=" -t $threads"
	args+=" -m $mem -c $conns -b $conns -o no_maxconns_fast,hashpower=19"
	log "memcached $args"
	$target_ssh "echo $conns > /proc/sys/net/core/somaxconn; ulimit -n 65536; memcached $args > /tmp/memcached.log 2>&1 < /dev/null &" || return 1
	sleep 5
	$target_ssh "pgrep memcached > /dev/null"
}

# mutilate_level seconds output-name qps [args]: a lost agent makes the master
# wait forever, so the run time has a limit.
mutilate_level() {
	local secs=$1 name=$2 qps=$3; shift 3
	on "$master" "ulimit -n 65536; timeout $((secs + 120)) mutilate $protocol_flag -s $target_ip -D 96 -d 96 -c $AGENT_CONNS $* $agent_flags --noload -Q 1000 -u $UPDATE_FRAC -i fb_ia --keysize=$KEYSIZE --valuesize=$VALUESIZE -r $KEYSPACE -q $qps --time=$secs --save=/tmp/mutilate-$name.stats > /tmp/mutilate-$name.out 2>&1"
}

net_counters='cat /proc/net/netstat /proc/net/snmp; echo softnet_stat; cat /proc/net/softnet_stat; grep -H . /sys/class/net/*/statistics/*; for i in /sys/class/net/*; do ethtool -S ${i##*/} 2>/dev/null; ethtool -g ${i##*/} 2>/dev/null; done'
cpu_time="grep -E '^(cpu|softirq)' /proc/stat"

levels_memcached() {
	local qps name
	$target_ssh "$net_counters" > "netcnt-target-$system-$protocol-$iter-pre.txt"
	on "$master" "$net_counters" > "netcnt-master-$system-$protocol-$iter-pre.txt"
	for qps in $(seq $QPS_SCAN_MIN $QPS_SCAN_STEP $QPS_SCAN_MAX); do
		name=$system-$protocol-$iter-$qps
		$target_ssh "$cpu_time" > "procstat-target-$name-pre.txt"
		mutilate_level $((WARMUP_TIME + BENCH_TIME)) "$name" "$qps" ||
			{ fail "$protocol $qps QPS: mutilate rc=$?"; return 1; }
		$target_ssh "$cpu_time" > "procstat-target-$name-post.txt"
		$target_ssh "$net_counters" > "netcnt-target-$name.txt"
		on "$master" "$net_counters" > "netcnt-master-$name.txt"
	done
	# ethtool fails on some interfaces; that is not a failure of the arm.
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
	local pct qps name dbg=/sys/kernel/debug/dugnad owners_pid
	mkdir -p "stats-$system"
	for pct in "${LOAD_LEVEL_PCTS[@]}"; do
		qps=$((TARGET_QPS * pct / 100)) name=$system-$protocol-p$pct
		$target_ssh "echo 1 > $dbg/submit_ns; for f in $dbg/managers/*; do echo 1 > \$f; done" ||
			{ fail "$protocol $pct%: no counters, is this the stats kernel?"; return 1; }
		sample_owners "$name"
		mutilate_level $BENCH_TIME "$name" $qps -C $DRIVER_CONNS ||
			{ fail "$protocol $pct%: mutilate rc=$?"; return 1; }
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
	boot server - "$kernel" "$images/memcached-${system%%-*}-initrd.cpio.gz" "$arm" "$TARGET_KARGS ${ARM_KARGS[$system]}" 1 ||
		{ fail "boot"; return 1; }
	start_memcached || { fail "start of memcached"; return 1; }
	start_agents || { fail "start of the agents"; return 1; }
	on "$master" "ulimit -n 65536; timeout 300 mutilate --binary -s $target_ip -T $master_threads -c 1 -d 64 --keysize=$KEYSIZE --valuesize=$VALUESIZE -r $KEYSPACE --loadonly" ||
		{ fail "load of the keys"; return 1; }
	for protocol in ascii binary; do
		protocol_flag=
		[ $protocol == binary ] && protocol_flag=--binary
		log "$arm $protocol"
		case $EXP_NAME in
		memcached)       levels_memcached ;;
		memcached-perf)  levels_perf stat ;;
		memcached-flame) levels_perf record ;;
		memcached-stats) levels_stats ;;
		esac || return 1
	done
}

# Copy everything that the arm left, also after a failure.
collect() {
	on "$master" "bash -c 'exec 3<>/dev/tcp/$target_ip/11211; printf \"stats\\r\\n\" >&3; while read -t 5 -r l <&3; do echo \"\$l\"; [[ \$l == END* ]] && break; done'" > "mcstats-$arm.txt" 2> /dev/null
	$target_ssh "cat /tmp/memcached.log" > "memcached-$arm.log" 2>&1
	scp -qC -F "$SSH_CONFIG" -o BatchMode=yes "$master:/tmp/mutilate-*" . || fail "copy of the mutilate results"
	[ "$EXP_NAME" == memcached ] || [ "$EXP_NAME" == memcached-stats ] ||
		sshpass -p root scp -qC -F "$SSH_CONFIG" "server-exp:/tmp/perf*-$system-*" . || fail "copy of the perf results"
}

{ echo "experiment $EXP_NAME, systems $SYSTEMS, iterations $iters"
  echo "kernel arguments $TARGET_KARGS AFFINITY=1"
  for s in $SYSTEMS; do [ -z "${ARM_KARGS[$s]}" ] || echo "kernel arguments, $s only: ${ARM_KARGS[$s]}"; done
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
cleanup server
log "DONE, failures: $(cat failures.log 2> /dev/null | wc -l)"
