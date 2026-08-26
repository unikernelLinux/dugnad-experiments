#!/bin/bash

init() {
	# Starts the shared console-multiplexer yar instance as a persistent
	# daemon (no -x), before any node boots. boot() already knows how to add
	# a console to an already-running yar instance (the branch below is only
	# ever a cold-start fallback); starting it here up front means every
	# boot() call, even fired concurrently, always finds yar already up and
	# just adds its console -- no race to create the shared instance.
	if [ -f yar.pid ] && kill -0 $(cat yar.pid) 2>/dev/null; then
		return 0
	fi
	rm -f yar.pid
	yar -s '~.' &
	echo $! > yar.pid
}

# stop_yar
#
# Terminates the persistent yar instance started by init(). Since yar is
# started without -x, it does not self-exit when the last console is
# removed, so this must be called explicitly once at the very end of a run,
# after every node's cleanup() has already run.
stop_yar() {
	[ -f yar.pid ] && kill $(cat yar.pid) 2>/dev/null
	rm -f yar.pid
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
	unlink $2/ukl/$5.cpio.gz || true
	cp $3 $2/ukl/$5
	cp $4 $2/ukl/$5.cpio.gz

	CFG=01-`echo $MAC | sed 's/:/-/g'`
	unlink $2/pxelinux.cfg/$CFG || true
	echo "default menu.c32" > $2/pxelinux.cfg/$CFG
	echo "prompt 0" >> $2/pxelinux.cfg/$CFG
	echo "timeout 1" >> $2/pxelinux.cfg/$CFG
	echo "label $5" >> $2/pxelinux.cfg/$CFG
	echo "menu default" >> $2/pxelinux.cfg/$CFG
	echo "kernel ukl/$5" >> $2/pxelinux.cfg/$CFG
	echo "append initrd=ukl/$5.cpio.gz console=tty1,115200 console=ttyS0,115200 $7 -- IP=$6 MAC=$MAC AFFINITY=$8" >> $2/pxelinux.cfg/$CFG

	CFG=grub.cfg-01-`echo $MAC | sed 's/:/-/g'`
	unlink $2/$CFG || true
	echo "menuentry '${5}' {" > $2/$CFG
	echo "    linux		ukl/${5} console=tty1,115200 console=ttyS0,115200 $7 -- IP=$6 MAC=$MAC AFFINITY=$8" >> $2/$CFG
	echo "    initrd	ukl/$5.cpio.gz" >> $2/$CFG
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
	# Add this console to yar.  A single yar instance is shared across all nodes
	# in the experiment run so it can monitor and restart any websocat that drops.
	# -x causes yar to exit once all commands have been removed via the monitor.
	# -s '~.' makes yar send the websocat disconnect escape before stopping a command.
	rm -f boot-$1.log console-$1 tee-$1.pid
	if [ -f yar.pid ] && kill -0 $(cat yar.pid) 2>/dev/null; then
		# Remove any stale entry for this node before adding the fresh one.
		echo "del console-$1" > $(cat yar.pid).mon
		sleep 0.3
		echo "add console-$1,,,0.1,websocat -b '$console'" > $(cat yar.pid).mon
	else
		rm -f yar.pid
		yar -x -s '~.' "console-$1,,,0.1,websocat -b '$console'" &
		echo $! > yar.pid
	fi
	while [ ! -L console-$1 ]; do sleep 0.1; done

	# Tee console output to boot log so boot detection and command monitoring
	# can grep it. For interactive use, kill tee-$1.pid first to free the slave.
	cat console-$1 | tee -a boot-$1.log > /dev/null &
	echo $! > tee-$1.pid

	# -f/--foreground: without it, timeout puts the wrapped command in its own
	# process group so it can kill stragglers on expiry -- but that also
	# isolates it from the terminal's foreground group, so a Ctrl-C at the
	# terminal never reaches it. -f keeps it in this script's group so it
	# actually receives Ctrl-C instead of silently swallowing it.
	if [ -z "${9}" ] ; then
		timeout -f -k 600 450 bash -c "( tail -F boot-$1.log & ) | grep -q 'UPCALL BOOTED'"
		sleep 5
	else
		timeout -f -k 600 450 bash -c "( tail -F boot-$1.log & ) | grep -q \"${9}\""
	fi
}

cleanup() {
	kill $(cat tee-$1.pid) 2>/dev/null
	rm -f tee-$1.pid

	# Remove from yar; yar sends '~.' before stopping websocat (-s flag), then
	# closes the PTY.  When the last console is removed yar exits (-x flag).
	[ -f yar.pid ] && echo "del console-$1" > $(cat yar.pid).mon
	sleep 0.2
	rm -f console-$1

	# Clean up the shared yar pid file once yar has exited.
	[ -f yar.pid ] && ! kill -0 $(cat yar.pid) 2>/dev/null && rm -f yar.pid

	openstack --os-cloud esi esi console auth token delete $1
}

which openstack > /dev/null 2>&1
if [ "$?" -ne "0" ]; then
	echo "Cannot locate openstack command in the active path, please install it and add it to your path"
	exit 1
fi

