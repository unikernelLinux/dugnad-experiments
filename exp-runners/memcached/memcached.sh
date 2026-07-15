#!/bin/bash

EXP_NAME="memcached"

# Mutilate workload parameters approximating Twitter cache trace characteristics:
#   - Zipfian theta 0.99: heavy key skew observed in Twitter cluster traces
#   - 10% sets: Twitter caches are read-dominated (~90% GETs)
#   - Key sizes 16-64 bytes, values 64-1024 bytes: approximates Twitter ETC
KEYSPACE=500000
ZIPFIAN_THETA=0.99
UPDATE_FRAC=0.2
KEYSIZE="64"
VALUESIZE="uniform:8192"
BENCH_TIME=180

ITERS="1 2 3 4 5"

# Where common/driver/build.sh places its output (relative to repo root).
DRIVER_BUILD="build/driver"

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
	scons
	popd
	popd

	# Stage client binaries for the driver initramfs, then build it.
	mkdir -p $DRIVER_BUILD/app
	cp exp-runners/$EXP_NAME/mutilate/mutilate $DRIVER_BUILD/app/
	common/driver/build.sh $DRIVER_BUILD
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

	local kargs="bnx2x.num_queues=20 sfc.rss_cpus=20 intel_idle.max_cstate=0 processor.max_cstate=0 file-max=16384"
	local driver_kargs="bnx2x.num_queues=20 sfc.rss_cpus=20 file-max=16384"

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

		for iter in $ITERS; do
			local fin=1
			while [ "$fin" != "0" ]; do
				boot "$node_target" "$tftp" "$base/vmlinuz" "$initrd" \
					"$EXP_NAME" "$target_ip" "$kargs" "1"

				# Start memcached on the target via PTY.
				_pty_send "$target_console" "$target_log" \
					"memcached $mc_args &" \
					"MC_${system}_${iter}" \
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

					local ssh="sshpass -p root ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@${driver_ip}"

					# Populate keyspace and benchmark from driver via SSH (SOL drops chars).
					$ssh "mutilate -s $target_ip -T 32 -c 1 -d 64 --keysize=$KEYSIZE --valuesize=$VALUESIZE -r $KEYSPACE --loadonly"
					local load_ret=$?

					if [ "$load_ret" -eq "0" ]; then
						$ssh "mutilate -s $target_ip -T 64 -c 16 -u $UPDATE_FRAC --keysize=$KEYSIZE --valuesize=$VALUESIZE -r $KEYSPACE --time=$BENCH_TIME -Q 100 --save=/tmp/mutilate-${system}-${iter}.stats > /tmp/mutilate-${system}-${iter}.out 2>&1"
						fin=$?
					else
						fin=$load_ret
					fi
				fi

				if [ "$fin" -eq "0" ]; then
					sshpass -p root scp \
						-o StrictHostKeyChecking=no \
						-o UserKnownHostsFile=/dev/null \
						"root@${driver_ip}:/tmp/mutilate-${system}-${iter}.stats" \
						"mutilate-${system}-${iter}.stats"
					fin=$?
				fi
				if [ "$fin" -eq "0" ]; then
					sshpass -p root scp \
						-o StrictHostKeyChecking=no \
						-o UserKnownHostsFile=/dev/null \
						"root@${driver_ip}:/tmp/mutilate-${system}-${iter}.out" \
						"mutilate-${system}-${iter}.out"
					fin=$?
				fi

				sleep 5
				cleanup "$node_target"
			done
		done
	done

	cleanup "$node_driver"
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
