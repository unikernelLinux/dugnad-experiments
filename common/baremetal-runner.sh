#!/bin/bash

init() {
	/bin/true
}

boot() {
	# Finds the MAC address for the requested node and sets up TFTP to boot
	# the specified experiment. Waits for the node to have "UPCALL BOOTED" show
	# up in the console before returning.
	if [[ -z $1 ]] ; then
		echo "Missing node name as first parameter"
		exit 1
	fi
	if [[ -z $2 ]]; then
		echo "Missing base directory for TFTP server"
		exit 1
	fi
	if [ ! -d $2 ]; then
		echo "Invalid base directory for TFTP server"
		exit 1
	fi
	if [[ -z $3 ]]; then
		echo "Missing kernel file argument"
		exit 1
	fi
	if [ ! -f $3 ]; then
		echo "Invalid kernel file argument"
		exit 1
	fi
	if [[ -z $4 ]]; then
		echo "Missing initrd file argument"
		exit 1
	fi
	if [ ! -f $4 ]; then
		echo "Invalid initrd file argument"
		exit 1
	fi
	if [[ -z $5 ]]; then
		echo "Missing experiment name"
		exit 1
	fi

	ret=`openstack --os-cloud esi esi node network list --node $1 -f value`
	if [ "$?" -ne "0" ]; then
		echo "Failed to look up node $1 with openstack"
		exit 1
	fi
	MAC=`echo $ret | awk '{ print $2 }'`

	# Setup the tftp config
	unlink $2/ukl/$5 || true
	unlink $2/ukl/$5.cpio.xz || true
	cp $3 $2/ukl/$5
	cp $4 $2/ukl/$5.cpio.xz

	CFG=01-`echo $MAC | sed 's/:/-/g'`
	unlink $2/pxelinux.cfg/$CFG || true
	echo "default menu.c32" > $2/pxelinux.cfg/$CFG
	echo "prompt 0" >> $2/pxelinux.cfg/$CFG
	echo "timeout 1" >> $2/pxelinux.cfg/$CFG
	echo "label $5" >> $2/pxelinux.cfg/$CFG
	echo "menu default" >> $2/pxelinux.cfg/$CFG
	echo "kernel ukl/$5" >> $2/pxelinux.cfg/$CFG
	echo "append initrd=ukl/$5.cpio.xz console=tty1,115200 console=ttyS0,115200 $7 -- IP=$6 MAC=$MAC ARGS=$8 AFFINITY=$9" >> $2/pxelinux.cfg/$CFG

	CFG=grub.cfg-01-`echo $MAC | sed 's/:/-/g'`
	unlink $2/$CFG || true
	echo "menuentry '${5}' {" > $2/$CFG
	echo "    linux		ukl/${5} console=tty1,115200 console=ttyS0,115200 $7 -- IP=$6 MAC=$MAC ARGS=$8 AFFINITY=$9" >> $2/$CFG
	echo "    initrd	ukl/$5.cpio.xz" >> $2/$CFG
	echo "}"  >> $2/$CFG

	# Enable console, setup a token, and reboot it
	openstack --os-cloud esi esi console auth token delete $1
	openstack --os-cloud esi baremetal node console disable $1
	openstack --os-cloud esi baremetal node console enable $1
	# Parse Console options for boot target
	console=`openstack --os-cloud esi esi console auth token create $1 -f json | jq -r '.access_url'`
	# Occasionally, openstack loses its mind and returns an empty console config for nodes, keep trying until we
	# get one that works.
	while [ "$console" == "null" ] ; do
		openstack --os-cloud esi baremetal node console disable $1
		openstack --os-cloud esi baremetal node console enable $1
		openstack --os-cloud esi esi console auth token delete $1
		console=`openstack --os-cloud esi esi console auth token create $1 -f json | jq -r '.access_url'`
	done
	# Reboot and wait for console text to show the machine as ready
	openstack --os-cloud esi baremetal node reboot $1
	# Create a PTY-backed console: socat allocates the PTY pair and bridges the
	# slave (symlinked as ./console.pty) to websocat running against the WS console.
	# The ,pty option on EXEC: ensures websocat is not line-buffered.
	rm -f boot.log console.pty socat.pid tee.pid
	socat PTY,link=console.pty,raw,echo=0,wait-slave \
	      EXEC:"websocat -b '$console'",pty,raw,echo=0 &
	echo $! > socat.pid
	while [ ! -L console.pty ]; do sleep 0.1; done

	# Tee console output to boot.log so boot detection can grep it.
	# For interactive use (screen/minicom), kill tee.pid first to free the slave.
	cat console.pty | tee -a boot.log > /dev/null &
	echo $! > tee.pid

	if [ -z "${10}" ] ; then
		timeout -k 600 450 bash -c '( tail -F boot.log & ) | grep -q "UPCALL BOOTED"'
		sleep 5
	else
		timeout -k 600 450 bash -c "( tail -F boot.log & ) | grep -q \"${10}\""
	fi
}

cleanup() {
	# Send websocat's disconnect escape twice so the remote serial console closes
	# cleanly rather than timing out.
	printf '~.' > console.pty
	printf '~.' > console.pty
	kill $(cat tee.pid) 2>/dev/null
	kill $(cat socat.pid) 2>/dev/null
	rm -f tee.pid socat.pid console.pty
	openstack --os-cloud esi esi console auth token delete $1
}

which openstack > /dev/null 2>&1
if [ "$?" -ne "0" ]; then
	echo "Cannot locate openstack command in the active path, please install it and add it to your path"
	exit 1
fi

