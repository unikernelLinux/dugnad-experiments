#!/bin/bash

if [[ -z $1 || -z $2 || -z $3 || -z $4 ]]; then
	echo "Missing required argument"
	echo "Usage:"
	echo "    $0 /path/to/openstack.rc nodeName /path/to/ukl/source ipAddress"
	exit 1
fi

for entry in `ls exp-runners`; do
	./run-one.sh "$entry" "$1" "$2" "$3" "$4"
done
