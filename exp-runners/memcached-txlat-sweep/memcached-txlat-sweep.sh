#!/bin/bash

EXP_NAME="memcached-txlat-sweep"

# Narrow-band outbound-latency sweep, single app, ONE pass per system (no
# 3-iteration repeat). Brackets the 900K-1.4M QPS bump and, at each level on
# both systems, captures the two in-kernel TX-path histograms exposed at
# debugfs /sys/kernel/debug/tx_lat (create->xmit and xmit->ACK-free) to see
# whether the send side of the tcp/driver stack tracks the bump. The histogram
# lives in the shared kernel, so it works for baseline as well as upcall.
#
# Workload params match memcached.sh (same conditions the crossover was
# observed under); -d 8 (closed-loop) is where the bump is most pronounced.
KEYSPACE=500000
UPDATE_FRAC=0.2
KEYSIZE="fb_key"
VALUESIZE="fb_value"

# 900K-1.4M in 100K steps -- brackets the bump with a clean point on either
# side. 20s per level.
QPS_LEVELS=(900000 1000000 1100000 1200000 1300000 1400000)
BENCH_TIME=20

TX_LAT=/sys/kernel/debug/tx_lat

# Mutilate cluster driving load against the target: node-drivers/driver-ips
# are passed in from run-one.sh (num-drivers, default 1). Driver 0 is the
# mutilate master; the rest run as persistent agents (mutilate -A), attached
# via -a so load is generated from multiple machines at once.
#
# TOTAL_AGENT_THREADS is sized to the QPS this experiment actually needs
# (max QPS_LEVELS=1.4M), not to the recruited hardware's raw core count:
# each agent thread opens DRIVER_CONNS connections, and at ~9470 qps/
# closed-loop-connection (measured on this hardware, see memcached.sh),
# the theoretical minimum is (1.4M/9470/8) ~= 18 threads; 20 gives a
# round number with ~13% headroom. Split evenly across however many
# agents are actually recruited via even_split() (common/inventory.sh) --
# using each node's full driver_threads() instead massively
# over-provisions connections on an FC830 (176 threads from a single
# agent alone).
TOTAL_AGENT_THREADS=40
DRIVER_CONNS=4

# Where common/driver/build.sh places its output (relative to repo root).
DRIVER_BUILD="build/$EXP_NAME/driver"

# numa_balancing=disable: see memcached-perf.sh/memcached-cotenant.sh --
# same target config, same real soft-lockup risk under high packet rate.
TARGET_KARGS="bnx2x.num_queues=20 sfc.rss_cpus=20 intel_idle.max_cstate=0 processor.max_cstate=0 numa_balancing=disable"
DRIVER_KARGS="bnx2x.num_queues=20 sfc.rss_cpus=20"

build() {
	local base=$1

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

	if cache_get "$kernel_key" vmlinuz && cache_get "$baseline_key" memcached-baseline-initrd.cpio.gz; then
		echo "build cache hit: kernel + baseline initrd"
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
		cache_put "$kernel_key" vmlinuz
		cache_put "$baseline_key" memcached-baseline-initrd.cpio.gz
	fi

	if cache_get "$upcall_key" memcached-upcall-initrd.cpio.gz; then
		echo "build cache hit: upcall initrd"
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
		cache_put "$upcall_key" memcached-upcall-initrd.cpio.gz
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
	local server_mem=$(( node_mem_mb * 80 / 100 ))

	# Each agent's own -T, split evenly out of TOTAL_AGENT_THREADS (see
	# above) rather than each node's own driver_threads() hardware count.
	local agent_thread_shares
	agent_thread_shares=($(even_split "$TOTAL_AGENT_THREADS" $((num_drivers - 1))))

	# memcached's own -c (max simultaneous connections) must cover every
	# connection the mutilate cluster actually opens: the master's own -C
	# override (DRIVER_CONNS) plus TOTAL_AGENT_THREADS*DRIVER_CONNS (each
	# agent is launched below with its own -c DRIVER_CONNS), plus a buffer
	# of 3*server_threads for memcached's own per-thread fd usage -- then
	# *2: memcached sets its OWN process open-files rlimit to exactly -c
	# (confirmed via /proc/<pid>/limits) and separately zeroes its listen
	# backlog forever (do_accept_new_conns(false) -> listen(fd,0), never
	# re-enabled under sustained load) the moment accept() hits EMFILE --
	# so -c needs real headroom beyond the raw count, not just enough to
	# cover it exactly. 2x was sufficient empirically (2026-10-15); drain-
	# looping accept() to EAGAIN (already fixed in vanilla memcached.c)
	# alone did not fix this, since EMFILE is a different error entirely.
	local mc_conns=$(( (DRIVER_CONNS + TOTAL_AGENT_THREADS * DRIVER_CONNS + 3 * server_threads) * 2 ))

	echo "Target $node_target: ${server_threads} CPUs, ${node_mem_mb} MB RAM" \
	     "-> memcached -t ${server_threads} -m ${server_mem} -c ${mc_conns} -o no_maxconns_fast"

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
			"ulimit -n 65536; nohup mutilate --binary -T ${agent_thread_shares[$((i - 1))]} -c $DRIVER_CONNS -A < /dev/null > /tmp/mutilate-agent.log 2>&1 &"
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

	for system in "upcall" "baseline"; do
		local initrd="$kernel_build_dir/memcached-${system}-initrd.cpio.gz"
		# -b sized to mc_conns, net.core.somaxconn raised to match below
		# -- memcached's listen() backlog has to absorb the whole cluster
		# opening connections at once when a round starts; confirmed via
		# /proc/net/netstat's ListenOverflows/ListenDrops on the target
		# that the default backlog (1024) was overflowing.
		if [ "$system" == "baseline" ]; then
			local mc_args="-u root -t ${server_threads} -m ${server_mem} -c ${mc_conns} -b ${mc_conns} -o no_maxconns_fast"
		else
			local mc_args="-u root -m ${server_mem} -c ${mc_conns} -b ${mc_conns} -o no_maxconns_fast"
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

			# Start memcached on the target via PTY. For upcall, enable the
			# libupcall batch/userspace-time histogram (UPCALL_BATCH_STATS
			# spawns the monitor; UPCALL_BATCH_CTL lets us reset/dump it per
			# QPS level, mirroring the tx_lat debugfs flow). No-op on baseline
			# (not linked against libupcall).
			local mc_env=""
			[ "$system" == "upcall" ] && mc_env="UPCALL_BATCH_STATS=/tmp/batch-cont.csv UPCALL_BATCH_CTL=/tmp/batchctl UPCALL_BATCH_INTERVAL_MS=25 "

			# Queue and IRQ setup; must follow any change to the online CPUs.
			_pty_send "$target_console" "$target_log" \
				"/exp/net-affinity.sh" "NETAFF_${system}" 60 &&
			_pty_send "$target_console" "$target_log" \
				"echo $mc_conns > /proc/sys/net/core/somaxconn" \
				"SOMAXCONN_${system}" \
				10
			local somaxconn_ret=$?

			# ulimit -n first: without it memcached raises its own
			# open-files rlimit to exactly -c with no margin for its
			# listening socket/stdio/internal pipes, so it runs out of
			# real fds and rejects connections (ERROR Too many open
			# connections) slightly short of the nominal -c cap.
			[ "$somaxconn_ret" -eq "0" ] && _pty_send "$target_console" "$target_log" \
				"ulimit -n 65536; ${mc_env}memcached $mc_args &" \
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
					# One memcached instance, one keyspace load, then loop over
					# QPS_LEVELS back to back (no reboot). Each level enables +
					# resets the tx_lat histogram, runs its mutilate --time run,
					# then dumps tx_lat. A failure at any level aborts the whole
					# per-system sweep and retries from the top (no partial resume).
					$target_ssh "mount -t debugfs none /sys/kernel/debug 2>/dev/null; true"
					fin=0
					for qps in "${QPS_LEVELS[@]}"; do
						$target_ssh "echo 1 > $TX_LAT"	# enable + reset
						# Reset the libupcall batch/utime histogram for this level
						# (tag = qps so repeated resets differ, tripping the
						# monitor's content-changed check). Upcall only.
						[ "$system" == "upcall" ] && $target_ssh "echo reset $qps > /tmp/batchctl"

						$ssh "ulimit -n 65536; mutilate --binary -s $target_ip -D 32 -d 8 -C $DRIVER_CONNS $bench_extra $measure_qps_flag -u $UPDATE_FRAC -i fb_ia --keysize=$KEYSIZE --valuesize=$VALUESIZE -r $KEYSPACE --time=$BENCH_TIME -q $qps --save=/tmp/mutilate-${system}-${qps}.stats > /tmp/mutilate-${system}-${qps}.out 2>&1"
						fin=$?

						# Dump (its "on 1" line verifies it was enabled), then disable.
						$target_ssh "cat $TX_LAT > /tmp/txlat-${system}-${qps}.txt; echo 0 > $TX_LAT"
						# Snapshot the libupcall histogram for this level; sleep
						# past one monitor poll (25ms) so the file is written
						# before we move on / scp it back. Upcall only.
						[ "$system" == "upcall" ] && $target_ssh "echo dump /tmp/batchsnap-${system}-${qps}.txt > /tmp/batchctl; sleep 0.3"
						[ "$fin" -ne "0" ] && break
					done
				else
					fin=$load_ret
				fi
			fi

			if [ "$fin" -eq "0" ]; then
				for qps in "${QPS_LEVELS[@]}"; do
					sshpass -p root scp \
						-o StrictHostKeyChecking=no \
						-o UserKnownHostsFile=/dev/null \
						"root@${target_ip}:/tmp/txlat-${system}-${qps}.txt" \
						"txlat-${system}-${qps}.txt"
					fin=$?
					[ "$fin" -ne "0" ] && break

					sshpass -p root scp \
						-o StrictHostKeyChecking=no \
						-o UserKnownHostsFile=/dev/null \
						"root@${master_ip}:/tmp/mutilate-${system}-${qps}.out" \
						"mutilate-${system}-${qps}.out"
					fin=$?
					[ "$fin" -ne "0" ] && break

					sshpass -p root scp \
						-o StrictHostKeyChecking=no \
						-o UserKnownHostsFile=/dev/null \
						"root@${master_ip}:/tmp/mutilate-${system}-${qps}.stats" \
						"mutilate-${system}-${qps}.stats"
					fin=$?
					[ "$fin" -ne "0" ] && break

					# Per-level libupcall batch/utime snapshot (upcall only;
					# the file only exists on the target for that system).
					if [ "$system" == "upcall" ]; then
						sshpass -p root scp \
							-o StrictHostKeyChecking=no \
							-o UserKnownHostsFile=/dev/null \
							"root@${target_ip}:/tmp/batchsnap-${system}-${qps}.txt" \
							"batchsnap-${system}-${qps}.txt"
						fin=$?
						[ "$fin" -ne "0" ] && break
					fi
				done
			fi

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
