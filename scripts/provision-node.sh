#!/bin/bash
# scripts/provision-node.sh <node_name>
#
# One-time setup for a node being added to the permanent inventory
# (nodes.csv) -- drives it to active state, sets persistent PXE boot, and
# attaches it to ESI_NETWORK. This is what ESI's lease_node/_setup_node used
# to do automatically on every lease; now that nodes are permanently owned
# it only needs to run once per node, not once per experiment run.
#
# Run from the repo root.

set -e

ESI_NETWORK="${ESI_NETWORK:-ukl-experimental}"

which openstack > /dev/null 2>&1
if [ "$?" -ne "0" ]; then
	echo "Cannot locate openstack command in the active path, please install it and add it to your path" >&2
	exit 1
fi

if [[ -z "$1" ]]; then
	echo "Usage: $0 <node_name>" >&2
	exit 1
fi
name=$1

# _wait_provision_state <target_state> [max_retries]
_wait_provision_state() {
	local target=$1
	local -i max_retries=${2:-20} i
	local state

	for ((i=0; i<max_retries; i++)); do
		state=$(openstack --os-cloud esi baremetal node show \
		            "$name" -f value -c provision_state 2>&1)
		[[ "$state" == "$target" ]] && return 0
		echo "provision-node: $name is '$state', waiting for '$target' ($i)..." >&2
		sleep 10
	done

	echo "provision-node: $name did not reach '$target' (last: $state)" >&2
	return 1
}

state=$(openstack --os-cloud esi baremetal node show \
            "$name" -f value -c provision_state 2>&1)
echo "provision-node: $name provision_state is '$state'"

case "$state" in
	active)
		;;
	manageable)
		echo "provision-node: $name is manageable, adopting..."
		openstack --os-cloud esi baremetal node adopt "$name" >/dev/null
		_wait_provision_state active
		;;
	*)
		echo "provision-node: $name is in '$state', managing then adopting..."
		openstack --os-cloud esi baremetal node manage "$name" --wait >/dev/null
		openstack --os-cloud esi baremetal node adopt "$name" >/dev/null
		_wait_provision_state active
		;;
esac

echo "provision-node: setting $name to persistent PXE boot..."
openstack --os-cloud esi baremetal node boot device set \
    "$name" pxe --persistent >/dev/null

mac=$(openstack --os-cloud esi baremetal port list \
          --node "$name" -f value -c address | head -1)
if [[ -z "$mac" ]]; then
	echo "provision-node: could not find a MAC address for $name" >&2
	exit 1
fi

echo "provision-node: attaching $name ($mac) to $ESI_NETWORK..."
openstack --os-cloud esi esi node network attach \
    --network "$ESI_NETWORK" --mac-address "$mac" "$name" >/dev/null

echo "provision-node: $name ready (active, PXE boot, attached to $ESI_NETWORK)"
echo "provision-node: MAC address for nodes.csv: $mac"
