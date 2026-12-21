#!/bin/bash
# Prepare a CloudLab experiment made from profile.py:
#   - write the ssh config (the jump node is the only way in)
#   - block new connections on all public ports, but ssh from this
#     host to the jump node
#   - turn off the public ports of the drivers until their next reboot
# Stops at the first check that fails.
#
# Usage: setup.sh <manifest file> <user> <ssh key file> [ssh config file to write]
# Make the manifest file with: portal-cli experiment manifests get --experiment-id <id>
set -e
[ $# -ge 3 ] || { grep -A1 '^# Usage' "$0"; exit 1; }
manifest=$(realpath "$1") user=$2 key=$(realpath "$3")
cfg=${4:+$(realpath "$4")}
cd "$(dirname "$0")"
cfg=${cfg:-$PWD/ssh_config}

# One line per node: name, LAN address, public host, public ssh port
nodes=$(python3 - "$manifest" "$user" <<'P'
import json, re, sys
import xml.etree.ElementTree as ET

text = open(sys.argv[1]).read()

def rspecs(v):
    if isinstance(v, str):
        if "<rspec" in v:
            yield v
    elif isinstance(v, dict):
        for x in v.values():
            yield from rspecs(x)
    elif isinstance(v, list):
        for x in v:
            yield from rspecs(x)

docs = [text] if text.lstrip().startswith("<") else list(rspecs(json.loads(text)))
for d in docs:
    for n in ET.fromstring(d.encode()).iterfind("{*}node"):
        ip = n.find("{*}interface/{*}ip")
        login = [l for l in n.iterfind("{*}services/{*}login") if l.get("username") == sys.argv[2]]
        if ip is None or not login:
            sys.exit(f"{n.get('client_id')}: no LAN address or no login for {sys.argv[2]}")
        print(n.get("client_id"), ip.get("address"), login[0].get("hostname"), login[0].get("port"))
P
)
grep -q '^jump ' <<< "$nodes" && grep -q '^server ' <<< "$nodes" || { echo "no jump or no server in the manifest" >&2; exit 1; }

{
	cat <<-EOF
	Host *
	  User $user
	  IdentityFile $key
	  IdentitiesOnly yes
	  UserKnownHostsFile /dev/null
	  StrictHostKeyChecking no
	  LogLevel ERROR
	EOF
	while read -r name ip host port; do
		printf 'Host %s-public\n  HostName %s\n  Port %s\n' "$name" "$host" "$port"
		if [ "$name" == jump ]; then
			printf 'Host jump\n  HostName %s\n  Port %s\n  ControlPath ~/.ssh/cm-%%C\n' "$host" "$port"
		else
			printf 'Host %s\n  HostName %s\n  ProxyJump jump\n' "$name" "$ip"
			# Not the server: it reboots at each arm.
			[ "$name" == server ] || printf '  ControlPath ~/.ssh/cm-%%C\n'
		fi
		[ "$name" == server ] &&
			printf 'Host server-exp\n  HostName %s\n  User root\n  PubkeyAuthentication no\n  ProxyJump jump\n' "$ip"
	done <<< "$nodes"
	true
} > "$cfg.tmp"
# "User" under Host * is the first match, so server-exp must come before it.
python3 - "$cfg" <<'P'
import sys
s = open(sys.argv[1] + ".tmp").read()
i = s.index("Host ", 1)
open(sys.argv[1], "w").write(s[i:] + s[:i])
P
rm "$cfg.tmp"

s() { ssh -n -F "$cfg" -o BatchMode=yes -o ConnectTimeout=10 "$@"; }
lock() { ssh -F "$cfg" -o BatchMode=yes -o ConnectTimeout=10 "$1" "sudo bash -s $2" < lockdown.sh > /dev/null; }
# Try again only when ssh cannot connect (255), not when the command fails.
retry() {
	local rc i
	for i in 1 2 3; do
		"$@" && return
		rc=$?
		[ $rc -ne 255 ] && return $rc
		sleep 10
	done
	return $rc
}
names=$(cut -d' ' -f1 <<< "$nodes")
others=$(grep -vx jump <<< "$names")

echo "== all nodes answer on the LAN, through the jump node"
for n in $others; do retry s "$n" true || { echo "$n: no answer" >&2; exit 1; }; done

from=$(retry s jump 'echo ${SSH_CONNECTION%% *}')
echo "== lock down, ssh to the jump node only from $from"
for n in $names; do
	[ "$n" == jump ] && allow=$from || allow=
	retry lock "$n" "$allow" ||
		{ echo "$n: lockdown failed" >&2; exit 1; }
done
retry s jump true || { echo "jump: no access after lockdown" >&2; exit 1; }

echo "== turn off the public ports of the drivers"
# CloudLab mounts /proj and /share with "hard": a process that uses them hangs
# when the port is off.
for n in $others; do
	[ "$n" == server ] && continue
	retry s "$n" 'sudo umount -a -t nfs,nfs4 && [ -z "$(findmnt -n -t nfs,nfs4)" ]' ||
		{ echo "$n: cannot unmount NFS" >&2; exit 1; }
	retry s "$n" 'mac=$(grep -o "emulabcnet=[^ ]*" /proc/cmdline | cut -d= -f2); dev=$(ip -br link | awk -v m=$mac "\$3 == m { print \$1 }"); sudo ip link set $dev down && ip -br link show $dev | grep -q DOWN' ||
		{ echo "$n: public port is not off" >&2; exit 1; }
done

echo "== check"
for n in $others; do
	retry s "$n" true || { echo "$n: no answer on the LAN" >&2; exit 1; }
	if s "$n-public" true 2> /dev/null; then echo "$n: still open on the public network" >&2; exit 1; fi
done
echo "ready: $(wc -w <<< "$names") nodes, SSH_CONFIG=$cfg"
