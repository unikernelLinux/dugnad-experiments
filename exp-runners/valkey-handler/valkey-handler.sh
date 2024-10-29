#!/bin/bash

EXP_NAME="valkey-event-handler"

build() {
	pushd $1

	pushd valkey/
	if [ ! -d valkey ] ; then
		git clone https://github.com/unikernelLinux/valkey.git
	fi
	pushd valkey
	git checkout event-handler
	popd
	popd

	pushd linux
	git checkout event-api
	popd

	autoreconf -i
	./configure --with-program=valkey
	make app-clean kern-clean
	make -j`nproc`
	mv vmlinuz vmlinuz-handler

	pushd valkey/
	if [ ! -d valkey ] ; then
		git clone https://github.com/unikernelLinux/valkey.git
	fi
	pushd valkey
	git checkout valkey-ukl
	popd
	popd

	pushd linux
	git checkout ukl-full
	popd

	autoreconf -i
	./configure --with-program=valkey
	make app-clean kern-clean
	make -j`nproc`
	mv vmlinuz vmlinuz-ukl
	popd
}

run() {
	mkdir -p experiments/$EXP_NAME
	pushd experiments/$EXP_NAME

	for system in "handler" "ukl"
	do
		fin=1
		while [ "$fin" != "0" ]
		do
			LOG=$EXP_NAME-$system
			boot "$2" "$3" "$1/vmlinuz-$system" "$1/ukl-initrd.cpio.xz" "$EXP_NAME" "$4" "intel_idle.max_cstate=0 processor.max_cstate=0 clearcpuid=smap,smep mitigations=off root=/dev/ram0"
			# Run the benchmark
			timeout -k 130s 120s \
				taskset -c $CPU0 \
				memtier_benchmark -h $4 -n $REPS --hdr-file-prefix=$LOG --json-out-file=$LOG.json -c 1 -t 1 \
				--print-percentiles=10,50,90,95,99,99.9,99.99,100
			fin=$?

			cleanup "$2"

			# Give socat a few seconds to shut down before we boot again
			sleep 5
		done
	done
	popd
}

plot() {
	echo "plot valkey"
}

$(return >/dev/null 2>&1)

if [ "$?" -ne "0" ] ; then
	# not sourced, executed directly
	build $1
	run $1 $2 $3 $4
	plot
fi
