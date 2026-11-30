#!/bin/bash

EXP_NAME="memcached-sched-sweep"

# Fair (uninstrumented) bump comparison + TCP-counter snapshots.
#
# Prior instrumented runs showed every upcall worker-loop segment (recv, send,
# channel dwell, wake) is µs at p99 and flat across load -- so the ~ms p99 bump
# is NOT in upcall's event path. But the in-module histograms run only on the
# upcall side, biasing the comparison (extra per-request ktime at -d 64 shifts
# upcall's saturation left). This run removes that: wakelat stays OFF (mode 0)
# so the upcall-vs-baseline p99 is fair, and instead we snapshot system-wide
# TCP counters (net-snap.sh) before/after each level on BOTH systems. If
# RetransSegs / timeouts / OFO / backlog-drops rise specifically in the
# crossover band, the bump is an interaction with TCP's send/receive dynamics
# (not the upcall call path). -d 64 matches exp-runners/memcached where the
# bump reproduces.
KEYSPACE=500000
UPDATE_FRAC=0.2
KEYSIZE="fb_key"
VALUESIZE="fb_value"

QPS_LEVELS=(900000 1000000 1100000 1200000 1300000 1400000 1500000)
BENCH_TIME=20
BENCH_TIMEOUT=$((BENCH_TIME + 120))

# TOTAL_AGENT_THREADS is sized to the QPS this experiment actually needs
# (max QPS_LEVELS=1.5M), not to the recruited hardware's raw core count:
# each agent thread opens DRIVER_CONNS connections, and at ~9470 qps/
# closed-loop-connection (measured on this hardware, see memcached.sh),
# the theoretical minimum is (1.5M/9470/8) ~= 20 threads; 25 gives a
# round number with ~18% headroom. Split evenly across however many
# agents are actually recruited via even_split() (common/inventory.sh) --
# using each node's full driver_threads() instead massively
# over-provisions connections on an FC830 (176 threads from a single
# agent alone).
TOTAL_AGENT_THREADS=50
DRIVER_CONNS=4
DRIVER_BUILD="build/$EXP_NAME/driver"

TARGET_KARGS="bnx2x.num_queues=20 sfc.rss_cpus=20 intel_idle.max_cstate=0 processor.max_cstate=0 numa_balancing=disable"
DRIVER_KARGS="bnx2x.num_queues=20 sfc.rss_cpus=20"

build() {
	local base=$1

	rm -Rf $DRIVER_BUILD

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
		echo "Kernel build failed: missing output files" >&2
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

_pty_send() {
	local console=$1 log=$2 cmd=$3 marker=$4 timeout=${5:-120}
	printf '%s\necho %s_$?\n' "$cmd" "$marker" > "$console"
	timeout -f "$timeout" bash -c "(tail -F --lines=0 '$log' &) | grep -q '${marker}_0'"
}

# -d 64 matches exp-runners/memcached (where the bump reproduces). Discrete -q
# per level (not --scan) so each level's TCP-counter deltas map to one rate.
bench() {
	local mssh=$1 tip=$2 qps=$3 stats=$4 out=$5
	timeout "$BENCH_TIMEOUT" $mssh "ulimit -n 65536; mutilate --binary -s $tip -D 32 -d 64 -C $DRIVER_CONNS $BENCH_EXTRA $MEASURE_QPS_FLAG -u $UPDATE_FRAC -i fb_ia --keysize=$KEYSIZE --valuesize=$VALUESIZE -r $KEYSPACE --time=$BENCH_TIME -q $qps --save=$stats > $out 2>&1"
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

	echo "Target $node_target: ${server_threads} CPUs, ${node_mem_mb} MB RAM"

	local target_ssh="sshpass -p root ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@${target_ip}"
	local scp_opts="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
	local snap_script
	snap_script=$(realpath exp-runners/$EXP_NAME/net-snap.sh)

	mkdir -p experiments/$EXP_NAME
	pushd experiments/$EXP_NAME

	local target_console="console-$node_target"
	local target_log="boot-$node_target.log"
	local master_ip="${driver_ips[0]}"
	local ssh="sshpass -p root ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@${master_ip}"

	BENCH_EXTRA=""
	MEASURE_QPS_FLAG=""
	for ((i = 1; i < num_drivers; i++)); do
		sshpass -p root ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@${driver_ips[$i]} \
			"ulimit -n 65536; nohup mutilate --binary -T ${agent_thread_shares[$((i - 1))]} -c $DRIVER_CONNS -A < /dev/null > /tmp/mutilate-agent.log 2>&1 &"
		BENCH_EXTRA+=" -a ${driver_ips[$i]}"
	done
	[ -n "$BENCH_EXTRA" ] && BENCH_EXTRA="$BENCH_EXTRA --noload"
	[ -n "$BENCH_EXTRA" ] && MEASURE_QPS_FLAG="-Q 1000"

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
			if ! boot "$node_target" "$tftp" "$kernel_build_dir/vmlinuz" "$initrd" \
				"$EXP_NAME" "$TARGET_KARGS" "1"; then
				echo "$(date -u +%FT%TZ) node=$node_target boot_log=boot-${node_target}.log" >> failed-nodes.log
				echo "FATAL: $node_target failed to reboot for system=$system, aborting." >&2
				for i in "${!node_drivers[@]}"; do cleanup "${node_drivers[$i]}"; done
				popd
				exit 1
			fi

			# Queue and IRQ setup; must follow any change to the online CPUs.
			_pty_send "$target_console" "$target_log" \
				"/exp/net-affinity.sh" "NETAFF_${system}" 60 &&
			_pty_send "$target_console" "$target_log" "echo $mc_conns > /proc/sys/net/core/somaxconn" "SOMAXCONN_${system}" 10
			local mc_ret=$?

			# ulimit -n first: without it memcached raises its own open-files
		# rlimit to exactly -c with no margin for its listening socket/
		# stdio/internal pipes, so it runs out of real fds and rejects
		# connections (ERROR Too many open connections) slightly short of
		# the nominal -c cap.
		[ "$mc_ret" -eq "0" ] && _pty_send "$target_console" "$target_log" "ulimit -n 65536; memcached $mc_args &" "MC_${system}" 30
			mc_ret=$?

			if [ "$mc_ret" -ne "0" ]; then
				fin=$mc_ret
			else
				sshpass -p root scp $scp_opts "$snap_script" "root@${target_ip}:/tmp/net-snap.sh"

				$ssh "ulimit -n 65536; mutilate --binary -s $target_ip -T $(driver_threads "${node_drivers[0]}") -c 1 -d 64 --keysize=$KEYSIZE --valuesize=$VALUESIZE -r $KEYSPACE --loadonly"
				local load_ret=$?

				if [ "$load_ret" -eq "0" ]; then
					fin=0
					for qps in "${QPS_LEVELS[@]}"; do
						$target_ssh "bash /tmp/net-snap.sh > /tmp/net-${system}-${qps}-pre.txt"
						bench "$ssh" "$target_ip" "$qps" \
							"/tmp/mutilate-${system}-${qps}.stats" \
							"/tmp/mutilate-${system}-${qps}.out"
						fin=$?
						$target_ssh "bash /tmp/net-snap.sh > /tmp/net-${system}-${qps}-post.txt"
						[ "$fin" -ne "0" ] && break
					done
				else
					fin=$load_ret
				fi
			fi

			if [ "$fin" -eq "0" ]; then
				for qps in "${QPS_LEVELS[@]}"; do
					sshpass -p root scp $scp_opts "root@${master_ip}:/tmp/mutilate-${system}-${qps}.out" "mutilate-${system}-${qps}.out"
					fin=$?; [ "$fin" -ne "0" ] && break
					sshpass -p root scp $scp_opts "root@${master_ip}:/tmp/mutilate-${system}-${qps}.stats" "mutilate-${system}-${qps}.stats"
					fin=$?; [ "$fin" -ne "0" ] && break
					for tag in pre post; do
						sshpass -p root scp $scp_opts "root@${target_ip}:/tmp/net-${system}-${qps}-${tag}.txt" "net-${system}-${qps}-${tag}.txt"
						fin=$?; [ "$fin" -ne "0" ] && break
					done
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
