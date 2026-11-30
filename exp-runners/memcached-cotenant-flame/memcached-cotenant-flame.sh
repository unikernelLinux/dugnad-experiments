#!/bin/bash

EXP_NAME="memcached-cotenant-flame"

# Per-instance flamegraph analog of memcached-flame, for the two-co-resident-
# instance cotenant scenario: two memcached instances share one target,
# compared baseline vs upcall, at a steady, symmetric max-demand load (no
# oscillation -- see memcached-cotenant.sh for the time-varying-load
# version). "Saturated" here means both instances driven at a fixed high
# target QPS throughout, not a live-adjusted shape.
#
# "baseline" here means memcached-cotenant.sh's baseline-cgroup mode --
# unpinned, but each instance capped via cgroup v2 cpu.max to half the
# machine's aggregate CPU-time budget -- the best-performing of that
# script's three non-upcall CPU-allocation baselines (static/shared/
# cgroup), per the user, 2026-09-01. An unpartitioned "shared" baseline
# (both instances given every core, no cgroup, just left to fight over
# CPU time via CFS) isn't a real comparison against upcall's actual job
# (redistributing CPU between the two instances) -- it has no
# partitioning to redistribute away from.
SYSTEMS=("baseline" "upcall")

KEYSPACE=500000
UPDATE_FRAC=0.2
# fb_key/fb_value/fb_ia are mutilate's built-in Facebook ETC trace
# distributions (Atikoglu et al., SIGMETRICS 2012) -- matches
# memcached-cotenant.sh's workload shape even though the live shape-
# adjustment mechanism that originally required fb_ia isn't used here.
KEYSIZE="fb_key"
VALUESIZE="fb_value"
IADIST="fb_ia"

# Per-instance target QPS (-q) -- both instances target this simultaneously
# and steadily (no oscillation here, unlike memcached-cotenant.sh), so the
# combined total is just 2*TARGET_QPS at all times. Set to 600K so that
# total lands at 1.2M, matching memcached-cotenant.sh's own TARGET_QPS
# derivation: the memcached (single-app) experiment put this fleet's
# (fc430) latency-spike/saturation point at ~1.1-1.2M QPS, and the cotenant
# experiments' total demand shouldn't exceed what a single instance alone
# already struggles with, 2026-10-01.
TARGET_QPS=600000

# Fixed benchmark duration -- no oscillation cycle to size this around, so
# a plain literal matching the single-app precedent (memcached-flame.sh).
BENCH_TIME=180

# Ports the two co-resident memcached instances listen on.
MC_PORT_A=11211
MC_PORT_B=11212

# Mutilate cluster, split into two independent sub-clusters (one per
# instance) so each gets its own master + agents: node-drivers/driver-ips
# passed in from run-one.sh (num-drivers, default 4) are balanced by
# thread count into the two pools (see balance_threads() below).
#
# TOTAL_AGENT_THREADS is sized to the QPS EACH instance actually needs
# (TARGET_QPS=600K per pool), not to the recruited hardware's raw core
# count: each agent thread opens DRIVER_CONNS connections, and at ~9470
# qps/closed-loop-connection (measured on this hardware, see
# memcached.sh), the theoretical minimum is (600K/9470/8) ~= 8 threads;
# 10 gives a round number with ~25% headroom. Split evenly across
# however many agents are actually in each pool via even_split()
# (common/inventory.sh) -- using each node's full driver_threads()
# instead massively over-provisions connections on an FC830 (176 threads
# from a single agent alone).
TOTAL_AGENT_THREADS=20
DRIVER_CONNS=4

# Where common/driver/build.sh places its output (relative to repo root).
DRIVER_BUILD="build/$EXP_NAME/driver"

# numa_balancing=disable: automatic NUMA balancing's periodic per-thread
# page-protection scan + TLB shootdown (task_numa_work) causes a lock/IPI
# pileup under a many-threaded server (memcached, 20+ threads) taking a very
# high packet rate -- confirmed via soft-lockup traces on memcached-cotenant,
# a sibling experiment sharing this same target config, 2026-08-28. Not an
# upcall issue -- none of the stuck CPUs were executing upcall code.
TARGET_KARGS="bnx2x.num_queues=20 sfc.rss_cpus=20 intel_idle.max_cstate=0 processor.max_cstate=0 file-max=16384 numa_balancing=disable"
DRIVER_KARGS="bnx2x.num_queues=20 sfc.rss_cpus=20 file-max=16384"

build() {
	local base=$1
	local exp_root
	exp_root=$(pwd)

	rm -Rf $DRIVER_BUILD

	# Build images. Cache keys cover everything that actually determines
	# each output (see common/buildcache.sh): linux/ is a plain nested
	# clone, gitignored by $base's own .gitignore, so it needs its own
	# repo_state_hash rather than relying on $base's diff/status to see
	# into it.
	pushd $base
	local vanilla_sha upcalls_sha kernel_key baseline_key upcall_key
	vanilla_sha=$(git -C memcached/memcached rev-parse vanilla)
	upcalls_sha=$(git -C memcached/memcached rev-parse upcalls)
	kernel_key=$(cache_key "$(repo_state_hash .)" "$(repo_state_hash linux)")
	baseline_key=$(cache_key "$kernel_key" "$vanilla_sha" baseline)
	upcall_key=$(cache_key "$kernel_key" "$upcalls_sha" upcall)

	mkdir -p "$exp_root/build/$EXP_NAME/symfs-baseline/usr/bin" \
		"$exp_root/build/$EXP_NAME/symfs-upcall/usr/bin"

	if cache_get "$kernel_key" vmlinuz && cache_get "$baseline_key" memcached-baseline-initrd.cpio.gz \
		&& cache_get "${kernel_key}-vmlinux" linux/vmlinux \
		&& cache_get "${baseline_key}-symfs" "$exp_root/build/$EXP_NAME/symfs-baseline/usr/bin/memcached"; then
		echo "build cache hit: kernel + baseline initrd + vmlinux + symfs"
	else
		rm -f vmlinuz upcall-initrd.cpio.gz memcached-baseline-initrd.cpio.gz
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
		cp initrd/app/memcached "$exp_root/build/$EXP_NAME/symfs-baseline/usr/bin/memcached"
		cache_put "$kernel_key" vmlinuz
		cache_put "$baseline_key" memcached-baseline-initrd.cpio.gz
		cache_put "${kernel_key}-vmlinux" linux/vmlinux
		cache_put "${baseline_key}-symfs" "$exp_root/build/$EXP_NAME/symfs-baseline/usr/bin/memcached"
	fi

	if cache_get "$upcall_key" memcached-upcall-initrd.cpio.gz \
		&& cache_get "${upcall_key}-symfs" "$exp_root/build/$EXP_NAME/symfs-upcall/usr/bin/memcached"; then
		echo "build cache hit: upcall initrd + symfs"
	else
		rm -f memcached-upcall-initrd.cpio.gz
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
		cp initrd/app/memcached "$exp_root/build/$EXP_NAME/symfs-upcall/usr/bin/memcached"
		cache_put "$upcall_key" memcached-upcall-initrd.cpio.gz
		cache_put "${upcall_key}-symfs" "$exp_root/build/$EXP_NAME/symfs-upcall/usr/bin/memcached"
	fi
	popd

	# Build mutilate — the binary is picked up by the driver initramfs build below.
	pushd exp-runners/$EXP_NAME
	if [ ! -d mutilate ]; then
		git clone https://github.com/unikernelLinux/mutilate.git
	fi
	pushd mutilate
	# Pull every time, not just on first clone -- an existing checkout was
	# silently going stale (e.g. missing a zeromq fix pushed upstream).
	# mutilate_key's repo_state_hash includes any local uncommitted diff,
	# so this experiment's own locally-patched clone gets its own cache
	# entry instead of colliding with the other experiments' unpatched
	# ones.
	git pull
	local mutilate_key
	mutilate_key=$(cache_key "$(repo_state_hash .)")
	if cache_get "$mutilate_key" mutilate; then
		echo "build cache hit: mutilate"
	else
		scons -c
		scons
		cache_put "$mutilate_key" mutilate
	fi
	popd
	popd

	# Stage client binaries for the driver initramfs, then build it.
	# common/driver/build.sh builds its own kernel from the same
	# $base/linux + $base/savedconfig as the target kernel above (same
	# inputs -- kernel_key applies here too) plus packages the mutilate
	# binary into an initramfs; cached wholesale as a black box, keyed on
	# everything that determines its two output files.
	mkdir -p $DRIVER_BUILD/app
	cp exp-runners/$EXP_NAME/mutilate/mutilate $DRIVER_BUILD/app/
	local driver_recipe_hash driver_key
	driver_recipe_hash=$(sha256sum common/driver/build.sh common/driver/init common/driver/buildinitrd.sh | sha256sum | cut -d' ' -f1)
	driver_key=$(cache_key "$kernel_key" "$mutilate_key" "$driver_recipe_hash")
	if cache_get "${driver_key}-vmlinuz" "$DRIVER_BUILD/driver-vmlinuz" && cache_get "${driver_key}-initrd" "$DRIVER_BUILD/driver-initrd.cpio.gz"; then
		echo "build cache hit: driver kernel + initrd"
	else
		common/driver/build.sh $DRIVER_BUILD
		[ -f "$DRIVER_BUILD/driver-vmlinuz" ] && cache_put "${driver_key}-vmlinuz" "$DRIVER_BUILD/driver-vmlinuz"
		[ -f "$DRIVER_BUILD/driver-initrd.cpio.gz" ] && cache_put "${driver_key}-initrd" "$DRIVER_BUILD/driver-initrd.cpio.gz"
	fi

	if [ ! -f $DRIVER_BUILD/driver-vmlinuz ] || [ ! -f $DRIVER_BUILD/driver-initrd.cpio.gz ]; then
		echo "Driver build failed: missing output files" >&2
		exit 1
	fi

	if [ ! -f $base/vmlinuz ] || [ ! -f $base/memcached-baseline-initrd.cpio.gz ] || [ ! -f $base/memcached-upcall-initrd.cpio.gz ]; then
		echo "Upcall kernel build failed: missing output files" >&2
		exit 1
	fi

	# Copy the kernel/initrds out of the shared $base tree into this
	# experiment's own build/$EXP_NAME/ -- target_boot_args()/run()'s
	# internal reboot loop read from here instead of $base directly, so a
	# later experiment's build (which mutates $base in place) can safely
	# run while this one is still booting/rebooting.
	cp $base/vmlinuz build/$EXP_NAME/vmlinuz
	cp $base/memcached-baseline-initrd.cpio.gz build/$EXP_NAME/memcached-baseline-initrd.cpio.gz
	cp $base/memcached-upcall-initrd.cpio.gz build/$EXP_NAME/memcached-upcall-initrd.cpio.gz

	# Stash the vmlinux so plot() can resolve kernel symbols when running perf script.
	cp $base/linux/vmlinux build/$EXP_NAME/vmlinux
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
	TARGET_BOOT_KERNEL="$(pwd)/build/$EXP_NAME/vmlinuz"
	TARGET_BOOT_INITRD="$(pwd)/build/$EXP_NAME/memcached-${SYSTEMS[0]}-initrd.cpio.gz"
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

	# Split the already-leased-and-booted drivers into two independent
	# sub-clusters, one per memcached instance, balanced by total thread
	# count (not node count -- the driver pool is a heterogeneous mix of
	# FC430/FC830 core counts, so a plain half/half count split can give
	# one pool far more aggregate capacity than the other). Group 0 of
	# each is that instance's mutilate master; the rest are its agents.
	local balance
	balance=$(balance_threads "${node_drivers[@]}")
	local drivers_a=($(sed -n '1p' <<< "$balance"))
	local drivers_b=($(sed -n '2p' <<< "$balance"))
	local ips_a=() ips_b=() node
	for node in "${drivers_a[@]}"; do ips_a+=("$(node_field "$node" ip_address)"); done
	for node in "${drivers_b[@]}"; do ips_b+=("$(node_field "$node" ip_address)"); done

	# Each pool's own agents' -T, split evenly out of TOTAL_AGENT_THREADS
	# (see above) rather than each node's own driver_threads() hardware
	# count. One entry per agent (excludes each pool's own master).
	local agent_thread_shares_a=() agent_thread_shares_b=()
	[ "${#drivers_a[@]}" -gt 1 ] && agent_thread_shares_a=($(even_split "$TOTAL_AGENT_THREADS" $((${#drivers_a[@]} - 1))))
	[ "${#drivers_b[@]}" -gt 1 ] && agent_thread_shares_b=($(even_split "$TOTAL_AGENT_THREADS" $((${#drivers_b[@]} - 1))))

	# Query hardware properties of the target node from nodes.csv.
	local total_logical_cpus
	total_logical_cpus=$(node_field "$node_target" cpus)
	local server_threads
	server_threads=$(server_threads "$node_target")
	local half_physical=$(( server_threads / 2 ))
	local node_mem_mb
	node_mem_mb=$(node_field "$node_target" memory_mb)
	local server_mem=$(( node_mem_mb * 80 / 100 ))
	local instance_mem=$(( server_mem / 2 ))
	# cpu.max quota is in units of logical-CPU-microseconds per 100000us
	# period -- half the machine's aggregate logical-CPU budget, matching
	# memcached-cotenant.sh's baseline-cgroup mode.
	local cgroup_quota_us=$(( (total_logical_cpus / 2) * 100000 ))
	# cpu.max.burst: lets a cgroup bank its own previously-unused quota and
	# spend it later to briefly exceed cpu.max -- not idle-core borrowing,
	# cpu.max is still a hard ceiling otherwise. Matches memcached-
	# cotenant.sh; starting value, unmeasured.
	local cgroup_burst_us=100000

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
	local ssh_a="sshpass -p root ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@${master_ip_a}"
	local ssh_b="sshpass -p root ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@${master_ip_b}"

	# No live shape adjustment at steady max load -- agents just start once,
	# the plain way memcached.sh/memcached-flame.sh do (unlike
	# memcached-cotenant.sh's persistent-FIFO agent-control channel, which
	# only exists to support live "add" commands). No --binary here either:
	# agents never read their own command-line binary flag when serving a
	# benchmark round -- prep_agent() broadcasts a fresh options_t
	# (including .binary) from the MASTER on every single mutilate
	# invocation below, so these same persistent agents correctly follow
	# whichever protocol each round's master invocation uses.
	local agent_flags_a="" agent_flags_b=""
	for ((i = 1; i < ${#drivers_a[@]}; i++)); do
		sshpass -p root ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@${ips_a[$i]} \
			"ulimit -n 65536; nohup mutilate -T ${agent_thread_shares_a[$((i - 1))]} -c $DRIVER_CONNS -A < /dev/null > /tmp/mutilate-agent.log 2>&1 &"
		agent_flags_a+=" -a ${ips_a[$i]}"
	done
	for ((i = 1; i < ${#drivers_b[@]}; i++)); do
		sshpass -p root ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@${ips_b[$i]} \
			"ulimit -n 65536; nohup mutilate -T ${agent_thread_shares_b[$((i - 1))]} -c $DRIVER_CONNS -A < /dev/null > /tmp/mutilate-agent.log 2>&1 &"
		agent_flags_b+=" -a ${ips_b[$i]}"
	done

	# See memcached-flame.sh -- unconditionally reserving the master's
	# measurement slice with -Q clamps its own achieved rate when no agents
	# are attached to carry the rest of the target load.
	local measure_qps_flag_a="" measure_qps_flag_b=""
	[ -n "$agent_flags_a" ] && measure_qps_flag_a="-Q 1000"
	[ -n "$agent_flags_b" ] && measure_qps_flag_b="-Q 1000"

	for system in "${SYSTEMS[@]}"; do
		local initrd="$kernel_build_dir/memcached-${system}-initrd.cpio.gz"
		# baseline runs at half_physical threads (matching
		# memcached-cotenant.sh's baseline-cgroup mode, which pairs a
		# reduced worker-thread count with the cgroup quota below); upcall
		# needs no CPU config at all, so it keeps the full thread count.
		local mc_threads=$server_threads
		[ "$system" == "baseline" ] && mc_threads=$half_physical

		# Each pool's own memcached instance -c must cover only that pool's
		# own master -C override plus TOTAL_AGENT_THREADS*DRIVER_CONNS,
		# plus a buffer of 3*mc_threads for memcached's own per-thread fd
		# usage -- pool A's mutilate cluster never talks to pool B's
		# instance -- then *2: memcached sets its OWN process open-files
		# rlimit to exactly -c (confirmed via /proc/<pid>/limits) and
		# separately zeroes its listen backlog forever
		# (do_accept_new_conns(false) -> listen(fd,0), never re-enabled
		# under sustained load) the moment accept() hits EMFILE -- so -c
		# needs real headroom beyond the raw count, not just enough to
		# cover it exactly. 2x was sufficient empirically (2026-10-15);
		# drain-looping accept() to EAGAIN (already fixed in vanilla
		# memcached.c) alone did not fix this, since EMFILE is a
		# different error entirely.
		local mc_conns_a=$(( (DRIVER_CONNS + TOTAL_AGENT_THREADS * DRIVER_CONNS + 3 * mc_threads) * 2 ))
		local mc_conns_b=$(( (DRIVER_CONNS + TOTAL_AGENT_THREADS * DRIVER_CONNS + 3 * mc_threads) * 2 ))

		# -b sized to each pool's own mc_conns -- memcached's listen()
		# backlog has to absorb that pool's whole mutilate cluster opening
		# connections at once when a round starts; confirmed via
		# /proc/net/netstat's ListenOverflows/ListenDrops on the target
		# that the default backlog (1024) was overflowing. somaxconn_min
		# (below) is the single shared net.core.somaxconn value both
		# instances need, raised to cover whichever pool's backlog is larger.
		local mc_args_a="-u root -t ${mc_threads} -m ${instance_mem} -p ${MC_PORT_A} -c ${mc_conns_a} -b ${mc_conns_a} -o no_maxconns_fast"
		local mc_args_b="-u root -t ${mc_threads} -m ${instance_mem} -p ${MC_PORT_B} -c ${mc_conns_b} -b ${mc_conns_b} -o no_maxconns_fast"
		local somaxconn_min=$(( mc_conns_a > mc_conns_b ? mc_conns_a : mc_conns_b ))

		local fin=1
		while [ "$fin" != "0" ]; do
			# The target already booted successfully once (run-one.sh's
			# initial provisioning boot); a reboot failing here means the
			# hardware regressed mid-experiment, not a bad initial lease
			# -- so this is fatal, not something to retry or replace.
			if ! boot "$node_target" "$tftp" "$kernel_build_dir/vmlinuz" "$initrd" \
				"$EXP_NAME" "$TARGET_KARGS" "1"; then
				echo "$(date -u +%FT%TZ) node=$node_target boot_log=boot-${node_target}.log" >> failed-nodes.log
				echo "FATAL: $node_target failed to reboot for system=$system after booting successfully before -- likely hardware failure, aborting." >&2
				for d in "${drivers_a[@]}" "${drivers_b[@]}"; do cleanup "$d"; done
				popd
				exit 1
			fi

			local target_console="console-$node_target"
			local target_log="boot-$node_target.log"

			# Queue and IRQ setup; must follow any change to the online CPUs.
			_pty_send "$target_console" "$target_log" \
				"/exp/net-affinity.sh" "NETAFF_${system}" 60 &&
			_pty_send "$target_console" "$target_log" "echo $somaxconn_min > /proc/sys/net/core/somaxconn" "SOMAXCONN_${system}" 10
			local mc_ret=$?
			if [ "$mc_ret" -eq "0" ]; then
				_pty_send "$target_console" "$target_log" "ulimit -n 65536; memcached $mc_args_a &" "MC_A_${system}" 30
				mc_ret=$?
			fi
			if [ "$mc_ret" -eq "0" ]; then
				_pty_send "$target_console" "$target_log" "ulimit -n 65536; memcached $mc_args_b &" "MC_B_${system}" 30
				mc_ret=$?
			fi

			if [ "$mc_ret" -ne "0" ]; then
				fin=$mc_ret
			else
				local pid_a pid_b
				pid_a=$($target_ssh "pgrep -f 'memcached.*-p ${MC_PORT_A}'")
				pid_b=$($target_ssh "pgrep -f 'memcached.*-p ${MC_PORT_B}'")

				if [ "$system" == "baseline" ]; then
					$target_ssh "mount -t cgroup2 none /sys/fs/cgroup 2>/dev/null; \
						echo +cpu > /sys/fs/cgroup/cgroup.subtree_control 2>/dev/null; \
						mkdir -p /sys/fs/cgroup/mc0 /sys/fs/cgroup/mc1; \
						echo '$cgroup_quota_us 100000' > /sys/fs/cgroup/mc0/cpu.max; \
						echo '$cgroup_quota_us 100000' > /sys/fs/cgroup/mc1/cpu.max; \
						echo $cgroup_burst_us > /sys/fs/cgroup/mc0/cpu.max.burst; \
						echo $cgroup_burst_us > /sys/fs/cgroup/mc1/cpu.max.burst; \
						echo $pid_a > /sys/fs/cgroup/mc0/cgroup.procs; \
						echo $pid_b > /sys/fs/cgroup/mc1/cgroup.procs"
				fi

				# Populate each instance's keyspace from its own master
				# only (no agents attached, so it isn't redundantly
				# reloaded on every agent) -- once per boot, not per
				# protocol below: ascii/binary are just wire encodings of
				# the same SET/GET commands, the stored data is identical.
				$ssh_a "ulimit -n 65536; mutilate --binary -s ${target_ip}:${MC_PORT_A} -T $(driver_threads "${drivers_a[0]}") -c 1 -d 64 --keysize=$KEYSIZE --valuesize=$VALUESIZE -r $KEYSPACE --loadonly"
				local load_ret_a=$?
				$ssh_b "ulimit -n 65536; mutilate --binary -s ${target_ip}:${MC_PORT_B} -T $(driver_threads "${drivers_b[0]}") -c 1 -d 64 --keysize=$KEYSIZE --valuesize=$VALUESIZE -r $KEYSPACE --loadonly"
				local load_ret_b=$?

				if [ "$load_ret_a" -eq "0" ] && [ "$load_ret_b" -eq "0" ]; then
					fin=0
					# Compare ascii vs binary wire protocol -- modern
					# literature reports binary as significantly faster
					# client/server-side; this is the upcall-relevant
					# question of whether that gap changes under upcall vs
					# baseline. Results (and flamegraphs) kept separate via
					# the ${protocol} filename component below.
					for protocol in "ascii" "binary"; do
						local protocol_flag=""
						[ "$protocol" == "binary" ] && protocol_flag="--binary"

						# Two concurrent perf record captures, one per
						# instance's memcached pid -- perf_stop signals both
						# (both processes are literally named "perf" on the
						# target) with a single pkill.
						local perf_ssh_pid_a perf_ssh_pid_b
						perf_record_start perf_ssh_pid_a "$target_ssh" "$pid_a" "/tmp/perf-${system}-${protocol}-a.data"
						perf_record_start perf_ssh_pid_b "$target_ssh" "$pid_b" "/tmp/perf-${system}-${protocol}-b.data"

						# Two independent, concurrent mutilate runs — one per
						# instance/port — so each reports its own throughput
						# and latency, at a steady, symmetric max-demand
						# target (no oscillation).
						$ssh_b "ulimit -n 65536; mutilate $protocol_flag -s ${target_ip}:${MC_PORT_B} -D 32 -d 8 -C $DRIVER_CONNS $agent_flags_b $measure_qps_flag_b -u $UPDATE_FRAC -i $IADIST --keysize=$KEYSIZE --valuesize=$VALUESIZE -r $KEYSPACE --time=$BENCH_TIME -q $TARGET_QPS --noload --save=/tmp/mutilate-${system}-${protocol}-b.stats > /tmp/mutilate-${system}-${protocol}-b.out 2>&1" &
						local bench_b_pid=$!

						$ssh_a "ulimit -n 65536; mutilate $protocol_flag -s ${target_ip}:${MC_PORT_A} -D 32 -d 8 -C $DRIVER_CONNS $agent_flags_a $measure_qps_flag_a -u $UPDATE_FRAC -i $IADIST --keysize=$KEYSIZE --valuesize=$VALUESIZE -r $KEYSPACE --time=$BENCH_TIME -q $TARGET_QPS --noload --save=/tmp/mutilate-${system}-${protocol}-a.stats > /tmp/mutilate-${system}-${protocol}-a.out 2>&1"
						local fin_a=$?

						wait $bench_b_pid
						local fin_b=$?

						perf_stop "$target_ssh" "$perf_ssh_pid_a" "$perf_ssh_pid_b"

						fin=$fin_a
						[ "$fin" -eq "0" ] && fin=$fin_b
						[ "$fin" -ne "0" ] && break
					done
				else
					fin=1
				fi
			fi

			for protocol in "ascii" "binary"; do
				if [ "$fin" -eq "0" ]; then
					for suffix in "a.stats" "a.out"; do
						sshpass -p root scp \
							-o StrictHostKeyChecking=no \
							-o UserKnownHostsFile=/dev/null \
							"root@${master_ip_a}:/tmp/mutilate-${system}-${protocol}-${suffix}" \
							"mutilate-${system}-${protocol}-${suffix}"
						fin=$?
						[ "$fin" -ne "0" ] && break
					done
				fi
				if [ "$fin" -eq "0" ]; then
					for suffix in "b.stats" "b.out"; do
						sshpass -p root scp \
							-o StrictHostKeyChecking=no \
							-o UserKnownHostsFile=/dev/null \
							"root@${master_ip_b}:/tmp/mutilate-${system}-${protocol}-${suffix}" \
							"mutilate-${system}-${protocol}-${suffix}"
						fin=$?
						[ "$fin" -ne "0" ] && break
					done
				fi
				if [ "$fin" -eq "0" ]; then
					sshpass -p root scp \
						-o StrictHostKeyChecking=no \
						-o UserKnownHostsFile=/dev/null \
						"root@${target_ip}:/tmp/perf-${system}-${protocol}-a.data" \
						"perf-${system}-${protocol}-a.data"
					fin=$?
				fi
				if [ "$fin" -eq "0" ]; then
					sshpass -p root scp \
						-o StrictHostKeyChecking=no \
						-o UserKnownHostsFile=/dev/null \
						"root@${target_ip}:/tmp/perf-${system}-${protocol}-b.data" \
						"perf-${system}-${protocol}-b.data"
					fin=$?
				fi
			done

			sleep 5
			cleanup "$node_target"
		done
	done

	for d in "${drivers_a[@]}" "${drivers_b[@]}"; do
		cleanup "$d"
	done
	popd
}

plot() {
	local script
	script=$(realpath exp-runners/$EXP_NAME/plot.py)
	RUNNER_DIR=$(realpath exp-runners/$EXP_NAME)

	local flamegraph_dir
	flamegraph_dir=$(flamegraph_tool_path "$RUNNER_DIR")

	local vmlinux
	vmlinux=$(realpath build/$EXP_NAME/vmlinux)
	local symfs_base
	symfs_base=$(realpath build/$EXP_NAME)

	pushd experiments/$EXP_NAME

	for system in "${SYSTEMS[@]}"; do
		# Both instances run the identical binary, so the build-id cache
		# registration (inside flamegraph_render) only needs to happen
		# once per system, but calling it again for the second instance
		# is harmless (keyed by build-id).
		for protocol in "ascii" "binary"; do
			for instance in "a" "b"; do
				if [ ! -f "perf-${system}-${protocol}-${instance}.data" ]; then
					echo "WARNING: perf-${system}-${protocol}-${instance}.data not found, skipping" >&2
					continue
				fi
				flamegraph_render "perf-${system}-${protocol}-${instance}.data" "$vmlinux" \
					"${symfs_base}/symfs-${system}/usr/bin/memcached" \
					"flamegraph-${system}-${protocol}-${instance}.svg" "memcached ${system} ${protocol} (instance ${instance})" "$flamegraph_dir"
				echo "wrote flamegraph-${system}-${protocol}-${instance}.svg"
			done
		done
	done

	python3 "${script}"

	popd
}

$(return >/dev/null 2>&1)

if [ "$?" -ne "0" ]; then
	build $1
	run $1 $2 $3 $4 $5 $6
	plot
fi
