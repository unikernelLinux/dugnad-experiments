#!/bin/bash

EXP_NAME="memcached-stats"

# Mutilate workload parameters approximating Twitter cache trace characteristics:
#   - Zipfian theta 0.99: heavy key skew observed in Twitter cluster traces
#   - 10% sets: Twitter caches are read-dominated (~90% GETs)
#   - Key sizes 16-64 bytes, values 64-1024 bytes: approximates Twitter ETC
KEYSPACE=500000
ZIPFIAN_THETA=0.99
UPDATE_FRAC=0.2
KEYSIZE="fixed:64"
VALUESIZE="uniform:1024"
BENCH_TIME=20

# WARMUP_TIME lets the open-loop queue settle at each level's target rate
# before the window that actually gets scored -- plot.py drops samples
# with t < WARMUP_TIME using the .stats file's own timestamp column, so
# this cutoff can be revisited later without rerunning the experiment (see
# plot.py's own WARMUP_TIME, kept in sync with this one). No connections
# are restarted between warmup and measurement, or between levels, so
# there's no connection-churn transient to warm through -- only the
# depth/backlog settling to steady state at the new rate.
WARMUP_TIME=5

# QPS-vs-latency sweep: one mutilate invocation per QPS point (not
# mutilate's own --scan=min:max:step, which is mutually exclusive with
# --save -- confirmed earlier in exp-runners/memcached-flame's history:
# --scan+--save produces no stats file at all, not partial data) -- each
# run with -q (fixed target) and --save, giving real per-request latency
# data at every level instead of just mutilate's aggregated percentile
# summary line. min=0 is deliberately excluded -- mutilate treats qps<=0
# as unthrottled/closed-loop (fire as fast as possible), not "no load",
# so it wouldn't land at the low end of the curve.
QPS_SCAN_MIN=80000
QPS_SCAN_MAX=1600000
QPS_SCAN_STEP=80000

ITERS="1 2 3"

# Mutilate cluster driving load against the target: node-drivers/driver-ips
# are passed in from run-one.sh (num-drivers, default 1). Driver 0 is the
# mutilate master (runs --loadonly and the real benchmark); the rest run as
# persistent agents (mutilate -A), attached via -a so load is generated from
# multiple machines at once.
#
# TOTAL_AGENT_THREADS is sized to the QPS this experiment actually needs,
# not to the recruited hardware's raw core count: at QPS_SCAN_MAX=1.6M,
# a single closed-loop client's own throughput ceiling (~1/latency, using
# this experiment's own measured unsaturated mean latency of ~105.6us at
# q=80000, weighted by UPDATE_FRAC) is ~9470 qps, so ~169 connections is
# the theoretical minimum to generate 1.6M qps; 200 gives a round number
# with a bit of headroom. Split evenly across however many agents are
# actually recruited via even_split() (common/inventory.sh) -- using each
# node's full driver_threads() instead (its real hardware core count)
# massively over-provisions connections on an FC830 (176 threads from a
# single agent alone) relative to what's actually needed, which is what
# drove baseline memcached's accept-queue overrun today.
TOTAL_AGENT_THREADS=200
DRIVER_CONNS=8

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

	rm -Rf $DRIVER_BUILD

	# Build images. Cache keys cover everything that actually determines
	# each output (see common/buildcache.sh): linux/ is a plain nested
	# clone, gitignored by $base's own .gitignore, so it needs its own
	# repo_state_hash rather than relying on $base's diff/status to see
	# into it. repo_state_hash(".") is computed AFTER the savedconfig sed
	# below, so it naturally differs from every other experiment's own
	# kernel_key (CONFIG_UPCALLS_STATS=y shows up as part of the diff
	# against HEAD) instead of colliding with their stats-disabled kernel.
	pushd $base
	# This experiment is the only one that needs the kernel's
	# upcall_submit() dwell-time histogram (CONFIG_UPCALLS_STATS, gates
	# upcalls.c's submit_ns debugfs node) -- it's off by default (see
	# savedconfig's git history, "Disable upcall stats by default")
	# since it isn't free, so flip it on here and restore it once both
	# images are built so later experiments sharing this $base tree
	# build without it.
	sed -i 's/^# CONFIG_UPCALLS_STATS is not set$/CONFIG_UPCALLS_STATS=y/' savedconfig

	local vanilla_sha upcalls_sha kernel_key baseline_key upcall_key
	vanilla_sha=$(git -C memcached/memcached rev-parse vanilla)
	upcalls_sha=$(git -C memcached/memcached rev-parse upcalls)
	kernel_key=$(cache_key "$(repo_state_hash .)" "$(repo_state_hash linux)")
	baseline_key=$(cache_key "$kernel_key" "$vanilla_sha" baseline)
	upcall_key=$(cache_key "$kernel_key" "$upcalls_sha" upcall)

	if cache_get "$kernel_key" vmlinuz && cache_get "$baseline_key" memcached-baseline-initrd.cpio.gz; then
		echo "build cache hit: kernel + baseline initrd"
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
		cache_put "$kernel_key" vmlinuz
		cache_put "$baseline_key" memcached-baseline-initrd.cpio.gz
	fi

	if cache_get "$upcall_key" memcached-upcall-initrd.cpio.gz; then
		echo "build cache hit: upcall initrd"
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
		cache_put "$upcall_key" memcached-upcall-initrd.cpio.gz
	fi

	git checkout -- savedconfig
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
	# inputs -- kernel_key applies here too, and correctly differs from
	# every other experiment's own driver_key since it's derived from
	# this kernel_key) plus packages the mutilate binary into an
	# initramfs; cached wholesale as a black box, keyed on everything
	# that determines its two output files.
	#
	# NOTE: common/driver/build.sh reads savedconfig straight from disk
	# ($LINUX_SRC/../savedconfig), which has already been restored to
	# CONFIG_UPCALLS_STATS off by the `git checkout -- savedconfig` above
	# -- so on a cache MISS the driver kernel it builds does NOT actually
	# get the stats config (harmless: the driver never runs memcached or
	# reads these debugfs nodes), but it does mean this experiment's
	# driver_key cache entry is unshared with no one else -- an
	# acceptable, pre-existing quirk, not a regression from caching.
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
	mkdir -p "build/$EXP_NAME"
	cp $base/vmlinuz "build/$EXP_NAME/vmlinuz"
	cp $base/memcached-baseline-initrd.cpio.gz "build/$EXP_NAME/memcached-baseline-initrd.cpio.gz"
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
	TARGET_BOOT_MARKER="UPCALL BOOTED"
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
	local server_mem=$(( node_mem_mb * 80 / 100 ))

	# Each agent's own -T, split evenly out of TOTAL_AGENT_THREADS (see
	# above) rather than each node's own driver_threads() hardware count.
	local agent_thread_shares
	agent_thread_shares=($(even_split "$TOTAL_AGENT_THREADS" $((num_drivers - 1))))

	# memcached's own -c (max simultaneous connections) must cover every
	# connection the mutilate cluster actually opens: the master's own -C
	# override (DRIVER_CONNS, below) plus the agents' TOTAL_AGENT_THREADS
	# (agents here get no explicit -c of their own, so they're at
	# mutilate's default of 1 connection per thread, i.e. total agent
	# connections == TOTAL_AGENT_THREADS exactly) -- otherwise memcached
	# silently starts closing/rejecting connections mid-benchmark once its
	# compiled-in default (1024) is exceeded.
	#
	# *2: last-ditch experiment (2026-10-15) -- doubling -c/-b/somaxconn
	# (all three sized off this one value, below) in case the real
	# constraint is simply more headroom than the formula above provides,
	# despite the accept-queue-drain fix in vanilla memcached not having
	# resolved the Recv-Q=40 stall on its own.
	local mc_conns=$(( (DRIVER_CONNS + TOTAL_AGENT_THREADS + 3 * server_threads) * 2 ))

	echo "Target $node_target: ${server_threads} CPUs, ${node_mem_mb} MB RAM" \
	     "-> memcached -t ${server_threads} -m ${server_mem} -c ${mc_conns} -o no_maxconns_fast"

	mkdir -p experiments/$EXP_NAME
	pushd experiments/$EXP_NAME

	local target_console="console-$node_target"
	local target_log="boot-$node_target.log"

	# Driver 0 is the mutilate master (runs --loadonly and the real
	# benchmark); every other driver is a persistent agent, attached to the
	# master via -a. All drivers are already leased and booted by
	# run-one.sh before run() is called.
	local master_ip="${driver_ips[0]}"
	local ssh="sshpass -p root ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@${master_ip}"
	local target_ssh="sshpass -p root ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@${target_ip}"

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

	for system in "upcall" "baseline"; do
		local initrd="$kernel_build_dir/memcached-${system}-initrd.cpio.gz"
		# -b sized to mc_conns -- the same worst-case simultaneous-
		# connection bound already used for -c, since that's exactly the
		# burst memcached's listen() backlog has to absorb when a round
		# starts and the whole cluster opens connections at once.
		# Confirmed via /proc/net/netstat's ListenOverflows/ListenDrops on
		# the target: memcached's default backlog (1024) was overflowing,
		# dropping SYNs -- the affected agent's own connect() then times
		# out, and mutilate's agent protocol has no timeout of its own, so
		# one dropped agent hangs the master forever (2026-10-13 hang).
		if [ "$system" == "baseline" ]; then
			local mc_args="-u root -t ${server_threads} -m ${server_mem} -c ${mc_conns} -b ${mc_conns} -o no_maxconns_fast"
		else
			local mc_args="-u root -m ${server_mem} -c ${mc_conns} -b ${mc_conns} -o no_maxconns_fast"
		fi

		for iter in $ITERS; do
			local fin=1
			while [ "$fin" != "0" ]; do
				# The target already booted successfully once (run-one.sh's
				# initial provisioning boot); a reboot failing here means the
				# hardware regressed mid-experiment, not a bad initial lease
				# -- so this is fatal, not something to retry or replace.
				if ! boot "$node_target" "$tftp" "$kernel_build_dir/vmlinuz" "$initrd" \
					"$EXP_NAME" "$TARGET_KARGS" "1"; then
					echo "$(date -u +%FT%TZ) node=$node_target boot_log=boot-${node_target}.log" >> failed-nodes.log
					echo "FATAL: $node_target failed to reboot for system=$system iter=$iter after booting successfully before -- likely hardware failure, aborting." >&2
					for i in "${!node_drivers[@]}"; do cleanup "${node_drivers[$i]}"; done
					popd
					exit 1
				fi

				# net.core.somaxconn must be raised to at least mc_conns too
				# -- the kernel clamps listen()'s backlog to
				# min(somaxconn, -b), so -b alone would otherwise still get
				# silently capped back down.
				_pty_send "$target_console" "$target_log" \
					"echo $mc_conns > /proc/sys/net/core/somaxconn" \
					"SOMAXCONN_${system}_${iter}" \
					10
				local mc_ret=$?

				if [ "$mc_ret" -eq "0" ]; then
					# Start memcached on the target via PTY. ulimit -n first:
					# without it memcached raises its own open-files rlimit to
					# exactly -c with no margin for its listening socket/stdio/
					# internal pipes, so it runs out of real fds and rejects
					# connections (ERROR Too many open connections) slightly
					# short of the nominal -c cap.
					_pty_send "$target_console" "$target_log" \
						"ulimit -n 65536; memcached $mc_args &" \
						"MC_${system}_${iter}" \
						30
					mc_ret=$?
				fi

				if [ "$mc_ret" -ne "0" ]; then
					fin=$mc_ret
				else
					# Populate keyspace from the master only (SOL drops chars, hence
					# ssh) -- once per boot, not per protocol below: ascii/binary are
					# just wire encodings of the same SET/GET commands, the stored
					# data itself is identical either way.
					$ssh "ulimit -n 65536; mutilate --binary -s $target_ip -T $(driver_threads "${node_drivers[0]}") -c 1 -d 64 --keysize=$KEYSIZE --valuesize=$VALUESIZE -r $KEYSPACE --loadonly"
					local load_ret=$?

					if [ "$load_ret" -eq "0" ]; then
						fin=0
						# Compare ascii vs binary wire protocol -- modern literature
						# reports binary as significantly faster client/server-side;
						# this is the upcall-relevant question of whether that gap
						# changes under upcall vs baseline. Same loaded keyspace for
						# both, results kept separate via the ${protocol} filename
						# component below.
						for protocol in "ascii" "binary"; do
							local protocol_flag=""
							[ "$protocol" == "binary" ] && protocol_flag="--binary"

							# One continuous mutilate invocation per QPS level --
							# -q fixes the target rate for the whole invocation
							# (no restart between warmup and measurement, see
							# WARMUP_TIME above); --save captures every raw
							# per-request sample, filtered by level via the
							# ${qps} filename component below.
							for qps in $(seq $QPS_SCAN_MIN $QPS_SCAN_STEP $QPS_SCAN_MAX); do
								# Reset the kernel's whole-syscall upcall_submit()
								# time histogram and every per-manager counters/
								# dwell file right before this level (any write to
								# either debugfs node zeroes it) so each level's
								# dump is just that level's own distribution, not
								# cumulative since boot. Upcall-only -- none of
								# these debugfs nodes exist under the baseline
								# kernel. managers/* is a dynamic set (one file per
								# event_manager, e.g. per NUMA domain), hence the
								# glob rather than a fixed path.
								[ "$system" == "upcall" ] && $target_ssh \
									"mount -t debugfs none /sys/kernel/debug 2>/dev/null; echo 1 > /sys/kernel/debug/upcall/submit_ns; for f in /sys/kernel/debug/upcall/managers/*; do echo 1 > \"\$f\"; done 2>/dev/null"

								$ssh "ulimit -n 65536; mutilate $protocol_flag -s $target_ip -D 96 -d 96 -C $DRIVER_CONNS $bench_extra -u $UPDATE_FRAC -i exponential:2 --keysize=$KEYSIZE --valuesize=$VALUESIZE -r $KEYSPACE -q $qps --time=$((WARMUP_TIME + BENCH_TIME)) --save=/tmp/mutilate-${system}-${protocol}-${iter}-${qps}.stats > /tmp/mutilate-${system}-${protocol}-${iter}-${qps}.out 2>&1"
								fin=$?

								[ "$system" == "upcall" ] && $target_ssh \
									"cat /sys/kernel/debug/upcall/submit_ns" \
									> "submit_ns-${protocol}-${iter}-${qps}.txt"

								# One section per manager id (upcall_mgr_show's own
								# per-cpu counters line, then that cpu's non-empty
								# dwell buckets) -- see upcalls.c, managers/<id>.
								[ "$system" == "upcall" ] && $target_ssh \
									"for f in /sys/kernel/debug/upcall/managers/*; do echo \"=mgr \$(basename \$f)\"; cat \"\$f\"; done 2>/dev/null" \
									> "managers-${protocol}-${iter}-${qps}.txt"

								[ "$fin" -ne "0" ] && break
							done
							[ "$fin" -ne "0" ] && break
						done
					else
						fin=$load_ret
					fi
				fi

				if [ "$fin" -eq "0" ]; then
					sshpass -p root scp \
						-o StrictHostKeyChecking=no \
						-o UserKnownHostsFile=/dev/null \
						"root@${master_ip}:/tmp/mutilate-${system}-*-${iter}-*.*" \
						"."
					fin=$?
				fi

				sleep 5
				cleanup "$node_target"
			done
		done
	done

	for i in "${!node_drivers[@]}"; do
		cleanup "${node_drivers[$i]}"
	done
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
