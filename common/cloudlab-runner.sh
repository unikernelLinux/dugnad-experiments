# Boot layer for CloudLab. Same init/boot/cleanup interface as
# baremetal-runner.sh.
#
# The target has Ubuntu on disk and runs the experiment appliance from RAM.
# GRUB starts the appliance once, so each reset of the target goes back to
# Ubuntu. The appliance brings up only the experiment port.
#
# SSH_CONFIG comes from cloudlab/setup.sh. Both hosts are the same address on
# the experiment LAN, through the jump node:
#   <node>      Ubuntu, key login
#   <node>-exp  the appliance, root password login

if [ -z "$SSH_CONFIG" ]; then
	echo "Set SSH_CONFIG to the ssh config of the CloudLab experiment" >&2
	exit 1
fi

init() { :; }
stop_yar() { :; }

# node_ssh host cmd: the keepalives end the session if the host resets.
node_ssh() {
	ssh -n -F "$SSH_CONFIG" -o BatchMode=yes -o ConnectTimeout=5 \
		-o ServerAliveInterval=5 -o ServerAliveCountMax=3 "$@"
}

# appliance_ssh node cmd
appliance_ssh() {
	local node=$1; shift
	sshpass -p root ssh -n -F "$SSH_CONFIG" -o ConnectTimeout=5 \
		-o ServerAliveInterval=5 -o ServerAliveCountMax=3 "${node}-exp" "$@"
}

# wait_for seconds cmd...
wait_for() {
	local end=$((SECONDS + $1)); shift
	until "$@" > /dev/null 2>&1; do
		[ $SECONDS -ge $end ] && return 1
		sleep 3
	done
}

_boot_id_is() {
	[ "$(appliance_ssh "$1" "cat /proc/cmdline" 2>/dev/null | grep -o 'BOOTID=[^ ]*')" == "BOOTID=$2" ]
}

# CloudLab resets a node that does not report "ISUP" some minutes after a
# reboot. So the appliance must send the report that Ubuntu sends.

# _make_report node: on Ubuntu, pack the report tool of CloudLab and the
# settings of the public port in /dugnad/report.cpio.
_make_report() {
	ssh -F "$SSH_CONFIG" -o BatchMode=yes "$1" sudo bash -s <<-'EOF'
	set -e
	d=$(mktemp -d); trap 'rm -rf $d' EXIT
	mkdir -p $d/report
	tool=/usr/local/etc/emulab/tmcc.bin
	cp $tool $(ldd $tool | grep -o '/[^ ]*') $d/report/
	mac=$(grep -o 'emulabcnet=[^ ]*' /proc/cmdline | cut -d= -f2)
	dev=$(ip -br link | awk -v m=$mac '$3 == m { print $1 }')
	cat > $d/report/settings <<-EOS
	mac=$mac
	addr=$(ip -o -4 addr show dev $dev | awk '{ print $4; exit }')
	gw=$(ip -4 route show default dev $dev | awk '{ print $3; exit }')
	boss=$(cat /var/emulab/boot/bossip)
	EOS
	grep -c '=.' $d/report/settings | grep -qx 4
	cd $d && find report | cpio -o -H newc --quiet > /dugnad/report.cpio
	EOF
}

# _send_report node: the public port is up only in its own network namespace,
# where sshd does not listen, and only until the report is sent.
_send_report() {
	appliance_ssh "$1" '
		. /report/settings
		dev=$(ip -br link | while read -r d _ m _; do [ "$m" == "$mac" ] && echo $d; done)
		[ -n "$dev" ] && ip netns add public && ip link set $dev netns public || exit 1
		in="ip netns exec public"
		$in ip addr add $addr dev $dev && $in ip link set $dev up || exit 1
		rc=1
		for i in 1 2 3 4 5 6; do
			sleep 5
			$in ip route replace default via $gw || continue
			$in /report/ld-linux-x86-64.so.2 --library-path /report /report/tmcc.bin -t 10 -s $boss state ISUP && { rc=0; break; }
		done
		$in ip link set $dev down || rc=1
		$in ip -br link show $dev
		exit $rc'
}

# boot node tftp_dir kernel initrd exp_name kargs [affinity] [marker]
#
# Returns when the appliance from this call answers on the experiment LAN.
# tftp_dir and marker are not used.
boot() {
	local node=$1 kernel=$3 initrd=$4 exp_name=$5 kargs=$6
	local log="boot-$node.log"
	local id net consoles

	cleanup "$node"
	if ! wait_for 450 node_ssh "$node" true; then
		echo "boot: $node: no answer from Ubuntu" >&2
		return 1
	fi

	# The experiment port is the one with the address of <node>-exp.
	local exp_ip
	exp_ip=$(ssh -F "$SSH_CONFIG" -G "${node}-exp" | awk '$1 == "hostname" { print $2 }')
	net=$(node_ssh "$node" "ip -o -4 addr show to $exp_ip | while read -r _ dev _ addr _; do [ -e /sys/class/net/\$dev/device ] && echo MAC=\$(cat /sys/class/net/\$dev/address) IP=\$addr; done")
	if [ "$(echo "$net" | grep -c MAC=)" -ne 1 ]; then
		echo "boot: $node: expected one physical port with $exp_ip, got '$net'" >&2
		return 1
	fi
	# Use the serial console that the CloudLab image uses.
	consoles=$(node_ssh "$node" "grep -o 'console=[^ ]*' /proc/cmdline" | tr '\n' ' ')

	id="$(date +%s)-$$"
	node_ssh "$node" 'sudo mkdir -p /dugnad && sudo chown $(id -u) /dugnad' &&
	rsync -cL -e "ssh -F $SSH_CONFIG" "$kernel" "$node:/dugnad/vmlinuz" &&
	rsync -cL -e "ssh -F $SSH_CONFIG" "$initrd" "$node:/dugnad/$(basename "$initrd")" || return 1

	_make_report "$node" || { echo "boot: $node: cannot make the report image" >&2; return 1; }
	ssh -F "$SSH_CONFIG" -o BatchMode=yes "$node" 'sudo tee /boot/grub/custom.cfg > /dev/null' <<-EOF || return 1
	menuentry "dugnad" --id dugnad {
		search --no-floppy --set=root --file /dugnad/vmlinuz
		linux /dugnad/vmlinuz $consoles net.ifnames=0 biosdevname=0 $kargs BOOTID=$id -- $net AFFINITY=$7
		initrd /dugnad/$(basename "$initrd") /dugnad/report.cpio
	}
	EOF
	node_ssh "$node" "sudo grub-reboot dugnad && sync" || return 1
	echo "$(date -u +%FT%TZ) $exp_name id=$id $(basename "$initrd") $kargs" >> "$log"
	# The connection can close before the command returns.
	node_ssh "$node" "sudo systemctl reboot" || true

	if ! wait_for 450 _boot_id_is "$node" "$id"; then
		echo "boot: $node: appliance id=$id did not answer" >&2
		return 1
	fi
	_send_report "$node" || { echo "boot: $node: no boot report to CloudLab" >&2; return 1; }
	appliance_ssh "$node" "cat /log" >> "$log" 2>&1
	return 0
}

# cleanup node: reset the appliance, if it runs. The node goes back to Ubuntu.
# A direct reset is safe: the appliance does not mount a disk.
cleanup() {
	local node=$1
	appliance_ssh "$node" "grep -q BOOTID= /proc/cmdline" 2>/dev/null || return 0
	appliance_ssh "$node" "(sleep 1; echo b > /proc/sysrq-trigger) > /dev/null 2>&1 &"
	sleep 3
}
