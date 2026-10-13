#!/bin/bash
# scripts/populate-inventory.sh <node_name> [<node_name> ...]
#
# Queries OpenStack once per node (the same calls lease_node/_setup_node
# already used) to fill in mac_address/cpus/memory_mb for each node's row in
# nodes.csv. ip_address/bmc_ip/node_type/status/notes are left for manual
# fill-in afterward -- none of those are discoverable via OpenStack (IP in
# particular has never been looked up anywhere in this codebase, always
# caller-supplied).
#
# Run from the repo root.

set -e

NODES_CSV="${NODES_CSV:-nodes.csv}"

# Never touch: this machine, and two nodes in another rack used by other
# students -- hardcoded regardless of what's passed in.
PROTECTED_NODES="MOC-R4PAC22U19-S1 MOC-R4PAC24U33-S1A MOC-R4PAC24U33-S1B"

which openstack > /dev/null 2>&1
if [ "$?" -ne "0" ]; then
	echo "Cannot locate openstack command in the active path, please install it and add it to your path" >&2
	exit 1
fi

if [[ $# -eq 0 ]]; then
	echo "Usage: $0 <node_name> [<node_name> ...]" >&2
	exit 1
fi

if [[ ! -f "$NODES_CSV" ]]; then
	echo "node_name,node_type,mac_address,ip_address,bmc_ip,cpus,memory_mb,status,notes" > "$NODES_CSV"
fi

for name in "$@"; do
	skip=0
	for p in $PROTECTED_NODES; do
		[[ "$name" == "$p" ]] && { skip=1; break; }
	done
	if [[ $skip -eq 1 ]]; then
		echo "populate-inventory: WARNING: skipping protected node $name" >&2
		continue
	fi

	node_json=$(openstack --os-cloud esi baremetal node show "$name" -f json)
	cpus=$(echo "$node_json" | jq -r '.properties.cpus')
	memory_mb=$(echo "$node_json" | jq -r '.properties.memory_mb')
	mac=$(openstack --os-cloud esi baremetal port list --node "$name" -f value -c address | head -1)

	if [[ -z "$mac" || -z "$cpus" || -z "$memory_mb" ]]; then
		echo "populate-inventory: WARNING: incomplete data for $name (mac=$mac cpus=$cpus memory_mb=$memory_mb), skipping" >&2
		continue
	fi

	echo "populate-inventory: $name -> mac=$mac cpus=$cpus memory_mb=$memory_mb"

	tmp=$(mktemp)
	awk -F, -v OFS=, -v node="$name" -v mac="$mac" -v cpus="$cpus" -v mem="$memory_mb" '
		NR==1 { print; next }
		$1==node { $3=mac; $6=cpus; $7=mem; print; found=1; next }
		{ print }
		END { if (!found) print node, "", mac, "", "", cpus, mem, "", "" }
	' "$NODES_CSV" > "$tmp"
	mv "$tmp" "$NODES_CSV"
done

echo "populate-inventory: done -- fill in node_type/ip_address/bmc_ip/status by hand in $NODES_CSV"
