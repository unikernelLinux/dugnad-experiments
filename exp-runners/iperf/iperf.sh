#!/bin/bash

EXP_NAME="iperf"

build() {
	pushd $1

	rm -f vmlinuz
	rm -f upcall-initrd.cpio.gz
	make min-clean

	./configure --with-program=iperf --with-app-trigger=/usr/bin/iperf
	make -j`nproc`

	popd
}

run() {
	mkdir -p experiments/$EXP_NAME
	pushd experiments/$EXP_NAME
	cp $1/iperf/iperf .

	LOG=$EXP_NAME-$system
	boot "$2" "$3" "$1/vmlinuz" "$1/upcall-initrd.cpio.gz" "$EXP_NAME" "$4" "bnx2x.num_queues=20 sfc.rss_cpus=20 intel_idle.max_cstate=0 processor.max_cstate=0 root=/dev/ram0" " \"-s -p 12345 -1 >/tmp/iperf_srv.log 2>&1\" " "1" 

	sleep 5

	# Run the benchmark
	./iperf -c $4 -p 12345 -l 128K -P 128 >iperf_clt.log 2>&1
	fin=$?

	sleep 10

	sshpass "root" scp -o IgnoreUnknown root@${4}:/tmp/iperf_srv.log .

	cleanup "$2"
	popd
}

plot() {
	script=`realpath ./exp-runners/iperf/plot.py`
        pushd experiments/$EXP_NAME
	#$script
        popd

}

$(return >/dev/null 2>&1)

if [ "$?" -ne "0" ] ; then
	# not sourced, executed directly
	build $1
	run $1 $2 $3 $4
	plot
fi
