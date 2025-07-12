#!/bin/bash

EXP_NAME="event-stress"

build() {
	pushd $1

	rm -f vmlinuz-ukl vmlinuz-upcall

	pushd linux
	git checkout ukl-full
	popd

	autoreconf -i
	./configure --with-program=event-tester
	make min-clean
	make -j`nproc`
	mv vmlinuz vmlinuz-ukl

	autoreconf -i
	./configure --with-program=event-tester --with-event-system=threads
	make min-clean
	make -j`nproc`
	mv vmlinuz vmlinuz-threads

	pushd linux
	git checkout event-api
	popd

	autoreconf -i
	./configure --with-program=event-tester --enable-libupcall --with-event-system=upcall
	make min-clean
	make -j`nproc`
	mv vmlinuz vmlinuz-upcall

	popd
}

run() {
	mkdir -p experiments/$EXP_NAME
	pushd experiments/$EXP_NAME

	tsc_mhz=$(journalctl -k | grep "tsc: Refined TSC clocksource calibration" | cut -d ' ' -f11)
	tsc_khz=$(bc <<< "$tsc_mhz * 1000" | cut -f1 -d '.')

	for system in "threads" "upcall" "ukl"
	do
		for size in "32" "64" "128" "256" "512" "1024" "2048" "4096" "8192" "16384" "32768"
		do
			for threads in "20" "30" "40" "50" "60"
			do
				for iter in "1" "2" "3" "4" "5"
				do
					fin=1
					while [ "$fin" != "0" ]
					do
						LOG=$EXP_NAME-$system
						boot "$2" "$3" "$1/vmlinuz-$system" "$1/ukl-initrd.cpio.xz" "$EXP_NAME" "$4" "sfc.rss_cpus=20 intel_idle.max_cstate=0 processor.max_cstate=0 clearcpuid=smap,smep mitigations=off root=/dev/ram0" " \"-m ${size}\" " "1" '!! Server is ready. !!'

						# Run the benchmark
						timeout -k 770s 760s \
							$1/event-tester/tcp_client -c 2 -t 100000 -b 100000 -T ${threads} -m ${size} \
							-o timers-${system}-${threads}-${size}-${iter}.tsv -S perf-${system}-${threads}-${size}-${iter}.tsv $4 $tsc_khz
						fin=$?

						sleep 10

						cleanup "$2"
					done
				done
			done
		done
	done
	popd
}

plot() {
	script=`realpath ./exp-runners/event-stress/plot.py`
        pushd experiments/$EXP_NAME
        $script
        popd

}

$(return >/dev/null 2>&1)

if [ "$?" -ne "0" ] ; then
	# not sourced, executed directly
	build $1
	run $1 $2 $3 $4
	plot
fi
