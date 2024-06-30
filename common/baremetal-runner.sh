#!/bin/bash

init() {
	if [[ -z $1 ]] || [ ! -f $1 ]; then
		echo "Missing path to openstack.rc file"
		exit 1
	fi

	source $1
}

boot() {
	# Finds the MAC address for the requested node and sets up TFTP to boot
	# the specified experiment. Waits for the node to have "UKL BOOTED" show
	# up in the console before returning.
	if [[ -z $1 ]] ; then
		echo "Missing node name as first parameter"
		exit 1
	fi
	if [[ -z $2 ]] || [ ! -d $2 ]; then
		echo "Missing or invalid base directory for TFTP server"
		exit 1
	fi
	if [[ -z $3 ]] || [ ! -f $3]; then
		echo "Missing kernel file argument"
		exit 1
	fi
	if [[ -z $4 ]] || [ ! -f $4]; then
		echo "Missing initrd file argument"
		exit 1
	fi
	if [[ -z $5 ]]; then
		echo "Missing experiment name"
		exit 1
	fi

	ret=`openstack esi node network list --node $1 -f value`
	if [ "$?" -ne "0" ]; then
		echo "Failed to look up node $1 with openstack"
		exit 1
	fi
	MAC=`echo $ret | awk '{ print $2 }' | sed 's/:/-/g'`
	MAC=01-$MAC

	# Setup the tftp config
	unlink $2/ukl/$5 || true
	unlink $2/ukl/$5.cpio.xz || true
	cp $3 $2/ukl/$5
	cp $4 $2/ukl/$5.cpio.xz

	unlink $2/pxelinux.cfg/$MAC || true
	echo "default menu.c32" > $2/pxelinux.cfg/$MAC
	echo "prompt 0" >> $2/pxelinux.cfg/$MAC
	echo "timeout 1" >> $2/pxelinux.cfg/$MAC
	echo "label $5" >> $2/pxelinux.cfg/$MAC
	echo "menu default" >> $2/pxelinux.cfg/$MAC
	echo "kernel ukl/$5" >> $2/pxelinux.cfg/$MAC
	echo "append initrd=ukl/$5.cpio.xz console=tty1,115200 console=ttyS0,115200 $6" >> $2/pxelinux.cfg/$MAC

	# Turn on the console for the target machine, reboot it, and wait until it is ready
	openstack baremetal node console enable $1
	# Parse Console options for boot target
	console=`openstack baremetal node console show $1 -f json | jq -r '.console_info.url' | sed 's/\/\///g'`
	# Reboot and wait for console text to show the machine as ready
	openstack baremetal node reboot $1
	socat STDOUT $console | grep -m 1 "UKL BOOTED"
}

which openstack > /dev/null 2>&1
if [ "$?" -ne "0" ]; then
	echo "Cannot locate openstack command in the active path, please install it and add it to your path"
	exit 1
fi

