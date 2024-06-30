#!/bin/bash

build() {
	echo "build redis"
}

run() {
	echo "run redis"
}

plot() {
	echo "plot redis"
}

$(return >/dev/null 2>&1)

if [ "$?" -ne "0" ] ; then
	# not sourced, executed directly
	build
	run
	plot
fi
