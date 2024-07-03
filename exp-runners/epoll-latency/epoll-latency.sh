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
	boot "$2" "$3" "$1/vmlinuz" "$1/ukl-initrd.cpio.xz" "$EXP_NAME" "intel_idle.max_cstate=0 processor.max_cstate=0 nowatchdog clearcpuid=smap,smep mitigations=off ip=$4:::255.255.255.0::eth0:none root=/dev/ram0"
	redis-benchmark -h $4 -n 100000 -P 1 -t set -c 1
	sshpass -p "root" scp root@$4:/redis-event-log.txt .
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
