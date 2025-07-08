#!/bin/bash

EXP_NAME="event-tester"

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
			for iter in "1" "2" "3" "4" "5"
			do
				fin=1
				while [ "$fin" != "0" ]
				do
					LOG=$EXP_NAME-$system
					boot "$2" "$3" "$1/vmlinuz-$system" "$1/ukl-initrd.cpio.xz" "$EXP_NAME" "$4" "sfc.rss_cpus=20 intel_idle.max_cstate=0 processor.max_cstate=0 clearcpuid=smap,smep mitigations=off root=/dev/ram0" " \"-m ${size}\" " "1" '!! Server is ready. !!'

					# Wait until all the ephemeral ports are released before we start
					ports=$(netstat -an | grep ${4} | wc -l)
					while [ "${ports}" != "0" ]
					do
						sleep 5
						ports=$(netstat -an | grep ${4} | wc -l)
					done

					# Run the benchmark
					timeout -k 370s 360s \
						$1/$EXP_NAME/tcp_client -c 4 -t 300 -b 1 -T 40 -m ${size} \
						-o timers-${system}-${size}-${iter}.tsv -S perf-${system}-${size}-${iter}.tsv $4 $tsc_khz
					fin=$?

					sleep 10

					cleanup "$2"
				done
			done
		done
	done
	popd
}

plot() {
	script=`realpath ./exp-runners/event-tester/plot.py`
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
