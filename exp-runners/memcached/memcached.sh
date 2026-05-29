#!/bin/bash

EXP_NAME="memcached"

# Mutilate workload parameters approximating Twitter cache trace characteristics:
#   - Zipfian theta 0.99: heavy key skew observed in Twitter cluster traces
#   - 10% sets: Twitter caches are read-dominated (~90% GETs)
#   - Key sizes 16-64 bytes, values 64-1024 bytes: approximates Twitter ETC
KEYSPACE=500000
ZIPFIAN_THETA=0.99
UPDATE_FRAC=0.1
KEYSIZE="uniform:16:64"
VALUESIZE="uniform:64:1024"
BENCH_TIME=60

# Sweep total server connections to expose head-of-line blocking.
# Each value must be a multiple of CLIENT_THREADS.
ITERS="1 2 3 4 5"

build() {
	local base=$1

	# ----------------------------------------------------------------
	# Kernel: configure with the memcached readiness wrapper as trigger.
	pushd $base
	autoreconf -i
	./configure \
		--with-app-trigger=/usr/bin/memcached \
		--with-program=memcached
	make clean
	make -j`nproc` vmlinuz
	make upcall-initrd.cpio.gz
	mv upcall-initrd.cpio.gz memcached-baseline-initrd.cpio.gz

	autoreconf -i
	./configure \
		--with-program=memcached \
		--enable-libupcall \
		--with-app-trigger=/usr/bin/memcached \
		--with-upcalls
	make init-clean
	make app-clean
	make upcall-initrd.cpio.gz
	mv upcall-initrd.cpio.gz memcached-upcall-initrd.cpio.gz
	popd

	# Mutilate load generator (runs on this machine, not the server).
	pushd exp-runners/$EXP_NAME
	if [ ! -d mutilate ]; then
		git clone https://github.com/unikernelLinux/mutilate.git
	fi
	pushd mutilate
	scons
	popd
	popd
}

run() {
	local base=$1
	local node=$2
	local tftp=$3
	local server_ip=$4

	# Query actual hardware properties of the baremetal node so we pass
	# correct thread and memory parameters to memcached.
	local node_json
	node_json=$(openstack --os-cloud esi baremetal node show "$node" -f json)
	local server_threads
	server_threads=$(echo "$node_json" | jq -r '.properties.cpus')
	local node_mem_mb
	node_mem_mb=$(echo "$node_json" | jq -r '.properties.memory_mb')
	# Give memcached 80% of system memory; the remainder covers the kernel
	# and initrd overhead while no other workloads are running.
	local server_mem=$(( node_mem_mb * 80 / 100 ))

	echo "Node $node: ${server_threads} CPUs, ${node_mem_mb} MB RAM -> memcached -t ${server_threads} -m ${server_mem}"

	mkdir -p experiments/$EXP_NAME
	pushd experiments/$EXP_NAME

	local mutilate=`realpath ../../exp-runners/$EXP_NAME/mutilate/mutilate`
	local kargs="bnx2x.num_queues=20 sfc.rss_cpus=20 intel_idle.max_cstate=0 processor.max_cstate=0 root=/dev/ram0"

	for system in "upcall" "baseline"; do
		local initrd="$base/memcached-${system}-initrd.cpio.gz"
		if [ "$system" == "baseline" ]; then
			local mc_args="'-u root -t 20 -m ${server_mem}'"
		else
			local mc_args="'-u root -m ${server_mem}'"
		fi
		for iter in $ITERS; do
			local fin=1
			while [ "$fin" != "0" ]; do
			boot "$node" "$tftp" "$base/vmlinuz" "$initrd" \
					"$EXP_NAME" "$server_ip" "$kargs" "$mc_args" \
					"1" '!! MEMCACHED READY !!'

			# Populate the keyspace before measuring.
				$mutilate -s $server_ip \
					-T 1 -c 1 \
					--keysize=$KEYSIZE --valuesize=$VALUESIZE \
					-r $KEYSPACE \
					--loadonly
				load_ret=$?

				if [ "$load_ret" -eq "0" ]; then
					timeout -k 150s 140s \
						$mutilate -s $server_ip \
						-T 32 -c 16 \
						-u $UPDATE_FRAC \
						--keysize=$KEYSIZE --valuesize=$VALUESIZE \
						-r $KEYSPACE \
						--time=$BENCH_TIME \
						-Q 100 \
						--save=mutilate-${system}-${iter}.stats \
						> mutilate-${system}-${iter}.out 2>&1
					fin=$?
				else
					fin=$load_ret
				fi

				sleep 5
				cleanup "$node"
			done
		done
	done

	popd
}

plot() {
	pushd experiments/$EXP_NAME
	python3 `realpath exp-runners/$EXP_NAME/plot.py`
	popd
}

$(return >/dev/null 2>&1)

if [ "$?" -ne "0" ]; then
	# not sourced, executed directly
	build $1
	run $1 $2 $3 $4
	plot
fi
