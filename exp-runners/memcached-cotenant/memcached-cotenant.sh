#!/bin/bash

EXP_NAME="memcached-cotenant"

# Demonstrates the upcall mechanism's scaling story: two memcached instances
# co-resident on one target, compared across 3 non-upcall CPU-allocation
# baselines and the upcall build (which needs no manual CPU config at all).
#
#   baseline-static  - taskset, half the physical cores pinned to each instance
#   baseline-shared  - no config, both instances see every core, CFS decides
#   baseline-cgroup  - unpinned, but each instance capped via cgroup v2
#                      cpu.max to half the machine's aggregate CPU-time budget
#   upcall           - no CPU config at all; the mechanism's own job
#
# The first three all boot the same baseline image; only "upcall" boots the
# upcall image, so the image dimension (baseline/upcall) and the CPU-mode
# dimension (static/shared/cgroup/none) are independent.
SYSTEMS=("baseline-static" "baseline-shared" "baseline-cgroup" "upcall")
declare -A SYSTEM_IMAGE=(
	["baseline-static"]="baseline"
	["baseline-shared"]="baseline"
	["baseline-cgroup"]="baseline"
	["upcall"]="upcall"
)
declare -A SYSTEM_CPU_MODE=(
	["baseline-static"]="static"
	["baseline-shared"]="shared"
	["baseline-cgroup"]="cgroup"
	["upcall"]="none"
)

KEYSPACE=500000
UPDATE_FRAC=0.2
# fb_key/fb_value/fb_ia are mutilate's built-in Facebook ETC trace
# distributions (Atikoglu et al., SIGMETRICS 2012) -- a real, citable trace
# rather than ad-hoc sizes, and specifically required for the load-varying
# mechanism below (it manipulates the interarrival generator as a GPareto,
# which fb_ia is and exponential is not).
KEYSIZE="fb_key"
VALUESIZE="fb_value"
IADIST="fb_ia"

# The load-varying mutilate build (cherry-picked from
# https://github.com/awadyn/mutilate, see memory for which commits) steps
# each connection's target QPS up/down every OSC_STEP_SECONDS, flipping
# direction every OSC_HALF_PERIOD seconds -- a bounded triangle-wave
# oscillation, not the unbounded doubling at that fork's current tip. These
# two values MUST match whatever is actually hardcoded in the mutilate
# build in use (there's no CLI flag for it) -- update both together.
OSC_HALF_PERIOD=60
OSC_FULL_PERIOD=$((OSC_HALF_PERIOD * 2))

# Long enough to show several full oscillation cycles, not just one ramp.
BENCH_TIME=$((OSC_FULL_PERIOD * 4))

ITERS="1 2 3"

# Ports the two co-resident memcached instances listen on.
MC_PORT_A=11211
MC_PORT_B=11212

# Mutilate cluster, split into two independent sub-clusters (one per
# instance) so each gets its own master + agents: node-drivers/driver-ips
# passed in from run-one.sh (num-drivers, default 4) are halved, giving each
# instance a 2-node cluster by default. Bump run-one.sh's num-drivers (and
# the halving below still applies) if two nodes per instance isn't enough
# load once this is running for real.
# Driver machines are Dell FC430s (20 cores) -- matches memcached.sh/
# memcached-perf.sh's sizing, oversubscribing threads past the core count
# doesn't help.
DRIVER_THREADS=20
DRIVER_CONNS=8

# Where common/driver/build.sh places its output (relative to repo root).
DRIVER_BUILD="build/driver"

TARGET_KARGS="bnx2x.num_queues=20 sfc.rss_cpus=20 intel_idle.max_cstate=0 processor.max_cstate=0 file-max=16384"
DRIVER_KARGS="bnx2x.num_queues=20 sfc.rss_cpus=20 file-max=16384"

build() {
	local base=$1

	rm -Rf $DRIVER_BUILD

	# Build images
	pushd $base
	rm -f vmlinuz upcall-initrd.cpio.gz memcached-baseline-initrd.cpio.gz memcached-upcall-initrd.cpio.gz
	autoreconf -i
	./configure \
		--with-program=memcached
	pushd memcached
	make stamp-memcached-dir
	pushd memcached
	git checkout vanilla
	autoreconf -i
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
	pushd memcached
	rm stamp-initrd data.tar.gz
	pushd memcached
	git checkout upcalls
	autoreconf -i
	rm -f memcached *.o
	popd
	popd
	make init-clean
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

	if [ ! -f $base/vmlinuz ] || [ ! -f $base/memcached-baseline-initrd.cpio.gz ] || [ ! -f $base/memcached-upcall-initrd.cpio.gz ]; then
		echo "Upcall kernel build failed: missing output files" >&2
		exit 1
	fi
}

# driver_boot_args / target_boot_args
#
# Called by run-one.sh, after build() has finished, to get this experiment's
# boot() arguments for its generic replace-on-failure initial provisioning
# boot of every driver slot and the (single, shared) target. Set as globals
# (rather than echoed) since kargs contains spaces and would not survive a
# read/word-split round trip. Both sub-clusters share the same driver image.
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
	TARGET_BOOT_KERNEL="$base/vmlinuz"
	TARGET_BOOT_INITRD="$base/memcached-${SYSTEM_IMAGE[${SYSTEMS[0]}]}-initrd.cpio.gz"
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
	timeout "$timeout" bash -c "(tail -F --lines=0 '$log' &) | grep -q '${marker}_0'"
}

# _core_groups target_ssh half_physical -> sets COREGROUP_A / COREGROUP_B
#
# Reads the target's CPU topology and splits *whole physical cores* (not a
# naive logical-CPU range) into two disjoint, sibling-aware groups, so
# hyperthread siblings of the same core never end up on opposite instances
# under the static-partitioning baseline.
_core_groups() {
	local target_ssh=$1 half_physical=$2
	local topo
	topo=$($target_ssh "for c in /sys/devices/system/cpu/cpu[0-9]*; do echo \"\$(basename \$c | sed 's/cpu//') \$(cat \$c/topology/core_id)\"; done")

	COREGROUP_A=$(echo "$topo" | awk -v half="$half_physical" '
		{ core=$2; cpu=$1
		  if (!(core in seen)) { order[n++]=core; seen[core]=1 }
		  group[core]=(core in group ? group[core] "," : "") cpu }
		END { for (i=0;i<half;i++) printf "%s%s", (i?",":""), group[order[i]] }')
	COREGROUP_B=$(echo "$topo" | awk -v half="$half_physical" '
		{ core=$2; cpu=$1
		  if (!(core in seen)) { order[n++]=core; seen[core]=1 }
		  group[core]=(core in group ? group[core] "," : "") cpu }
		END { for (i=half;i<n;i++) printf "%s%s", (i>half?",":""), group[order[i]] }')
}

run() {
	local base=$1
	local node_target=$2
	local tftp=$3
	local target_ip=$4
	local node_drivers=($5)
	local driver_ips=($6)
	local num_drivers=${#node_drivers[@]}
	local half_drivers=$((num_drivers / 2))

	# Split the already-leased-and-booted drivers into two independent
	# sub-clusters, one per memcached instance. Node 0 of each half is that
	# instance's mutilate master; the rest are its agents.
	local drivers_a=("${node_drivers[@]:0:half_drivers}")
	local ips_a=("${driver_ips[@]:0:half_drivers}")
	local drivers_b=("${node_drivers[@]:half_drivers}")
	local ips_b=("${driver_ips[@]:half_drivers}")

	# Query actual hardware properties of the target node.
	local node_json
	node_json=$(openstack --os-cloud esi baremetal node show "$node_target" -f json)
	local total_logical_cpus
	total_logical_cpus=$(echo "$node_json" | jq -r '.properties.cpus')
	local server_threads=$(( total_logical_cpus / 2 ))
	local half_physical=$(( server_threads / 2 ))
	local node_mem_mb
	node_mem_mb=$(echo "$node_json" | jq -r '.properties.memory_mb')
	local server_mem=$(( node_mem_mb * 80 / 100 ))
	local instance_mem=$(( server_mem / 2 ))
	local cgroup_quota_us=$(( (total_logical_cpus / 2) * 100000 ))

	echo "Target $node_target: ${total_logical_cpus} logical CPUs (${server_threads} physical), ${node_mem_mb} MB RAM"

	local target_ssh="sshpass -p root ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@${target_ip}"

	mkdir -p experiments/$EXP_NAME
	pushd experiments/$EXP_NAME

	if [ "${#drivers_a[@]}" -eq 0 ] || [ "${#drivers_b[@]}" -eq 0 ]; then
		echo "FATAL: one of the two sub-clusters has no drivers, cannot run both instances" >&2
		popd
		return 1
	fi

	local master_ip_a="${ips_a[0]}"
	local master_ip_b="${ips_b[0]}"

	# Start a persistent agent on every non-master driver in both
	# sub-clusters. All drivers are already leased and booted by run-one.sh
	# before run() is called.
	local agent_flags_a="" agent_flags_b=""
	for ((i = 1; i < ${#drivers_a[@]}; i++)); do
		sshpass -p root ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@${ips_a[$i]} \
			"ulimit -n 65536; nohup mutilate -T $DRIVER_THREADS -A < /dev/null > /tmp/mutilate-agent.log 2>&1 &"
		agent_flags_a+=" -a ${ips_a[$i]}"
	done
	for ((i = 1; i < ${#drivers_b[@]}; i++)); do
		sshpass -p root ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@${ips_b[$i]} \
			"ulimit -n 65536; nohup mutilate -T $DRIVER_THREADS -A < /dev/null > /tmp/mutilate-agent.log 2>&1 &"
		agent_flags_b+=" -a ${ips_b[$i]}"
	done

	local ssh_a="sshpass -p root ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@${master_ip_a}"
	local ssh_b="sshpass -p root ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@${master_ip_b}"

	for system in "${SYSTEMS[@]}"; do
		local image="${SYSTEM_IMAGE[$system]}"
		local cpu_mode="${SYSTEM_CPU_MODE[$system]}"
		local initrd="$base/memcached-${image}-initrd.cpio.gz"

		local mc_threads=$server_threads
		[ "$cpu_mode" == "static" ] || [ "$cpu_mode" == "cgroup" ] && mc_threads=$half_physical

		local mc_args_a="-u root -t ${mc_threads} -m ${instance_mem} -p ${MC_PORT_A}"
		local mc_args_b="-u root -t ${mc_threads} -m ${instance_mem} -p ${MC_PORT_B}"

		for iter in $ITERS; do
			local fin=1
			while [ "$fin" != "0" ]; do
				# The target already booted successfully once (run-one.sh's
				# initial provisioning boot); a reboot failing here means the
				# hardware regressed mid-experiment, not a bad initial lease
				# -- so this is fatal, not something to retry or replace.
				if ! boot "$node_target" "$tftp" "$base/vmlinuz" "$initrd" \
					"$EXP_NAME" "$target_ip" "$TARGET_KARGS" "1"; then
					echo "$(date -u +%FT%TZ) node=$node_target boot_log=boot-${node_target}.log" >> failed-nodes.log
					echo "FATAL: $node_target failed to reboot for system=$system iter=$iter after booting successfully before -- likely hardware failure, aborting." >&2
					for d in "${drivers_a[@]}" "${drivers_b[@]}"; do cleanup "$d"; done
					popd
					exit 1
				fi

				local target_console="console-$node_target"
				local target_log="boot-$node_target.log"

				local launch_a="memcached $mc_args_a &"
				local launch_b="memcached $mc_args_b &"
				if [ "$cpu_mode" == "static" ]; then
					_core_groups "$target_ssh" "$half_physical"
					launch_a="taskset -c $COREGROUP_A memcached $mc_args_a &"
					launch_b="taskset -c $COREGROUP_B memcached $mc_args_b &"
				fi

				_pty_send "$target_console" "$target_log" "$launch_a" "MC_A_${system}_${iter}" 30
				local mc_ret=$?
				if [ "$mc_ret" -eq "0" ]; then
					_pty_send "$target_console" "$target_log" "$launch_b" "MC_B_${system}_${iter}" 30
					mc_ret=$?
				fi

				if [ "$mc_ret" -ne "0" ]; then
					fin=$mc_ret
				else
					if [ "$cpu_mode" == "cgroup" ]; then
						local pid_a pid_b
						pid_a=$($target_ssh "pgrep -f 'memcached.*-p ${MC_PORT_A}'")
						pid_b=$($target_ssh "pgrep -f 'memcached.*-p ${MC_PORT_B}'")
						$target_ssh "mount -t cgroup2 none /sys/fs/cgroup 2>/dev/null; \
							echo +cpu > /sys/fs/cgroup/cgroup.subtree_control 2>/dev/null; \
							mkdir -p /sys/fs/cgroup/mc0 /sys/fs/cgroup/mc1; \
							echo '$cgroup_quota_us 100000' > /sys/fs/cgroup/mc0/cpu.max; \
							echo '$cgroup_quota_us 100000' > /sys/fs/cgroup/mc1/cpu.max; \
							echo $pid_a > /sys/fs/cgroup/mc0/cgroup.procs; \
							echo $pid_b > /sys/fs/cgroup/mc1/cgroup.procs"
					fi

					# Populate each instance's keyspace from its own master
					# only (no agents attached, so it isn't redundantly
					# reloaded on every agent).
					$ssh_a "mutilate -s ${target_ip}:${MC_PORT_A} -T 32 -c 1 -d 64 --keysize=$KEYSIZE --valuesize=$VALUESIZE -r $KEYSPACE --loadonly"
					local load_ret_a=$?
					$ssh_b "mutilate -s ${target_ip}:${MC_PORT_B} -T 32 -c 1 -d 64 --keysize=$KEYSIZE --valuesize=$VALUESIZE -r $KEYSPACE --loadonly"
					local load_ret_b=$?

					if [ "$load_ret_a" -eq "0" ] && [ "$load_ret_b" -eq "0" ]; then
						# Two independent, concurrent mutilate runs — one per
						# instance/port — so each reports its own throughput
						# and latency. A single mutilate run spanning both
						# servers would aggregate stats and hide whether one
						# instance's load is affecting the other, which is
						# the whole point of this experiment.
						# Instance B's oscillation starts OSC_HALF_PERIOD seconds
						# after A's, putting the two sub-clusters in anti-phase
						# (A ramping up while B ramps down, and vice versa) --
						# see OSC_HALF_PERIOD's definition for why this alone
						# is enough without any new mutilate flag.
						$ssh_b "sleep $OSC_HALF_PERIOD; ulimit -n 65536; mutilate -s ${target_ip}:${MC_PORT_B} -D 4 -C $DRIVER_CONNS $agent_flags_b -u $UPDATE_FRAC -i $IADIST --keysize=$KEYSIZE --valuesize=$VALUESIZE -r $KEYSPACE --time=$BENCH_TIME -Q 1000 --noload --save=/tmp/mutilate-${system}-${iter}-b.stats > /tmp/mutilate-${system}-${iter}-b.out 2>&1" &
						local bench_b_pid=$!

						$ssh_a "ulimit -n 65536; mutilate -s ${target_ip}:${MC_PORT_A} -D 4 -C $DRIVER_CONNS $agent_flags_a -u $UPDATE_FRAC -i $IADIST --keysize=$KEYSIZE --valuesize=$VALUESIZE -r $KEYSPACE --time=$BENCH_TIME -Q 1000 --noload --save=/tmp/mutilate-${system}-${iter}-a.stats > /tmp/mutilate-${system}-${iter}-a.out 2>&1"
						local fin_a=$?

						wait $bench_b_pid
						local fin_b=$?

						fin=$fin_a
						[ "$fin" -eq "0" ] && fin=$fin_b
					else
						fin=1
					fi
				fi

				if [ "$fin" -eq "0" ]; then
					for suffix in "a.stats" "a.out"; do
						sshpass -p root scp \
							-o StrictHostKeyChecking=no \
							-o UserKnownHostsFile=/dev/null \
							"root@${master_ip_a}:/tmp/mutilate-${system}-${iter}-${suffix}" \
							"mutilate-${system}-${iter}-${suffix}"
						fin=$?
						[ "$fin" -ne "0" ] && break
					done
				fi
				if [ "$fin" -eq "0" ]; then
					for suffix in "b.stats" "b.out"; do
						sshpass -p root scp \
							-o StrictHostKeyChecking=no \
							-o UserKnownHostsFile=/dev/null \
							"root@${master_ip_b}:/tmp/mutilate-${system}-${iter}-${suffix}" \
							"mutilate-${system}-${iter}-${suffix}"
						fin=$?
						[ "$fin" -ne "0" ] && break
					done
				fi

				sleep 5
				cleanup "$node_target"
			done
		done
	done

	for d in "${drivers_a[@]}" "${drivers_b[@]}"; do
		cleanup "$d"
	done
	cleanup "$node_target"
	popd
}

plot() {
	script=$(realpath exp-runners/$EXP_NAME/plot.py)
	pushd experiments/$EXP_NAME
	python3 ${script}
	popd
}

$(return >/dev/null 2>&1)

if [ "$?" -ne "0" ]; then
	build $1
	run $1 $2 $3 $4 $5 $6
	plot
fi
