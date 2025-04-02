#!/bin/bash

EXP_NAME="event-tester"

build() {
	pushd $1

	#pushd linux
	#git checkout event-api
	#popd

	#autoreconf -i
	#./configure --with-program=event-tester --enable-libupcall
	#make min-clean
	#make -j`nproc`
	#mv vmlinuz vmlinuz-handler

	pushd linux
	git checkout ukl-full
	popd

	autoreconf -i
	./configure --with-program=event-tester
	make min-clean
	make -j`nproc`
	mv vmlinuz vmlinuz-ukl
	popd
}

run() {
	mkdir -p experiments/$EXP_NAME
	pushd experiments/$EXP_NAME

	tsc_mhz=$(journalctl -k | grep "tsc: Refined TSC clocksource calibration" | cut -d ' ' -f11)
	tsc_khz=$(bc <<< "$tsc_mhz * 1000" | cut -f1 -d '.')

	for system in "ukl"
	do
		fin=1
		while [ "$fin" != "0" ]
		do
			LOG=$EXP_NAME-$system
			boot "$2" "$3" "$1/vmlinuz-$system" "$1/ukl-initrd.cpio.xz" "$EXP_NAME" "$4" "intel_idle.max_cstate=0 processor.max_cstate=0 clearcpuid=smap,smep mitigations=off root=/dev/ram0" "1"
			# Run the benchmark
			timeout -k 370s 360s \
				$1/$EXP_NAME/tcp_client -c 4 -t 2000 -b 10 -T 40 -o ukl-std.tsv $4 $tsc_khz
			fin=$?

			sleep 10

			cleanup "$2"

			# Give socat a few seconds to shut down before we boot again
			sleep 5
		done
	done
	popd
}

plot() {
	echo "plot event-tester"
}

$(return >/dev/null 2>&1)

if [ "$?" -ne "0" ] ; then
	# not sourced, executed directly
	build $1
	run $1 $2 $3 $4
	plot
fi
