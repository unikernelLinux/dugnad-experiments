#!/bin/bash

EXP_NAME="memcached-flame"

# Mutilate workload parameters:
#   - 10% sets: Twitter caches are read-dominated (~90% GETs)
#   - Key/value sizes and inter-arrival timing: mutilate's built-in
#     fb_key/fb_value/fb_ia, approximating Facebook's "ETC" request
#     stream (Atikoglu et al., SIGMETRICS 2012) -- see mutilate/README.md.
KEYSPACE=500000
UPDATE_FRAC=0.1
KEYSIZE="fb_key"
VALUESIZE="fb_value"
BENCH_TIME=60
# Delay between mutilate launch and perf start, so the perf window does
# not include connection setup. Not a scoring cutoff.
PERF_START_DELAY=5
TARGET_QPS=1600000

# Percent-of-TARGET_QPS levels to profile, not just saturation -- extra
# density near 100% to diagnose the latency hump just prior to saturation.
LOAD_LEVEL_PCTS=(25 50 75 90 95 100)

# -m for the *-evict arms. Smaller than the loaded dataset, so each SET must
# evict. The other arms use server_mem (no eviction).
EVICT_MEM=256

# Mutilate cluster driving load against the target: node-drivers/driver-ips
# are passed in from run-one.sh (num-drivers, default 1). Driver 0 is the
# mutilate master; the rest run as persistent agents (mutilate -A), attached
# via -a so load is generated from multiple machines at once.
#
# TOTAL_AGENT_THREADS, DRIVER_CONNS, and the mutilate depth (-D/-d below)
# are kept IDENTICAL to the latency experiment (memcached.sh) so this flame
# capture measures the same offered-load pattern the latency plot is drawn
# from -- a mismatched load generator makes the two uncomparable. Threads are
# split across recruited agents by CPU count via weighted_split().
TOTAL_AGENT_THREADS=250
DRIVER_CONNS=8
# Connections per agent thread (mutilate -c; the master sends it to the
# agents).
AGENT_CONNS=4

# Where common/driver/build.sh places its output (relative to repo root).
DRIVER_BUILD="build/$EXP_NAME/driver"

# numa_balancing=disable: automatic NUMA balancing's periodic per-thread
# page-protection scan + TLB shootdown (task_numa_work) causes a lock/IPI
# pileup under a many-threaded server (memcached, 20+ threads) taking a very
# high packet rate -- confirmed via soft-lockup traces on memcached-cotenant,
# a sibling experiment sharing this same target config, 2026-08-28. Not an
# upcall issue -- none of the stuck CPUs were executing upcall code.
# Receive ring entries per queue on the target (ethtool -G). The driver
# default with 20 queues is 194, and the card then drops packets
# (rx_brb_discard) from about 1.6M QPS. 4078 is the card's maximum.
RX_RING=4078
TARGET_KARGS="bnx2x.num_queues=20 sfc.rss_cpus=20 intel_idle.max_cstate=0 processor.max_cstate=0 file-max=16384 numa_balancing=disable transparent_hugepage=never"
DRIVER_KARGS="bnx2x.num_queues=20 sfc.rss_cpus=20"

build() {
	local base=$1
	local exp_root
	exp_root=$(pwd)

	rm -Rf $DRIVER_BUILD

	# Build UKL kernels. Cache keys cover everything that actually
	# determines each output (see common/buildcache.sh): linux/ is a
	# plain nested clone, gitignored by $base's own .gitignore, so it
	# needs its own repo_state_hash rather than relying on $base's
	# diff/status to see into it.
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
		&& cache_get "${baseline_key}-symfs" "$exp_root/build/$EXP_NAME/symfs-baseline/usr/bin/memcached"; then
		echo "build cache hit: kernel + baseline initrd + symfs"
	else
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
		cp initrd/app/memcached "$exp_root/build/$EXP_NAME/symfs-baseline/usr/bin/memcached"
		cache_put "$kernel_key" vmlinuz
		cache_put "$baseline_key" memcached-baseline-initrd.cpio.gz
		cache_put "${baseline_key}-symfs" "$exp_root/build/$EXP_NAME/symfs-baseline/usr/bin/memcached"
	fi

	if cache_get "$upcall_key" memcached-upcall-initrd.cpio.gz \
		&& cache_get "${upcall_key}-symfs" "$exp_root/build/$EXP_NAME/symfs-upcall/usr/bin/memcached"; then
		echo "build cache hit: upcall initrd + symfs"
	else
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

	# Query hardware properties of the target node from nodes.csv.
	local server_threads
	server_threads=$(server_threads "$node_target")
	local node_mem_mb
	node_mem_mb=$(node_field "$node_target" memory_mb)
	# 4096 MB: >= 7x the ~600 MB dataset, so the non-evict arms never evict.
	local server_mem=4096

	# Each agent's own -T, split evenly out of TOTAL_AGENT_THREADS (see
	# above) rather than each node's own driver_threads() hardware count.
	local agent_thread_shares
	local agent_weights=() wi
	for ((wi = 1; wi < num_drivers; wi++)); do
		agent_weights+=("$(driver_threads "${node_drivers[$wi]}")")
	done
	agent_thread_shares=($(weighted_split "$TOTAL_AGENT_THREADS" "${agent_weights[@]}"))

	# memcached's own -c (max simultaneous connections) must cover every
	# connection the mutilate cluster actually opens: the master's own -C
	# override (DRIVER_CONNS) plus TOTAL_AGENT_THREADS * AGENT_CONNS, plus a buffer
	# of 3*server_threads for memcached's own per-thread fd usage -- then
	# *2: memcached sets its OWN process open-files rlimit to exactly -c
	# (confirmed via /proc/<pid>/limits) and separately zeroes its listen
	# backlog forever (do_accept_new_conns(false) -> listen(fd,0), never
	# re-enabled under sustained load) the moment accept() hits EMFILE --
	# so -c needs real headroom beyond the raw count, not just enough to
	# cover it exactly. 2x was sufficient empirically (2026-10-15); drain-
	# looping accept() to EAGAIN (already fixed in vanilla memcached.c)
	# alone did not fix this, since EMFILE is a different error entirely.
	local mc_conns=$(( (DRIVER_CONNS + TOTAL_AGENT_THREADS * AGENT_CONNS + 3 * server_threads) * 2 ))

	echo "Target $node_target: ${server_threads} CPUs, ${node_mem_mb} MB RAM" \
	     "-> memcached -t ${server_threads} -m ${server_mem} -c ${mc_conns} -o no_maxconns_fast,hashpower=19"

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

	# No --binary here: agents never read their own command-line binary
	# flag when serving a benchmark round -- prep_agent() broadcasts a
	# fresh options_t (including .binary) from the MASTER on every single
	# mutilate invocation below, so these same persistent agents correctly
	# follow whichever protocol each round's master invocation uses.
	local agent_flags=""
	for ((i = 1; i < num_drivers; i++)); do
		sshpass -p root ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@${driver_ips[$i]} \
			"ulimit -n 65536; nohup mutilate -T ${agent_thread_shares[$((i - 1))]} -A < /dev/null > /tmp/mutilate-agent.log 2>&1 &"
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

	for system in "upcall" "baseline" "upcall-evict" "baseline-evict"; do
		# The -evict arms reuse the base system's initrd; only -m differs.
		local base="${system%%-*}"
		local initrd="$kernel_build_dir/memcached-${base}-initrd.cpio.gz"
		local mem="$server_mem"
		[ "$system" != "${system%-evict}" ] && mem="$EVICT_MEM"
		# -b sized to mc_conns, net.core.somaxconn raised to match below
		# -- memcached's listen() backlog has to absorb the whole cluster
		# opening connections at once when a round starts; confirmed via
		# /proc/net/netstat's ListenOverflows/ListenDrops on the target
		# that the default backlog (1024) was overflowing.
		if [ "$base" == "baseline" ]; then
			local mc_args="-u root -t ${server_threads} -m ${mem} -c ${mc_conns} -b ${mc_conns} -o no_maxconns_fast,hashpower=19"
		else
			local mc_args="-u root -m ${mem} -c ${mc_conns} -b ${mc_conns} -o no_maxconns_fast,hashpower=19"
		fi

		local fin=1
		while [ "$fin" != "0" ]; do
			# The target already booted successfully once (run-one.sh's
			# initial provisioning boot); a reboot failing here means the
			# hardware regressed mid-experiment, not a bad initial lease --
			# so this is fatal, not something to retry or replace.
			if ! boot "$node_target" "$tftp" "$kernel_build_dir/vmlinuz" "$initrd" \
				"$EXP_NAME" "$TARGET_KARGS" "1"; then
				echo "$(date -u +%FT%TZ) node=$node_target boot_log=boot-${node_target}.log" >> failed-nodes.log
				echo "FATAL: $node_target failed to reboot for system=$system after booting successfully before -- likely hardware failure, aborting." >&2
				for i in "${!node_drivers[@]}"; do cleanup "${node_drivers[$i]}"; done
				popd
				exit 1
			fi

			# Queue and IRQ setup; must follow any change to the online CPUs.
			_pty_send "$target_console" "$target_log" \
				"/exp/net-affinity.sh" "NETAFF_${system}" 60 &&
			_pty_send "$target_console" "$target_log" \
				"echo $mc_conns > /proc/sys/net/core/somaxconn" \
				"SOMAXCONN_${system}" \
				10
			local somaxconn_ret=$?

			if [ "$somaxconn_ret" -eq "0" ]; then
				set_rx_ring "$target_ssh" "$RX_RING"
				somaxconn_ret=$?
			fi

			# Start memcached on the target via PTY. ulimit -n first:
			# without it memcached raises its own open-files rlimit to
			# exactly -c with no margin for its listening socket/stdio/
			# internal pipes, so it runs out of real fds and rejects
			# connections (ERROR Too many open connections) slightly
			# short of the nominal -c cap.
			[ "$somaxconn_ret" -eq "0" ] && _pty_send "$target_console" "$target_log" \
				"ulimit -n 65536; memcached $mc_args &" \
				"MC_${system}" \
				30
			local mc_ret=$?

			if [ "$mc_ret" -ne "0" ]; then
				fin=$mc_ret
			else
				# Populate keyspace from the master only (SOL drops chars, hence ssh).
				$ssh "ulimit -n 65536; mutilate --binary -s $target_ip -T $(driver_threads "${node_drivers[0]}") -c 1 -d 64 --keysize=$KEYSIZE --valuesize=$VALUESIZE -r $KEYSPACE --loadonly"
				local load_ret=$?

				if [ "$load_ret" -eq "0" ]; then
					fin=0
					# Compare ascii vs binary wire protocol -- modern literature
					# reports binary as significantly faster client/server-side;
					# this is the upcall-relevant question of whether that gap
					# changes under upcall vs baseline. Same loaded keyspace for
					# both (ascii/binary are just wire encodings of the same
					# SET/GET commands), results (and flamegraphs) kept separate
					# via the ${protocol} filename component below.
					for protocol in "ascii" "binary"; do
						local protocol_flag=""
						[ "$protocol" == "binary" ] && protocol_flag="--binary"

						for pct in "${LOAD_LEVEL_PCTS[@]}"; do
							local qps=$(( TARGET_QPS * pct / 100 ))

							# Background mutilate at this level, let it run
							# through PERF_START_DELAY before perf starts recording --
							# perf record has no simple post-hoc way to drop an
							# initial span of samples cleanly, so the warmup is
							# excluded by starting the capture late instead.
							#
							# A bare "-q $TARGET_QPS -d 64" was tried and measured
							# on real hardware: with 16 real agents attached, it
							# topped out around 85-97K QPS (op_q pinned at 1.0 --
							# effectively no concurrency), nowhere near the
							# target -- the same -d 64 open-loop-depth value that
							# also caused a real agent segfault in
							# memcached-cotenant.sh (fixed there via -d 8).
							# Switching to -d 8 here too resolves the -q
							# throughput cap, without giving up --save (--scan,
							# the earlier workaround, doesn't support --save, so
							# mutilate-${system}.stats was never written and
							# cdf-comparison.pdf in plot() always found "no data").
							$ssh "ulimit -n 65536; mutilate $protocol_flag -s $target_ip -D 96 -d 96 -c $AGENT_CONNS -C $DRIVER_CONNS $bench_extra $measure_qps_flag -u $UPDATE_FRAC -i fb_ia --keysize=$KEYSIZE --valuesize=$VALUESIZE -r $KEYSPACE --time=$((PERF_START_DELAY + BENCH_TIME)) -q $qps --save=/tmp/mutilate-${system}-${protocol}-p${pct}.stats > /tmp/mutilate-${system}-${protocol}-p${pct}.out 2>&1" &
							local bench_pid=$!

							sleep $PERF_START_DELAY

							# Start perf record on the target for the
							# steady-state portion of the benchmark.
							local perf_ssh_pid
							perf_record_start perf_ssh_pid "$target_ssh" '$(pgrep memcached)' "/tmp/perf-${system}-${protocol}-p${pct}.data"

							sleep $BENCH_TIME

							# Signal perf to stop and finalize the output file.
							perf_stop "$target_ssh" "$perf_ssh_pid"

							wait "$bench_pid"
							fin=$?
							[ "$fin" -ne "0" ] && break
						done
						[ "$fin" -ne "0" ] && break
					done
				else
					fin=$load_ret
				fi
			fi

			for protocol in "ascii" "binary"; do
				if [ "$fin" -eq "0" ]; then
					sshpass -p root scp \
						-o StrictHostKeyChecking=no \
						-o UserKnownHostsFile=/dev/null \
						"root@${target_ip}:/tmp/perf-${system}-${protocol}-p*.data" \
						.
					fin=$?
				fi
				if [ "$fin" -eq "0" ]; then
					sshpass -p root scp \
						-o StrictHostKeyChecking=no \
						-o UserKnownHostsFile=/dev/null \
						"root@${master_ip}:/tmp/mutilate-${system}-${protocol}-p*.out" \
						.
					fin=$?
				fi
				if [ "$fin" -eq "0" ]; then
					sshpass -p root scp \
						-o StrictHostKeyChecking=no \
						-o UserKnownHostsFile=/dev/null \
						"root@${master_ip}:/tmp/mutilate-${system}-${protocol}-p*.stats" \
						.
					fin=$?
				fi
			done

			sleep 5
			cleanup "$node_target"
		done
	done

	for i in "${!node_drivers[@]}"; do
		cleanup "${node_drivers[$i]}"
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

	for system in "upcall" "baseline" "upcall-evict" "baseline-evict"; do
		for protocol in "ascii" "binary"; do
			for pct in "${LOAD_LEVEL_PCTS[@]}"; do
				if [ ! -f "perf-${system}-${protocol}-p${pct}.data" ]; then
					echo "WARNING: perf-${system}-${protocol}-p${pct}.data not found, skipping" >&2
					continue
				fi
				flamegraph_render "perf-${system}-${protocol}-p${pct}.data" "$vmlinux" \
					"${symfs_base}/symfs-${system%%-*}/usr/bin/memcached" \
					"flamegraph-${system}-${protocol}-p${pct}.svg" "memcached ${system} (${protocol}, ${pct}% load)" "$flamegraph_dir"
				echo "wrote flamegraph-${system}-${protocol}-p${pct}.svg"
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
