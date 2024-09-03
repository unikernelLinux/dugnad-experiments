#!/bin/bash

# We need to decide how to select bare metal vs virtual runners here

if [[ -z $1 || -z $2 || -z $3 || -z $4 || -z $5 ]]; then
	echo "Missing required argument"
	echo "Usage:"
	echo "    $0 exp-name /path/to/openstack.rc nodeName /path/to/ukl/source ipAddress"
	exit 1
fi

source common/baremetal-runner.sh

init $2

set -x
#set -e

source config.sh

source exp-runners/$1/$1.sh

build $4
run $4 $3 "/srv/tftp" $5
plot
