#!/bin/bash

EXP_NAME="event-stress"

build() {
	pushd $1

	rm -f vmlinuz
	rm -f upcall-initrd.cpio.gz epoll-initrd.cpio.gz iouring-initrd.cpio.gz
	make min-clean

	autoreconf -i
	./configure --with-program=event-tester --with-event-system=epoll
	make init-clean
	make app-clean
	make -j`nproc` vmlinuz
	make -j`nproc` initrd/perf
	make upcall-initrd.cpio.gz
	mv upcall-initrd.cpio.gz epoll-initrd.cpio.gz

	./configure --with-program=event-tester --with-event-system=iouring
	make init-clean
	make app-clean
	make -j`nproc` initrd/perf
	make upcall-initrd.cpio.gz
	mv upcall-initrd.cpio.gz iouring-initrd.cpio.gz

	./configure --with-program=event-tester --enable-libupcall --with-event-system=upcall
	make init-clean
	make app-clean
	make -j`nproc` initrd/perf
	make upcall-initrd.cpio.gz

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

	tsc_mhz=$(journalctl -k | grep "tsc: Refined TSC clocksource calibration" | cut -d ' ' -f11)
	tsc_khz=$(bc <<< "$tsc_mhz * 1000" | cut -f1 -d '.')
	wait_list=""

	for system in "epoll" "iouring" "upcall"
	do
		for size in "32" "1024" "2048" "4096" "32768"
		do
			for clients in "1" "2" "3"
			do
				for iter in "1" "2" "3" "4" "5"
				do
					fin=1
					while [ "$fin" != "0" ]
					do
						LOG=$EXP_NAME-$system
						boot "$2" "$3" "$1/vmlinuz" "$1/${system}-initrd.cpio.gz" "$EXP_NAME" "$4" "bnx2x.num_queues=20 sfc.rss_cpus=20 intel_idle.max_cstate=0 processor.max_cstate=0 root=/dev/ram0" "'-m ${size}'" "1" '!! Server is ready. !!'

						# Wait for any backgrounded processes
						# On our first run this is a noop.
						if [ "$wait_list" != "" ]; then
							wait $wait_list
							wait_list=""
						fi

						rm -f timers-*.tsv

						# Run the benchmark
						timeout -k 770s 760s \
							$1/event-tester/tcp_client -c ${clients} -t 100000 -b 100000 -T 1 -m ${size} \
							-o timers-${system}-${clients}-${size}-${iter}.tsv -S perf-${system}-${clients}-${size}-${iter}.tsv $4 $tsc_khz
						fin=$?

						./result_preprocessor timers-${system}-${clients}-${size}-${iter}.tsv 1 ${clients} 100000 &
						wait_list="$!"

						sleep 10

						cleanup "$2"
					done
				done
			done

			for threads in "1" "2" "4" "8" "16" "32" "64"
			do
				for iter in "1" "2" "3" "4" "5"
				do
					fin=1
					while [ "$fin" != "0" ]
					do
						LOG=$EXP_NAME-$system
						boot "$2" "$3" "$1/vmlinuz" "$1/${system}-initrd.cpio.gz" "$EXP_NAME" "$4" "bnx2x.num_queues=20 sfc.rss_cpus=20 intel_idle.max_cstate=0 processor.max_cstate=0 root=/dev/ram0" "'-m ${size}'" "1" '!! Server is ready. !!'

						# Wait for any backgrounded processes
						# On our first run this is a noop.
						if [ "$wait_list" != "" ]; then
							wait $wait_list
							wait_list=""
						fi

						rm -f timers-*.tsv
						clients=$((4*${threads}))

						# Run the benchmark
						timeout -k 970s 960s \
							$1/event-tester/tcp_client -c 4 -t 100000 -b 100000 -T ${threads} -m ${size} \
							-o timers-${system}-${clients}-${size}-${iter}.tsv -S perf-${system}-${clients}-${size}-${iter}.tsv $4 $tsc_khz
						fin=$?

						./result_preprocessor timers-${system}-${clients}-${size}-${iter}.tsv $threads 4 100000 &
						wait_list="$!"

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
	echo "32 1024 2048 4096 32768" | xargs --max-procs=9 -n 1 $script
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
