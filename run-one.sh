#!/bin/bash

# We need to decide how to select bare metal vs virtual runners here

if [[ -z $1 || -z $2 || -z $3 || -z $4 ]]; then
	echo "Missing required argument"
	echo "Usage:"
	echo "    $0 exp-name nodeName /path/to/ukl/source ipAddress"
	exit 1
fi

source common/baremetal-runner.sh

init $2

set -x
#set -e

source config.sh

source exp-runners/$1/$1.sh

build $3
run $3 $2 "/srv/tftp" $4
plot
