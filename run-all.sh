#!/bin/bash

# We need to decide how to select bare metal vs virtual runners here

set -x
set -e

source common/baremetal-runner.sh

init $1

source exp-runners/epoll-latency/epoll-latency.sh

build "/home/ebm/ukl"
run "/home/ebm/ukl" $2 "/srv/tftp" "172.16.1.49"
plot

# source exp-runners/redis-latency.sh

# build
