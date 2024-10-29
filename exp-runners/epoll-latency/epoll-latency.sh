#!/bin/bash

EXP_NAME="epoll-latency"

build() {
	pushd $1

	pushd redis/
	if [ ! -d redis ] ; then
		git clone https://github.com/unikernelLinux/redis.git
	fi
	pushd redis
	git checkout redis-event-latency
	popd
	popd

	pushd linux
	git checkout event-latency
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
	fin=1
	while [ "$fin" != "0" ] ; do
		boot "$2" "$3" "$1/vmlinuz" "$1/ukl-initrd.cpio.xz" "$EXP_NAME" "$4" "intel_idle.max_cstate=0 processor.max_cstate=0 clearcpuid=smap,smep mitigations=off root=/dev/ram0"
		timeout -k 330s 300s \
			taskset -c $CPU0 \
			redis-benchmark -h $4 -n 1000000 -P 1 -t set -c 1
		fin=$?
	done
	sshpass -p "root" scp root@$4:/redis-event-log.txt .
	cleanup "$2"
	popd
}

plot() {
	script=`realpath ./exp-runners/epoll-latency/plot.py`
	pushd experiments/$EXP_NAME
	$script ./redis-event-log.txt
	popd
}

$(return >/dev/null 2>&1)

if [ "$?" -ne "0" ] ; then
	# not sourced, executed directly
	build $1
	run $1 $2 $3 $4
	plot
fi
