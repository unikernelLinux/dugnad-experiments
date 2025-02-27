#!/bin/bash

EXP_NAME="virtual-function-test"

build() {
	pushd $1

	pushd linux
	git checkout task-ring
	popd
	
	make app-clean kern-clean
	make -j `nproc`
	mv vmlinuz vmlinuz-virt
	popd
}

run() {
	boot "$2" "$3" "$1/vmlinuz-virt" "$1/ukl-initrd.cpio.xz" "$EXP_NAME" "$4" "intel_idle.max_cstate=0 processor.max_cstate=0 clearcpuid=smap,smep mitigations=off root=/dev/ram0"
}

$(return >/dev/null 2>&1)

if [ "$?" -ne "0" ] ; then
        # not sourced, executed directly
        build $1
        run $1 $2 $3 $4
fi

