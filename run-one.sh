#!/bin/bash

if [[ -z $1 || -z $2 || -z $3 || -z $4 || -z $5 || -z $6 ]]; then
	echo "Missing required argument"
	echo "Usage:"
	echo "    $0 exp-name target-class driver-class /path/to/upcall/source target-ip driver-ip"
	exit 1
fi
EXP=$1
TARGET_CLASS=$2
DRIVER_CLASS=$3
SRC=$4
TARGET_IP=$5
DRIVER_IP=$6

source common/baremetal-runner.sh
source common/esi-lease.sh

source config.sh
source exp-runners/$EXP/$EXP.sh

echo "Leasing target ($TARGET_CLASS) and driver ($DRIVER_CLASS) nodes in parallel..."

LEASE_TARGET_OUT=$(mktemp)
LEASE_TARGET_ERR=$(mktemp)
LEASE_DRIVER_OUT=$(mktemp)
LEASE_DRIVER_ERR=$(mktemp)

lease_node "$TARGET_CLASS" > "$LEASE_TARGET_OUT" 2> "$LEASE_TARGET_ERR" &
PID_TARGET=$!
lease_node "$DRIVER_CLASS" > "$LEASE_DRIVER_OUT" 2> "$LEASE_DRIVER_ERR" &
PID_DRIVER=$!

wait $PID_TARGET; TARGET_RET=$?
wait $PID_DRIVER; DRIVER_RET=$?

read -r NODE_TARGET LEASE_TARGET < "$LEASE_TARGET_OUT"
read -r NODE_DRIVER LEASE_DRIVER < "$LEASE_DRIVER_OUT"

if [[ $TARGET_RET -ne 0 ]]; then
	echo "lease target ($TARGET_CLASS) failed:" >&2
	cat "$LEASE_TARGET_ERR" >&2
fi
if [[ $DRIVER_RET -ne 0 ]]; then
	echo "lease driver ($DRIVER_CLASS) failed:" >&2
	cat "$LEASE_DRIVER_ERR" >&2
fi
rm -f "$LEASE_TARGET_OUT" "$LEASE_TARGET_ERR" "$LEASE_DRIVER_OUT" "$LEASE_DRIVER_ERR"

if [[ $TARGET_RET -ne 0 || $DRIVER_RET -ne 0 ]]; then
	[[ -n "$LEASE_TARGET" ]] && release_node "$LEASE_TARGET"
	[[ -n "$LEASE_DRIVER" ]] && release_node "$LEASE_DRIVER"
	exit 1
fi
echo "Target: $NODE_TARGET (lease: $LEASE_TARGET)"
echo "Driver: $NODE_DRIVER (lease: $LEASE_DRIVER)"

_release_all() {
	release_node "$LEASE_TARGET"
	release_node "$LEASE_DRIVER"
}
trap _release_all EXIT

set -x

build "$SRC"
run "$SRC" "$NODE_TARGET" "/srv/tftp" "$TARGET_IP" "$NODE_DRIVER" "$DRIVER_IP"
plot
