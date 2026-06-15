#!/bin/bash

EXP_NAME="memcached-perf"

# Mutilate workload parameters approximating Twitter cache trace characteristics:
#   - Zipfian theta 0.99: heavy key skew observed in Twitter cluster traces
#   - 10% sets: Twitter caches are read-dominated (~90% GETs)
#   - Key sizes 16-64 bytes, values 64-1024 bytes: approximates Twitter ETC
KEYSPACE=500000
ZIPFIAN_THETA=0.99
UPDATE_FRAC=0.1
KEYSIZE="64"
VALUESIZE="uniform:4096"
BENCH_TIME=60

# Where common/driver/build.sh places its output (relative to repo root).
DRIVER_BUILD="build/driver"

build() {
	local base=$1
	local exp_root
	exp_root=$(pwd)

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
	popd
	popd
	make clean
	make -j$(nproc) vmlinuz
	make upcall-initrd.cpio.gz
	mv upcall-initrd.cpio.gz memcached-baseline-initrd.cpio.gz
	mkdir -p "$exp_root/build/symfs-baseline/usr/bin"
	cp initrd/app/memcached "$exp_root/build/symfs-baseline/usr/bin/memcached"

	autoreconf -i
	./configure \
		--with-program=memcached \
		--enable-libupcall
	pushd memcached/memcached
	git checkout upcalls
	rm -f memcached *.o
	popd
	make init-clean
	make app-clean
	make upcall-initrd.cpio.gz
	mv upcall-initrd.cpio.gz memcached-upcall-initrd.cpio.gz
	mkdir -p "$exp_root/build/symfs-upcall/usr/bin"
	cp initrd/app/memcached "$exp_root/build/symfs-upcall/usr/bin/memcached"
	popd

	# Build mutilate — the binary is picked up by the driver initramfs build below.
	pushd exp-runners/$EXP_NAME
	if [ ! -d mutilate ]; then
		git clone https://github.com/unikernelLinux/mutilate.git
	fi
	pushd mutilate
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

	# Stash the vmlinux so plot() can resolve kernel symbols when running perf script.
	cp $base/linux/vmlinux build/vmlinux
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

run() {
	local base=$1
	local node_target=$2
	local tftp=$3
	local target_ip=$4
	local node_driver=$5
	local driver_ip=$6

	# Query actual hardware properties of the target node.
	local node_json
	node_json=$(openstack --os-cloud esi baremetal node show "$node_target" -f json)
	local server_threads
	server_threads=$(echo "$node_json" | jq -r '.properties.cpus')
	server_threads=$(( server_threads / 2 ))
	local node_mem_mb
	node_mem_mb=$(echo "$node_json" | jq -r '.properties.memory_mb')
	local server_mem=$(( node_mem_mb * 80 / 100 ))

	echo "Target $node_target: ${server_threads} CPUs, ${node_mem_mb} MB RAM" \
	     "-> memcached -t ${server_threads} -m ${server_mem}"

	local driver_kernel driver_initrd
	driver_kernel=$(realpath $DRIVER_BUILD/driver-vmlinuz)
	driver_initrd=$(realpath $DRIVER_BUILD/driver-initrd.cpio.gz)

	local kargs="bnx2x.num_queues=20 sfc.rss_cpus=20 intel_idle.max_cstate=0 processor.max_cstate=0"
	local driver_kargs="bnx2x.num_queues=20 sfc.rss_cpus=20"

	local ssh="sshpass -p root ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@${driver_ip}"
	local target_ssh="sshpass -p root ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@${target_ip}"

	mkdir -p experiments/$EXP_NAME
	pushd experiments/$EXP_NAME

	# Boot the driver in the background so it can come up in parallel with
	# the first target boot.  We wait for it only before the first mutilate run.
	boot "$node_driver" "$tftp" "$driver_kernel" "$driver_initrd" \
		"${EXP_NAME}-driver" "$driver_ip" "$driver_kargs" "" "DRIVER READY" &
	local driver_boot_pid=$!

	# Wait until the driver boot has created the shared yar instance before the
	# target boot loop starts, so both consoles end up in the same yar process.
	until [ -f yar.pid ] && kill -0 $(cat yar.pid) 2>/dev/null; do sleep 0.5; done

	local driver_console="console-$node_driver"
	local driver_log="boot-$node_driver.log"
	local target_console="console-$node_target"
	local target_log="boot-$node_target.log"

	for system in "upcall" "baseline"; do
		local initrd="$base/memcached-${system}-initrd.cpio.gz"
		if [ "$system" == "baseline" ]; then
			local mc_args="-u root -t ${server_threads} -m ${server_mem}"
		else
			local mc_args="-u root -m ${server_mem}"
		fi

		local fin=1
		while [ "$fin" != "0" ]; do
			boot "$node_target" "$tftp" "$base/vmlinuz" "$initrd" \
				"$EXP_NAME" "$target_ip" "$kargs" "1"

			# Start memcached on the target via PTY.
			_pty_send "$target_console" "$target_log" \
				"memcached $mc_args &" \
				"MC_${system}" \
				30
			local mc_ret=$?

			if [ "$mc_ret" -ne "0" ]; then
				fin=$mc_ret
			else
				# On the first iteration, ensure the driver boot has completed.
				if [ -n "$driver_boot_pid" ]; then
					wait "$driver_boot_pid" || true
					driver_boot_pid=""
				fi

				# Populate keyspace from driver via SSH (SOL drops chars).
				$ssh "mutilate -s $target_ip -T 32 -c 1 -d 64 --keysize=$KEYSIZE --valuesize=$VALUESIZE -r $KEYSPACE --loadonly"
				local load_ret=$?

				if [ "$load_ret" -eq "0" ]; then
					# Start perf record on the target for the duration of the benchmark.
					# --call-graph dwarf captures full stacks without requiring frame pointers.
					$target_ssh "perf record -F 99 --call-graph dwarf -p \$(pgrep memcached) -o /tmp/perf-${system}.data" &
					local perf_ssh_pid=$!
					sleep 2

					$ssh "mutilate -s $target_ip -T 32 -c 16 -u $UPDATE_FRAC --keysize=$KEYSIZE --valuesize=$VALUESIZE -r $KEYSPACE --time=$BENCH_TIME -Q 100 --save=/tmp/mutilate-${system}.stats > /tmp/mutilate-${system}.out 2>&1"
					fin=$?

					# Signal perf to stop and finalize the output file.
					$target_ssh "pkill -INT perf" || true
					wait $perf_ssh_pid 2>/dev/null || true
					sleep 3
				else
					fin=$load_ret
				fi
			fi

			if [ "$fin" -eq "0" ]; then
				sshpass -p root scp \
					-o StrictHostKeyChecking=no \
					-o UserKnownHostsFile=/dev/null \
					"root@${target_ip}:/tmp/perf-${system}.data" \
					"perf-${system}.data"
			fi
			if [ "$fin" -eq "0" ]; then
				sshpass -p root scp \
					-o StrictHostKeyChecking=no \
					-o UserKnownHostsFile=/dev/null \
					"root@${driver_ip}:/tmp/mutilate-${system}.stats" \
					"mutilate-${system}.stats"
				fin=$?
			fi
			if [ "$fin" -eq "0" ]; then
				sshpass -p root scp \
					-o StrictHostKeyChecking=no \
					-o UserKnownHostsFile=/dev/null \
					"root@${driver_ip}:/tmp/mutilate-${system}.out" \
					"mutilate-${system}.out"
				fin=$?
			fi

			sleep 5
			cleanup "$node_target"
		done
	done

	cleanup "$node_driver"
	rm -f yar.pid
	popd
}

plot() {
	# Locate or fetch the FlameGraph scripts.
	local flamegraph_dir
	for candidate in ~/FlameGraph /usr/share/flamegraph; do
		if [ -x "${candidate}/flamegraph.pl" ]; then
			flamegraph_dir="$candidate"
			break
		fi
	done
	if [ -z "$flamegraph_dir" ]; then
		git clone --depth 1 https://github.com/brendangregg/FlameGraph ~/FlameGraph
		flamegraph_dir=~/FlameGraph
	fi

	local vmlinux
	vmlinux=$(realpath build/vmlinux)

	pushd experiments/$EXP_NAME

	for system in "upcall" "baseline"; do
		if [ ! -f "perf-${system}.data" ]; then
			echo "WARNING: perf-${system}.data not found, skipping" >&2
			continue
		fi
		local symfs
		symfs=$(realpath "../build/symfs-${system}")
		perf script -i "perf-${system}.data" --vmlinux "$vmlinux" --symfs "$symfs" | \
			"${flamegraph_dir}/stackcollapse-perf.pl" | \
			"${flamegraph_dir}/flamegraph.pl" \
				--title "memcached ${system}" \
				--width 1600 \
				> "flamegraph-${system}.svg"
		echo "wrote flamegraph-${system}.svg"
	done

	popd
}

$(return >/dev/null 2>&1)

if [ "$?" -ne "0" ]; then
	build $1
	run $1 $2 $3 $4 $5 $6
	plot
fi
