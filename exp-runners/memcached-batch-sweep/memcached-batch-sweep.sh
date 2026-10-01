#!/bin/bash

EXP_NAME="memcached-batch-sweep"

# Completion-batch-histogram sweep, single app, upcall only.
#
# The qps-latency comparison (exp-runners/memcached) shows upcall's p99
# crossing ABOVE baseline across achieved ~1.0M-1.3M QPS, then dropping well
# below again above ~1.36M. The perf-counter sweep (memcached-perf-sweep) found
# nothing in aggregate hardware counters there -- expected, since the effect is
# a ~1% latency tail (a queueing/wakeup stall), invisible in run-averaged
# counters. This experiment instruments the mechanism directly: libupcall's
# opt-in completion-batch histogram (UPCALL_BATCH_STATS), which records, per
# worker per interval, how many completions each upcall_submit() returned.
#
# Hypothesis: in the crossover band the workers sit on the sleep/wake boundary
# -- frequent empty submits (h0, a proxy for parking) and tiny batches (h1, no
# amortization) -- and a fraction of requests eat a full wakeup latency. Above
# the band the workers stay busy and batches grow, so the tail disappears. If
# the empty-submit / small-batch fraction humps with p99 and recovers with it,
# that is the mechanism.
#
# Baseline has no libupcall and no batches, so it is not run here. The band is
# swept wide enough (900K-1.6M) to cover both the hump and the recovery. All
# other workload params match exp-runners/memcached (where the crossover lives).
KEYSPACE=500000
UPDATE_FRAC=0.2
KEYSIZE="fixed:64"
VALUESIZE="uniform:1024"

# 900K-1.6M in 100K steps: brackets the crossover (~1.0M-1.3M) AND the recovery
# (~1.4M-1.6M) so the batch regime can be seen shifting across both.
QPS_LEVELS=(900000 1000000 1100000 1200000 1300000 1400000 1500000 1600000)
BENCH_TIME=20

# Histogram sampling interval (ms) for libupcall's batch monitor thread. 100ms
# gives ~200 samples per 20s level per worker -- plenty to characterize the
# steady-state batch distribution without bloating the CSV.
BATCH_INTERVAL_MS=100

# Mutilate cluster driving load against the target: node-drivers/driver-ips
# are passed in from run-one.sh (num-drivers, default 1). Driver 0 is the
# mutilate master; the rest run as persistent agents (mutilate -A), attached
# via -a so load is generated from multiple machines at once.
DRIVER_THREADS=20
DRIVER_CONNS=8

# Where common/driver/build.sh places its output (relative to repo root).
DRIVER_BUILD="build/$EXP_NAME/driver"

# numa_balancing=disable: see memcached-perf.sh/memcached-cotenant.sh --
# same target config, same real soft-lockup risk under high packet rate.
TARGET_KARGS="bnx2x.num_queues=20 sfc.rss_cpus=20 intel_idle.max_cstate=0 processor.max_cstate=0 numa_balancing=disable"
DRIVER_KARGS="bnx2x.num_queues=20 sfc.rss_cpus=20"

build() {
	local base=$1

	rm -Rf $DRIVER_BUILD

	# Build UKL kernels
	pushd $base
	autoreconf -i
	./configure \
		--with-program=memcached
	make clean
	pushd memcached
	make stamp-memcached-dir
	pushd memcached
	git checkout vanilla
	rm -f memcached *.o config.status
	popd
	popd
	make clean
	make -j$(nproc) vmlinuz
	make upcall-initrd.cpio.gz
	mv upcall-initrd.cpio.gz memcached-baseline-initrd.cpio.gz

	autoreconf -i
	./configure \
		--with-program=memcached \
		--enable-libupcall
	pushd memcached/memcached
	git checkout upcalls
	rm -f memcached *.o config.status
	popd
	make init-clean
	make app-clean
	make upcall-initrd.cpio.gz
	mv upcall-initrd.cpio.gz memcached-upcall-initrd.cpio.gz
	popd

	# Build mutilate — the binary is picked up by the driver initramfs build below.
	pushd exp-runners/$EXP_NAME
	if [ ! -d mutilate ]; then
		git clone https://github.com/unikernelLinux/mutilate.git
	fi
	pushd mutilate
	# Pull + clean-rebuild every time, not just on first clone -- an
	# existing checkout was silently going stale (e.g. missing a zeromq
	# fix pushed upstream), and scons's configure step (zeromq detection
	# in particular) is cached, so a stale build could linger even after
	# a pull without -c.
	git pull
	scons -c
	scons
	popd
	popd

	# Stage client binaries for the driver initramfs, then build it.
	mkdir -p $DRIVER_BUILD/app
	cp exp-runners/$EXP_NAME/mutilate/mutilate $DRIVER_BUILD/app/
	common/driver/build.sh $DRIVER_BUILD

	if [ ! -f $DRIVER_BUILD/driver-vmlinuz ] || [ ! -f $DRIVER_BUILD/driver-initrd.cpio.gz ]; then
		echo "Driver build failed: missing output files" >&2
		exit 1
	fi

	if [ ! -f $base/vmlinuz ] || [ ! -f $base/memcached-upcall-initrd.cpio.gz ]; then
		echo "Upcall kernel build failed: missing output files" >&2
		exit 1
	fi

	# Copy the kernel/initrd out of the shared $base tree into this
	# experiment's own build/$EXP_NAME/ -- target_boot_args()/run()'s
	# internal reboot loop read from here instead of $base directly, so a
	# later experiment's build (which mutates $base in place) can safely
	# run while this one is still booting/rebooting.
	mkdir -p "build/$EXP_NAME"
	cp $base/vmlinuz "build/$EXP_NAME/vmlinuz"
	cp $base/memcached-upcall-initrd.cpio.gz "build/$EXP_NAME/memcached-upcall-initrd.cpio.gz"
}

# driver_boot_args / target_boot_args
#
# Called by run-one.sh, after build() has finished, to get this experiment's
# boot() arguments for its generic replace-on-failure initial provisioning
# boot of every driver slot and the target. Set as globals (rather than
# echoed) since kargs contains spaces and would not survive a
# read/word-split round trip.
driver_boot_args() {
	DRIVER_BOOT_KERNEL=$(realpath $DRIVER_BUILD/driver-vmlinuz)
	DRIVER_BOOT_INITRD=$(realpath $DRIVER_BUILD/driver-initrd.cpio.gz)
	DRIVER_BOOT_LABEL="${EXP_NAME}-driver"
	DRIVER_BOOT_KARGS="$DRIVER_KARGS"
	DRIVER_BOOT_AFFINITY=""
	DRIVER_BOOT_MARKER="DRIVER READY"
}

target_boot_args() {
	local base=$1
	TARGET_BOOT_KERNEL="$(pwd)/build/$EXP_NAME/vmlinuz"
	TARGET_BOOT_INITRD="$(pwd)/build/$EXP_NAME/memcached-upcall-initrd.cpio.gz"
	TARGET_BOOT_LABEL="$EXP_NAME"
	TARGET_BOOT_KARGS="$TARGET_KARGS"
	TARGET_BOOT_AFFINITY="1"
	TARGET_BOOT_MARKER=""
}

# _pty_send console log cmd marker [timeout]
#
# Writes cmd to the PTY at console (appending a completion echo), then waits
# up to timeout seconds for "marker_0" to appear in log (exit code 0 means
# the remote command succeeded).  Returns non-zero on timeout or failure.
_pty_send() {
	local console=$1 log=$2 cmd=$3 marker=$4 timeout=${5:-120}
	printf '%s\necho %s_$?\n' "$cmd" "$marker" > "$console"
	# -f/--foreground: keeps the wrapped command in this script's process
	# group instead of timeout's default isolated one, so Ctrl-C at the
	# terminal actually reaches it instead of being silently swallowed.
	timeout -f "$timeout" bash -c "(tail -F --lines=0 '$log' &) | grep -q '${marker}_0'"
}

run() {
	local base=$1
	# Read from this experiment's own build/$EXP_NAME/ copy, not $base
	# directly -- $base may be concurrently mutated by a later
	# experiment's build while this run() is still rebooting.
	local kernel_build_dir
	kernel_build_dir=$(realpath "build/$EXP_NAME")
	local node_target=$2
	local tftp=$3
	local target_ip=$4
	local node_drivers=($5)
	local driver_ips=($6)
	local num_drivers=${#node_drivers[@]}

	# Query actual hardware properties of the target node.
	local node_json
	node_json=$(openstack --os-cloud esi baremetal node show "$node_target" -f json)
	local server_threads
	server_threads=$(echo "$node_json" | jq -r '.properties.cpus')
	server_threads=$(( server_threads / 2 ))
	local node_mem_mb
	node_mem_mb=$(echo "$node_json" | jq -r '.properties.memory_mb')
	local server_mem=$(( node_mem_mb * 80 / 100 ))

	echo "Target $node_target: ${server_threads} CPUs, ${node_mem_mb} MB RAM -> upcall memcached -m ${server_mem}"

	local target_ssh="sshpass -p root ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@${target_ip}"

	mkdir -p experiments/$EXP_NAME
	pushd experiments/$EXP_NAME

	local target_console="console-$node_target"
	local target_log="boot-$node_target.log"

	# Driver 0 is the mutilate master; every other driver is a persistent
	# agent, attached via -a. All drivers are already leased and booted by
	# run-one.sh before run() is called.
	local master_ip="${driver_ips[0]}"
	local ssh="sshpass -p root ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@${master_ip}"

	local agent_flags=""
	for ((i = 1; i < num_drivers; i++)); do
		sshpass -p root ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@${driver_ips[$i]} \
			"ulimit -n 65536; nohup mutilate -T $DRIVER_THREADS -c $DRIVER_CONNS -A < /dev/null > /tmp/mutilate-agent.log 2>&1 &"
		agent_flags+=" -a ${driver_ips[$i]}"
	done
	# --noload is required once agents are attached, else every agent
	# redundantly reloads the keyspace; harmless/omitted for a single driver.
	local bench_extra=""
	[ -n "$agent_flags" ] && bench_extra="$agent_flags --noload"

	# -Q reserves a slice of the master's own aggregate QPS share for its
	# sampling connections. With zero agents attached, the master carries
	# the entire target load itself -- an unconditional -Q would clamp its
	# own achieved rate down to just that reserved slice, since nothing
	# else is there to carry the rest. Only meaningful once other drivers
	# (agents) exist to carry the remainder.
	local measure_qps_flag=""
	[ -n "$agent_flags" ] && measure_qps_flag="-Q 1000"

	local mc_args="-u root -m ${server_mem}"

	# scp helper -- borrowed cache ref semantics don't apply here; just a
	# timeout-wrapped copy so a wedged transfer can't hang the run either.
	local scp_opts="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"

	# One fresh boot per QPS level. UPCALL_BATCH_STATS names a single output
	# file fixed at process start, so a level needs its own memcached process;
	# rebooting (rather than pkill+relaunch on a shared console) gives each
	# level a clean console/process/port/state -- reusing the harness's proven
	# boot() primitive -- and avoids the restart race that previously wedged
	# the sweep. Every remote step is timeout-wrapped so a dead/unreachable
	# target fails the attempt fast instead of blocking forever. The target's
	# /tmp is a ramdisk wiped on reboot, so each level's files are scp'd back
	# BEFORE the next level's boot. A level gets up to MAX_ATTEMPTS tries
	# (reboot + redo) before the whole experiment aborts.
	local MAX_ATTEMPTS=3
	local LOAD_TIMEOUT=180
	local BENCH_TIMEOUT=$((BENCH_TIME + 120))
	local SCP_TIMEOUT=120

	for qps in "${QPS_LEVELS[@]}"; do
		local batch_file="/tmp/batch-upcall-${qps}.csv"
		local ok=0 attempt=0

		while [ "$attempt" -lt "$MAX_ATTEMPTS" ]; do
			attempt=$((attempt + 1))
			echo ">>> qps=$qps attempt=$attempt/$MAX_ATTEMPTS"

			# Boot failure is treated as hardware regression -> fatal, since
			# every node was already provisioned once by run-one.sh.
			if ! boot "$node_target" "$tftp" "$kernel_build_dir/vmlinuz" \
				"$kernel_build_dir/memcached-upcall-initrd.cpio.gz" \
				"$EXP_NAME" "$target_ip" "$TARGET_KARGS" "1"; then
				echo "$(date -u +%FT%TZ) node=$node_target boot_log=boot-${node_target}.log" >> failed-nodes.log
				echo "FATAL: $node_target failed to boot for qps=$qps -- likely hardware failure, aborting." >&2
				cleanup "$node_target"
				for i in "${!node_drivers[@]}"; do cleanup "${node_drivers[$i]}"; done
				popd
				exit 1
			fi

			# Fresh memcached for this level with its own batch histogram file.
			if ! _pty_send "$target_console" "$target_log" \
				"UPCALL_BATCH_STATS=$batch_file UPCALL_BATCH_INTERVAL_MS=$BATCH_INTERVAL_MS memcached $mc_args &" \
				"MC_upcall_${qps}" 30; then
				echo "memcached did not come up for qps=$qps (attempt $attempt), retrying" >&2
				continue
			fi

			# Clear any straggler mutilate on the master from a prior timeout.
			timeout 20 $ssh "pkill -x mutilate" >/dev/null 2>&1 || true

			# Populate keyspace from the master only (SOL drops chars, hence ssh).
			# timeout: a memcached that failed to bind can't serve, so this would
			# otherwise block forever (the original overnight-hang bug).
			if ! timeout "$LOAD_TIMEOUT" $ssh "mutilate -s $target_ip -T 32 -c 1 -d 64 --keysize=$KEYSIZE --valuesize=$VALUESIZE -r $KEYSPACE --loadonly"; then
				echo "keyspace load failed/timed out for qps=$qps (attempt $attempt), retrying" >&2
				continue
			fi

			if ! timeout "$BENCH_TIMEOUT" $ssh "ulimit -n 65536; mutilate -s $target_ip -D 32 -d 8 -C $DRIVER_CONNS $bench_extra $measure_qps_flag -u $UPDATE_FRAC -i exponential:2 --keysize=$KEYSIZE --valuesize=$VALUESIZE -r $KEYSPACE --time=$BENCH_TIME -q $qps --save=/tmp/mutilate-upcall-${qps}.stats > /tmp/mutilate-upcall-${qps}.out 2>&1"; then
				echo "benchmark failed/timed out for qps=$qps (attempt $attempt), retrying" >&2
				continue
			fi

			# Stop memcached: the batch monitor thread dies with it, having
			# fflush()ed every interval, so batch_file is complete on disk.
			timeout 20 $target_ssh "pkill -x memcached" >/dev/null 2>&1 || true
			sleep 2

			# Collect this level NOW, before the next level's reboot wipes the
			# target ramdisk. Batch file is on the target; mutilate out/stats
			# are on the master driver.
			if timeout "$SCP_TIMEOUT" sshpass -p root scp $scp_opts \
					"root@${target_ip}:$batch_file" "batch-upcall-${qps}.csv" \
			   && timeout "$SCP_TIMEOUT" sshpass -p root scp $scp_opts \
					"root@${master_ip}:/tmp/mutilate-upcall-${qps}.out" "mutilate-upcall-${qps}.out" \
			   && timeout "$SCP_TIMEOUT" sshpass -p root scp $scp_opts \
					"root@${master_ip}:/tmp/mutilate-upcall-${qps}.stats" "mutilate-upcall-${qps}.stats"; then
				ok=1
				break
			fi
			echo "result collection failed for qps=$qps (attempt $attempt), retrying" >&2
		done

		if [ "$ok" != "1" ]; then
			echo "FATAL: qps=$qps did not succeed after $MAX_ATTEMPTS attempts, aborting." >&2
			cleanup "$node_target"
			for i in "${!node_drivers[@]}"; do cleanup "${node_drivers[$i]}"; done
			popd
			exit 1
		fi
	done

	cleanup "$node_target"
	for i in "${!node_drivers[@]}"; do
		cleanup "${node_drivers[$i]}"
	done
	popd
}

plot() {
	local script
	script=$(realpath exp-runners/$EXP_NAME/plot.py)

	pushd experiments/$EXP_NAME
	python3 "${script}"
	popd
}

$(return >/dev/null 2>&1)

if [ "$?" -ne "0" ]; then
	build $1
	run $1 $2 $3 $4 $5 $6
	plot
fi
