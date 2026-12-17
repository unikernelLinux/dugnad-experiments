#!/bin/bash
# Make a key on this host and use it for the runs, so that a run does not
# need the forwarded ssh agent. Run after setup.sh.
set -e
cd "$(dirname "$0")"
key=~/.ssh/cloudlab_run
[ -f $key ] || ssh-keygen -q -t ed25519 -N '' -C run -f $key
nodes=$(awk '$1 == "Host" && $2 ~ /^(jump|server|driver[0-9]+)$/ { print $2 }' ssh_config)
for n in $nodes; do
	ssh -F ssh_config -o BatchMode=yes "$n" 'cat >> ~/.ssh/authorized_keys' < $key.pub
done
sed -i "s#^  IdentityFile .*#  IdentityFile $key#" ssh_config
for n in $nodes; do
	SSH_AUTH_SOCK= ssh -n -F ssh_config -o BatchMode=yes "$n" true || { echo "$n: the new key does not work" >&2; exit 1; }
done
echo "ready: $(wc -w <<< "$nodes") nodes accept $key"
