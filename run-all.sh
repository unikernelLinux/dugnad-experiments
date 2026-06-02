#!/bin/bash

if [[ -z $1 || -z $2 || -z $3 || -z $4 || -z $5 ]]; then
	echo "Missing required argument"
	echo "Usage:"
	echo "    $0 target-class driver-class /path/to/ukl/source target-ip driver-ip"
	exit 1
fi

for entry in $(ls exp-runners); do
	./run-one.sh "$entry" "$1" "$2" "$3" "$4" "$5"
done
