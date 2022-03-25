#!/bin/bash

if [[ $# -eq 0 ]] ; then
    echo 'No arguments'
    echo 'usage: ./build_ukl.sh workload_dir'
    exit 1
fi

if [ $# -gt 1 ]; then
    echo 'More arguments than expected'
    echo 'usage: ./build_ukl.sh workload_dir'
    exit 1
fi

if [ -d "$1" ]
then
    echo "$1 directory  exists!"
else
    echo "$1 directory not found!"
    exit 1
fi

sleep 2

# deleting old files
rm -rf linux/vmlinux
rm -rf log_build

# building glibc
#make glibc-build |& tee -a log_build

# build gcc
#make gcc-build-cpp |& tee -a log_build

# build workload
make -C $1 |& tee -a log_build

# build kernel
make linux-clean
sleep 2
make linux-build |& tee -a log_build
