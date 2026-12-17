#!/bin/bash
# Boot each appliance image once on the server, check memcached from driver1,
# and print the facts of the experiment port. Run after setup.sh.
# Not an experiment: there is no load.
cd "$(dirname "$0")/.."
export SSH_CONFIG=$PWD/cloudlab/ssh_config
source common/cloudlab-runner.sh
images=${IMAGES:?set IMAGES to the directory that cloudlab/build.sh prints}
kargs="intel_idle.max_cstate=0 processor.max_cstate=0 file-max=16384 numa_balancing=disable transparent_hugepage=never"
mkdir -p experiments/cloudlab-first-boot && cd experiments/cloudlab-first-boot || exit 1

for arm in dugnad baseline; do
	echo "== $arm: boot"
	start=$SECONDS
	boot server - "$images/vmlinuz" "$images/memcached-$arm-initrd.cpio.gz" first-boot "$kargs" 1 ||
		{ echo "FAIL: $arm did not boot"; exit 1; }
	echo "booted in $((SECONDS - start)) s"
	appliance_ssh server 'uname -rv; cat /proc/cmdline; ip -br link; ip -br -4 addr
		cat /sys/devices/system/cpu/online; cat /sys/devices/system/cpu/cpu0/cache/index3/shared_cpu_list
		/exp/net-affinity.sh; echo net-affinity rc=$?
		for d in /sys/class/net/eth*; do d=${d##*/}; ip -o -4 addr show dev $d | grep -q 192.168.1.1/ || continue
			ethtool $d | grep -E "Speed|Link det"; ethtool -i $d; ethtool -g $d; ethtool -l $d; ethtool -c $d
		done' 2>&1 | tee "facts-$arm.txt"
	threads=; [ $arm == baseline ] && threads="-t 10"
	appliance_ssh server "ulimit -n 65536; memcached -u root $threads -m 4096 -c 4096 -o no_maxconns_fast,hashpower=19 > /tmp/mc.log 2>&1 < /dev/null &"
	sleep 3
	reply=$(node_ssh driver1 'exec 3<>/dev/tcp/192.168.1.1/11211; printf "set a 0 0 2\r\nhi\r\nget a\r\n" >&3; for i in 1 2 3; do read -t 5 -r l <&3; echo "$l"; done' | tr -d '\r' | tr '\n' ' ')
	[ "$reply" == "STORED VALUE a 0 2 hi " ] && echo "PASS: $arm memcached answers driver1" || { echo "FAIL: $arm memcached: '$reply'"; exit 1; }
done

cleanup server
wait_for 450 node_ssh server true && echo "PASS: server is back in Ubuntu" || { echo "FAIL: no Ubuntu after the reset"; exit 1; }
