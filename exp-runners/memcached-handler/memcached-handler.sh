#!/bin/bash

EXP_NAME="memcached-event-handler"

build() {
	pushd $1
	pushd memcached
	if [ ! -d memcached ] ; then
		git clone https://github.com/unikernelLinux/memcached.git
	fi
	pushd memcached
	git checkout ukl
	popd
	popd

	pushd linux
	git checkout ukl-full
	popd

	autoreconf -i
	./configure --with-program=memcached
	make clean
	make -j `nproc`

	mv vmlinuz vmlinuz-ukl

	./configure --with-program=memcached --enable-shortcuts
	pushd memcached/memcached
	git checkout ukl-bp-sc
	popd
	make clean
	make -j`nproc`

	mv vmlinuz vmlinuz-ukl-sc
	popd

	#Still need to build event handler versions (base model and shortcut)
}

run() {
	mkdir -p experiments/$EXP_NAME
	pushd experiments/$EXP_NAME
	for SYS in "ukl" "ukl-bp-sc"
	do
		kern="$1/vmlinuz-$SYS"
		for ((j = 1 ; j < $RUNS ; j++))
		do
			LOG=$EXP_NAME-$SYS-$j
			boot "$2" "$3" "$kern" "$1/ukl-initrd.cpio.xz" "$EXP_NAME" "$4" "intel_idle.max_cstate=0 processor.max_cstate=0 clearcpuid=smap,smep mitigations=off root=/dev/ram0"
			timeout -k 90s 60s \
				memtier_benchmark -p 11211 -h $4 -P memcache_binary -n $REPS --hdr-file-prefix=$LOG --json-out-file=$LOG.json
		done
	done
}

plot() {
	echo "plot"
}

$(return >/dev/null 2>&1)

if [ "$?" -ne "0" ] ; then
        # not sourced, executed directly
        build $1
        run $1 $2 $3 $4
        plot
fi

