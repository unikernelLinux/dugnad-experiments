#!/bin/bash

EXP_NAME="redis-event-handler"

build() {
	pushd $1

	pushd redis/
	if [ ! -d redis ] ; then
		git clone https://github.com/unikernelLinux/redis.git
	fi
	pushd redis
	git checkout event-handler
	popd
	popd

	pushd linux
	git checkout event-api
	popd

	autoreconf -i
	./configure --with-program=redis
	make clean
	make -j`nproc`
	popd
}

run() {
	mkdir -p experiments/$EXP_NAME
	pushd experiments/$EXP_NAME

	for ((j = 1 ; j < $RUNS ; j++))
	do
		LOG=$EXP_NAME-$j
		boot "$2" "$3" "$1/vmlinuz" "$1/ukl-initrd.cpio.xz" "$EXP_NAME" "$4" "intel_idle.max_cstate=0 processor.max_cstate=0 clearcpuid=smap,smep mitigations=off root=/dev/ram0"
		# Run the benchmark
		timeout -k 90s 60s \
			taskset -c $CPU0 \
			memtier_benchmark -h $4 -n $REPS --hdr-file-prefix=$LOG --json-out-file=$LOG.json -c 1 -t 1

		cleanup

		# Give socat a few seconds to shut down before we boot again
		sleep 5
	done
	popd
}

plot() {
	echo "plot redis"
}

$(return >/dev/null 2>&1)

if [ "$?" -ne "0" ] ; then
	# not sourced, executed directly
	build $1
	run $1 $2 $3 $4
	plot
fi
