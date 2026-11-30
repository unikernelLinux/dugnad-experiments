#!/bin/bash

EXP_NAME="memcached-batch-hist"

# Upcall-only: collects libupcall's own opt-in completion-batch-size
# histogram (upcall.c's UPCALL_BATCH_STATS/_CTL/_INTERVAL_MS) across the
# same QPS sweep memcached.sh uses for single-app performance. Baseline
# memcached isn't linked against libupcall, so there's nothing to collect
# there -- this experiment only ever boots the upcall image.

# Mutilate workload parameters -- identical to memcached.sh's, so the batch
# histogram is collected under the same workload this project already
# treats as its single-app baseline.
KEYSPACE=500000
UPDATE_FRAC=0.1
KEYSIZE="fb_key"
VALUESIZE="fb_value"
BENCH_TIME=30
WARMUP_TIME=0

# Same QPS sweep as memcached.sh (see that script for why these values and
# why one mutilate invocation per level rather than --scan).
QPS_SCAN_MIN=80000
QPS_SCAN_MAX=1600000
QPS_SCAN_STEP=80000

ITERS="1 2 3"

# Mutilate cluster sizing -- identical values to memcached.sh.
TOTAL_AGENT_THREADS=250
DRIVER_CONNS=8
# Connections per agent thread (mutilate -c; the master sends it to the
# agents).
AGENT_CONNS=4
# Target NIC receive ring, set after each boot (see memcached.sh).
RX_RING=4078

# Where common/driver/build.sh places its output (relative to repo root).
DRIVER_BUILD="build/$EXP_NAME/driver"

TARGET_KARGS="bnx2x.num_queues=20 sfc.rss_cpus=20 intel_idle.max_cstate=0 processor.max_cstate=0 file-max=16384 numa_balancing=disable transparent_hugepage=never"
DRIVER_KARGS="bnx2x.num_queues=20 sfc.rss_cpus=20 file-max=16384"

build() {
	local base=$1

	rm -Rf $DRIVER_BUILD

	# Build images. Builds both baseline and upcall (matching memcached.sh's
	# build(), even though this experiment never boots baseline) rather than
	# trimming the shared build sequence -- the upcall build phase doesn't
	# rebuild vmlinuz itself, relying on the baseline phase having already
	# done so; skipping that phase would need re-verifying that dependency.
	# Cache keys cover everything that actually determines each output (see
	# common/buildcache.sh): linux/ is a plain nested clone, gitignored by
	# $base's own .gitignore, so it needs its own repo_state_hash rather
	# than relying on $base's diff/status to see into it.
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
	popd

	# Build mutilate — the binary is picked up by the driver initramfs build below.
	pushd exp-runners/$EXP_NAME
	if [ ! -d mutilate ]; then
		git clone https://github.com/unikernelLinux/mutilate.git
	fi
	pushd mutilate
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
	timeout -f "$timeout" bash -c "(tail -F --lines=0 '$log' &) | grep -q '${marker}_0'"
}

run() {
	local base=$1
	local kernel_build_dir
	kernel_build_dir=$(realpath "build/$EXP_NAME")
	local node_target=$2
	local tftp=$3
	local target_ip=$4
	local node_drivers=($5)
	local driver_ips=($6)
	local num_drivers=${#node_drivers[@]}

	local server_threads
	server_threads=$(server_threads "$node_target")
	local node_mem_mb
	node_mem_mb=$(node_field "$node_target" memory_mb)
	local server_mem=4096

	local agent_thread_shares
	local agent_weights=() wi
	for ((wi = 1; wi < num_drivers; wi++)); do
		agent_weights+=("$(driver_threads "${node_drivers[$wi]}")")
	done
	agent_thread_shares=($(weighted_split "$TOTAL_AGENT_THREADS" "${agent_weights[@]}"))

	# See memcached.sh for the full -c/-b/somaxconn derivation and the
	# *2 headroom (confirmed fix for memcached's EMFILE -> permanent
	# listen-backlog-zero stall).
	local mc_conns=$(( (DRIVER_CONNS + TOTAL_AGENT_THREADS * AGENT_CONNS + 3 * server_threads) * 2 ))

	echo "Target $node_target: ${server_threads} CPUs, ${node_mem_mb} MB RAM" \
	     "-> memcached -m ${server_mem} -c ${mc_conns} -o no_maxconns_fast (upcall only)"

	mkdir -p experiments/$EXP_NAME
	pushd experiments/$EXP_NAME

	local target_console="console-$node_target"
	local target_log="boot-$node_target.log"
	local target_ssh="sshpass -p root ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@${target_ip}"

	local master_ip="${driver_ips[0]}"
	local ssh="sshpass -p root ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@${master_ip}"

	local agent_flags=""
	for ((i = 1; i < num_drivers; i++)); do
		sshpass -p root ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@${driver_ips[$i]} \
			"ulimit -n 65536; nohup mutilate -T ${agent_thread_shares[$((i - 1))]} -A < /dev/null > /tmp/mutilate-agent.log 2>&1 &"
		agent_flags+=" -a ${driver_ips[$i]}"
	done
	local bench_extra=""
	[ -n "$agent_flags" ] && bench_extra="$agent_flags --noload"
	# Same -Q as memcached.sh: the master measures on its own connections.
	local measure_qps_flag=""
	[ -n "$agent_flags" ] && measure_qps_flag="-Q 1000"

	local initrd="$kernel_build_dir/memcached-upcall-initrd.cpio.gz"
	local mc_args="-u root -m ${server_mem} -c ${mc_conns} -b ${mc_conns} -o no_maxconns_fast,hashpower=19"

	# Enables libupcall's own completion-batch-size histogram (upcall.c):
	# UPCALL_BATCH_STATS spawns the background monitor and names a
	# continuous CSV we don't otherwise use here; UPCALL_BATCH_CTL is the
	# control file this script writes reset/dump commands to, to bracket
	# each QPS level (mirroring memcached-txlat-sweep.sh's own use of the
	# same mechanism). 25ms interval matches that script's convention.
	local mc_env="UPCALL_BATCH_STATS=/tmp/batch-cont.csv UPCALL_BATCH_CTL=/tmp/batchctl UPCALL_BATCH_INTERVAL_MS=25 "

	for iter in $ITERS; do
		local fin=1
		while [ "$fin" != "0" ]; do
			if ! boot "$node_target" "$tftp" "$kernel_build_dir/vmlinuz" "$initrd" \
				"$EXP_NAME" "$TARGET_KARGS" "1"; then
				echo "$(date -u +%FT%TZ) node=$node_target boot_log=boot-${node_target}.log" >> failed-nodes.log
				echo "FATAL: $node_target failed to reboot for iter=$iter after booting successfully before -- likely hardware failure, aborting." >&2
				for i in "${!node_drivers[@]}"; do cleanup "${node_drivers[$i]}"; done
				popd
				exit 1
			fi

			# net.core.somaxconn must be raised to at least mc_conns too --
			# the kernel clamps listen()'s backlog to min(somaxconn, -b).
			# Queue and IRQ setup; must follow any change to the online CPUs.
			_pty_send "$target_console" "$target_log" \
				"/exp/net-affinity.sh" "NETAFF_${iter}" 60 &&
			_pty_send "$target_console" "$target_log" \
				"echo $mc_conns > /proc/sys/net/core/somaxconn" \
				"SOMAXCONN_${iter}" \
				10
			local mc_ret=$?

			if [ "$mc_ret" -eq "0" ]; then
				set_rx_ring "$target_ssh" "$RX_RING"
				mc_ret=$?
			fi

			if [ "$mc_ret" -eq "0" ]; then
				# ulimit -n first: see memcached.sh for why.
				_pty_send "$target_console" "$target_log" \
					"ulimit -n 65536; ${mc_env}memcached $mc_args &" \
					"MC_${iter}" \
					30
				mc_ret=$?
			fi

			if [ "$mc_ret" -ne "0" ]; then
				fin=$mc_ret
			else
				$ssh "ulimit -n 65536; mutilate --binary -s $target_ip -T $(driver_threads "${node_drivers[0]}") -c 1 -d 64 --keysize=$KEYSIZE --valuesize=$VALUESIZE -r $KEYSPACE --loadonly"
				local load_ret=$?

				if [ "$load_ret" -eq "0" ]; then
					fin=0

					# Per-manager event-placement counters (upcall.c):
					# /sys/kernel/debug/upcall/managers/<id> is read-only (no
					# reset, unlike batchctl/submit_ns), so each level's own
					# contribution is a delta against the previous cumulative
					# snapshot -- "mgrstats-${iter}-0.txt" is that delta's
					# zero point, taken here before any level has run. One
					# manager per memcached process (confirmed via libupcall
					# source), so the first (only) entry under managers/ is it.
					#
					# The manager doesn't exist immediately after --loadonly
					# succeeds -- confirmed empty on a real run (2026-10-22):
					# it's apparently only created once the worker threads'
					# real event loop spins up, not at process start or during
					# --loadonly's own (differently-served) connection. Poll
					# for it rather than assuming it's there already.
					local mgr_id="" mgr_tries
					for ((mgr_tries = 0; mgr_tries < 20; mgr_tries++)); do
						mgr_id=$($target_ssh "mount -t debugfs none /sys/kernel/debug 2>/dev/null; ls /sys/kernel/debug/upcall/managers/ 2>/dev/null | head -1")
						[ -n "$mgr_id" ] && break
						sleep 0.5
					done
					if [ -z "$mgr_id" ]; then
						echo "WARNING: no upcall manager appeared under /sys/kernel/debug/upcall/managers/ after 10s (iter=$iter) -- mgrstats will be empty this iter" >&2
					fi
					$target_ssh "cat /sys/kernel/debug/upcall/managers/$mgr_id" > "mgrstats-${iter}-0.txt"

					for qps in $(seq $QPS_SCAN_MIN $QPS_SCAN_STEP $QPS_SCAN_MAX); do
						# Reset the batch histogram for this level (tag = qps
						# so repeated resets differ, tripping the monitor's
						# content-changed check).
						$target_ssh "echo reset $qps > /tmp/batchctl"

						$ssh "ulimit -n 65536; mutilate --binary -s $target_ip -D 96 -d 96 -c $AGENT_CONNS -C $DRIVER_CONNS $bench_extra $measure_qps_flag -u $UPDATE_FRAC -i fb_ia --keysize=$KEYSIZE --valuesize=$VALUESIZE -r $KEYSPACE -q $qps --time=$((WARMUP_TIME + BENCH_TIME)) --save=/tmp/mutilate-${iter}-${qps}.stats > /tmp/mutilate-${iter}-${qps}.out 2>&1"
						fin=$?

						# Dump this level's cumulative histogram, then give the
						# monitor one more poll interval to actually write it
						# before we move on / scp it back.
						$target_ssh "echo dump /tmp/batchhist-${iter}-${qps}.txt > /tmp/batchctl; sleep 0.3"

						$target_ssh "cat /sys/kernel/debug/upcall/managers/$mgr_id" > "mgrstats-${iter}-${qps}.txt"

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
					"root@${master_ip}:/tmp/mutilate-${iter}-*.*" \
					"."
				fin=$?
			fi

			if [ "$fin" -eq "0" ]; then
				for qps in $(seq $QPS_SCAN_MIN $QPS_SCAN_STEP $QPS_SCAN_MAX); do
					sshpass -p root scp \
						-o StrictHostKeyChecking=no \
						-o UserKnownHostsFile=/dev/null \
						"root@${target_ip}:/tmp/batchhist-${iter}-${qps}.txt" \
						"batchhist-${iter}-${qps}.txt"
					fin=$?
					[ "$fin" -ne "0" ] && break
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
