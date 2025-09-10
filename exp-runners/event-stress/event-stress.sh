#!/bin/bash

EXP_NAME="event-stress"

build() {
	pushd $1

	rm -f vmlinuz
	rm -f upcall-initrd.cpio.xz epoll-initrd.cpio.xz threads-initrd.cpio.xz iouring-initrd.cpio.xz

	autoreconf -i
	./configure --with-program=event-tester --with-event-system=epoll
	make min-clean
	make -j`nproc`
	mv upcall-initrd.cpio.xz epoll-initrd.cpio.xz

	./configure --with-program=event-tester --with-event-system=threads
	make min-clean
	make -j`nproc`
	mv upcall-initrd.cpio.xz threads-initrd.cpio.xz

	./configure --with-program=event-tester --with-event-system=iouring
	make min-clean
	make -j`nproc`
	mv upcall-initrd.cpio.xz iouring-initrd.cpio.xz

	./configure --with-program=event-tester --enable-libupcall --with-event-system=upcall
	make min-clean
	make -j`nproc`

	popd

	# Build the data preprocessing tool we need to handle the huge TSV files this will generate
	pushd exp-runners/$EXP_NAME
	rm -f result_preprocessor
	gcc -g -o result_preprocessor -Wall -Werror result_preprocessor.c
	popd
}

run() {
	mkdir -p experiments/$EXP_NAME
	cp exp-runners/$EXP_NAME/result_preprocessor experiments/$EXP_NAME/
	pushd experiments/$EXP_NAME

	DATE=$(date -I)
	CONTAINER="${EXP_NAME}-${DATE}"

	openstack --os-cloud nerc container show $CONTAINER
	if [ "$?" != "0" ] ; then
		openstack --os-cloud nerc container create $CONTAINER
		if [ "$?" != "0" ] ; then
			echo "Failed to create object store container, aborting run"
			exit 1
		fi
	fi

	tsc_mhz=$(journalctl -k | grep "tsc: Refined TSC clocksource calibration" | cut -d ' ' -f11)
	tsc_khz=$(bc <<< "$tsc_mhz * 1000" | cut -f1 -d '.')
	wait_list=""

	for system in "upcall" "epoll" "iouring" "threads"
	do
		for size in "32" "64" "128" "256" "512" "1024" "2048" "4096" "8192" "16384" "32768"
		do
			for threads in "1" "10" "20" "30" "40" "50" "60" "70"
			do
				for iter in "1" "2" "3" "4" "5"
				do
					fin=1
					while [ "$fin" != "0" ]
					do
						LOG=$EXP_NAME-$system
						boot "$2" "$3" "$1/vmlinuz" "$1/${system}-initrd.cpio.xz" "$EXP_NAME" "$4" "sfc.rss_cpus=20 intel_idle.max_cstate=0 processor.max_cstate=0 root=/dev/ram0" " \"-m ${size}\" " "1" '!! Server is ready. !!'

						# Wait for any backgrounded uploads to finish as the network traffic could interfere with the results.
						# On our first run this is a noop.
						if [ "$wait_list" != "" ]; then
							wait $wait_list
							wait_list=""
						fi

						rm -f timers-*.tsv

						# Run the benchmark
						timeout -k 770s 760s \
							$1/event-tester/tcp_client -c 2 -t 100000 -b 100000 -T ${threads} -m ${size} \
							-o timers-${system}-${threads}-${size}-${iter}.tsv -S perf-${system}-${threads}-${size}-${iter}.tsv $4 $tsc_khz
						fin=$?

						openstack --os-cloud nerc object create $CONTAINER timers-${system}-${threads}-${size}-${iter}.tsv &
						wait_list="$!"
						openstack --os-cloud nerc object create $CONTAINER perf-${system}-${threads}-${size}-${iter}.tsv &
						wait_list="$wait_list $!"
						./result_preprocessor timers-${system}-${threads}-${size}-${iter}.tsv $threads 2 100000 &
						wait_list="$wait_list $!"

						sleep 10

						cleanup "$2"
					done
				done
			done
		done
	done
	if [ "$wait_list" != "" ]; then
		wait $wait_list
		wait_list=""
	fi
	rm -f timers-*.tsv
	popd
}

plot() {
	script=`realpath ./exp-runners/event-stress/plot.py`
	perf=`realpath ./exp-runners/event-stress/perf.py`
        pushd experiments/$EXP_NAME
	echo "32 64 128 256 516 1024 2048 4096 8192 16384 32768" | xargs --max-procs=9 -n 1 $script
	$perf
        popd

}

$(return >/dev/null 2>&1)

if [ "$?" -ne "0" ] ; then
	# not sourced, executed directly
	build $1
	run $1 $2 $3 $4
	plot
fi
