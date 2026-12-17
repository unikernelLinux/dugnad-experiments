#!/bin/bash
# Run as root on a CloudLab node. Drop all new connections from the public
# network. The rules also load on each boot.
# Usage: lockdown.sh [address that can open ssh]
set -e

mac=$(grep -o 'emulabcnet=[^ ]*' /proc/cmdline | cut -d= -f2)
dev=$(ip -br link | awk -v m="$mac" 'm != "" && $3 == m { print $1 }')
[ -n "$dev" ] || { echo "cannot find the public port" >&2; exit 1; }

# boss and ops are CloudLab's own hosts. They must keep access, for example to
# reboot the node.
cat > /etc/nftables.conf <<EOF
#!/usr/sbin/nft -f
flush ruleset
table inet filter {
	chain input {
		type filter hook input priority 0; policy drop;
		iifname != "$dev" accept
		ct state established,related accept
		ip saddr { 128.110.156.4, 128.110.156.34 } accept
		udp sport 67 udp dport 68 accept
		${1:+ip saddr $1 tcp dport 22 accept}
	}
}
EOF
systemctl enable --quiet nftables
systemctl restart nftables
echo "$dev"
