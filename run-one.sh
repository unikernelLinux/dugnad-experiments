#!/bin/bash

if [[ -z $1 || -z $2 || -z $3 || -z $4 || -z $5 || -z $6 ]]; then
	echo "Missing required argument"
	echo "Usage:"
	echo "    $0 exp-name target-class driver-class /path/to/upcall/source target-ip driver-ip [num-drivers]"
	exit 1
fi
EXP=$1
TARGET_CLASS=$2
DRIVER_CLASS=$3
SRC=$4
TARGET_IP=$5
DRIVER_IP=$6
NUM_DRIVERS=${7:-1}

source common/baremetal-runner.sh
source common/esi-lease.sh
source common/perf.sh

source config.sh
source exp-runners/$EXP/$EXP.sh

mkdir -p "experiments/$EXP"
BUILD_LOG="$(pwd)/experiments/$EXP/build.log"
LEASE_LOG="$(pwd)/experiments/$EXP/lease.log"
RUN_LOG="$(pwd)/experiments/$EXP/run.log"
FAILURE_LOG="$(pwd)/experiments/$EXP/failed-nodes.log"

# Auto-increment driver IPs from the last octet of DRIVER_IP, one per driver.
IFS='.' read -r -a _ip_octets <<< "$DRIVER_IP"
DRIVER_IPS=()
for ((i = 0; i < NUM_DRIVERS; i++)); do
	DRIVER_IPS+=("${_ip_octets[0]}.${_ip_octets[1]}.${_ip_octets[2]}.$((_ip_octets[3] + i))")
done

# Nodes to never lease (persists across runs, unlike boot_or_replace's
# within-run exclude list) -- see bad-nodes.txt. Fed into the same
# exclude_node_names parameter lease_node already has.
BAD_NODES=$(grep -v '^\s*#' "$(dirname "$0")/bad-nodes.txt" 2>/dev/null | xargs)

# _release_all releases whatever leases are currently held, however far the
# script got -- installed as an EXIT trap as early as possible (before any
# lease_node call) so a Ctrl-C during the often-long leasing/booting phase
# doesn't leak leases with nothing to clean them up. LEASE_TARGET/
# LEASE_DRIVERS are read as globals at the time the trap actually fires
# (this is a function, not a string), so it stays correct as those get
# populated, and reassigned on discard-and-replace, later in the script.
LEASE_TARGET="" LEASE_DRIVERS=()
_release_all() {
	[[ -n "$LEASE_TARGET" ]] && release_node "$LEASE_TARGET"
	for lease in "${LEASE_DRIVERS[@]}"; do [[ -n "$lease" ]] && release_node "$lease"; done
	# yar.pid is relative to experiments/$EXP (same convention boot()/cleanup()
	# use for all their per-node state), regardless of cwd when this trap fires.
	pushd "experiments/$EXP" > /dev/null 2>&1 && { stop_yar; popd > /dev/null; }
}
trap _release_all EXIT

echo "Leasing target ($TARGET_CLASS) and $NUM_DRIVERS driver(s) ($DRIVER_CLASS) in parallel with build."
echo "  build output:  experiments/$EXP/build.log"
echo "  lease/boot output: experiments/$EXP/lease.log"

build "$SRC" > "$BUILD_LOG" 2>&1 &
BUILD_PID=$!

LEASE_TARGET_OUT=$(mktemp)
LEASE_TARGET_ERR=$(mktemp)
lease_node "$TARGET_CLASS" "$BAD_NODES" > "$LEASE_TARGET_OUT" 2> "$LEASE_TARGET_ERR" &
LEASE_PIDS=($!)
LEASE_OUTS=("$LEASE_TARGET_OUT")
LEASE_ERRS=("$LEASE_TARGET_ERR")

DRIVER_OUTS=() DRIVER_ERRS=()
for ((i = 0; i < NUM_DRIVERS; i++)); do
	out=$(mktemp); err=$(mktemp)
	lease_node "$DRIVER_CLASS" "$BAD_NODES" > "$out" 2> "$err" &
	LEASE_PIDS+=($!)
	LEASE_OUTS+=("$out")
	LEASE_ERRS+=("$err")
	DRIVER_OUTS+=("$out")
	DRIVER_ERRS+=("$err")
done

LEASE_FAILED=0
for pid in "${LEASE_PIDS[@]}"; do
	wait "$pid" || LEASE_FAILED=1
done

read -r NODE_TARGET LEASE_TARGET < "$LEASE_TARGET_OUT"
{ echo "--- target ($TARGET_CLASS) ---"; cat "$LEASE_TARGET_ERR"; } >> "$LEASE_LOG"
[[ $LEASE_FAILED -ne 0 ]] && cat "$LEASE_TARGET_ERR" >&2

NODE_DRIVERS=() LEASE_DRIVERS=()
for ((i = 0; i < NUM_DRIVERS; i++)); do
	node="" lease=""
	read -r node lease < "${DRIVER_OUTS[$i]}"
	NODE_DRIVERS+=("$node")
	LEASE_DRIVERS+=("$lease")
	{ echo "--- driver $i ($DRIVER_CLASS) ---"; cat "${DRIVER_ERRS[$i]}"; } >> "$LEASE_LOG"
	[[ -z "$node" ]] && cat "${DRIVER_ERRS[$i]}" >&2
done
rm -f "${LEASE_OUTS[@]}" "${LEASE_ERRS[@]}"

wait "$BUILD_PID"; BUILD_RET=$?
[[ $BUILD_RET -ne 0 ]] && echo "build failed, see experiments/$EXP/build.log" >&2

if [[ $LEASE_FAILED -ne 0 || $BUILD_RET -ne 0 ]]; then
	# _release_all (installed as an EXIT trap above) releases $LEASE_TARGET/
	# $LEASE_DRIVERS on the way out -- nothing to boot/clean up yet at this
	# point, so a bare exit is enough.
	exit 1
fi
echo "Target: $NODE_TARGET (lease: $LEASE_TARGET)"
for i in "${!NODE_DRIVERS[@]}"; do
	echo "Driver $i: ${NODE_DRIVERS[$i]} (lease: ${LEASE_DRIVERS[$i]})"
done

# Boot everything -- target and every driver slot -- in parallel, with
# discard-and-replace-on-failure (boot_or_replace). init() starts the shared
# yar console multiplexer as a persistent daemon before any of these boots
# begin, so there's no ordering constraint between them.
driver_boot_args
target_boot_args "$SRC"

pushd "experiments/$EXP" > /dev/null
init

BOOT_PIDS=() BOOT_OUTS=()

target_out=$(mktemp)
boot_or_replace "$TARGET_CLASS" "$NODE_TARGET" "$LEASE_TARGET" "$FAILURE_LOG" \
	"/srv/tftp" "$TARGET_BOOT_KERNEL" "$TARGET_BOOT_INITRD" "$TARGET_BOOT_LABEL" \
	"$TARGET_IP" "$TARGET_BOOT_KARGS" "$TARGET_BOOT_AFFINITY" "$TARGET_BOOT_MARKER" \
	> "$target_out" 2>> "$LEASE_LOG" &
BOOT_PIDS+=($!); BOOT_OUTS+=("$target_out")

DRIVER_BOOT_OUTS=()
for ((i = 0; i < NUM_DRIVERS; i++)); do
	out=$(mktemp)
	boot_or_replace "$DRIVER_CLASS" "${NODE_DRIVERS[$i]}" "${LEASE_DRIVERS[$i]}" "$FAILURE_LOG" \
		"/srv/tftp" "$DRIVER_BOOT_KERNEL" "$DRIVER_BOOT_INITRD" "$DRIVER_BOOT_LABEL" \
		"${DRIVER_IPS[$i]}" "$DRIVER_BOOT_KARGS" "$DRIVER_BOOT_AFFINITY" "$DRIVER_BOOT_MARKER" \
		> "$out" 2>> "$LEASE_LOG" &
	BOOT_PIDS+=($!); BOOT_OUTS+=("$out")
	DRIVER_BOOT_OUTS+=("$out")
done

BOOT_FAILED=0
for pid in "${BOOT_PIDS[@]}"; do
	wait "$pid" || BOOT_FAILED=1
done

# An empty $out here means boot_or_replace either cleanly reported the
# resource class exhausted, or (e.g. a bad build producing an invalid
# kernel/initrd path) boot()'s own argument-validation guards killed it
# outright before it could log anything itself -- either way, the real
# detail is in lease.log/failed-nodes.log, so don't assert a specific cause
# here that might be wrong.
if [[ -s "$target_out" ]]; then
	read -r NODE_TARGET LEASE_TARGET < "$target_out"
else
	echo "FATAL: target failed to boot and no replacement is available -- see experiments/$EXP/lease.log and experiments/$EXP/failed-nodes.log" >&2
fi
for i in "${!DRIVER_BOOT_OUTS[@]}"; do
	if [[ -s "${DRIVER_BOOT_OUTS[$i]}" ]]; then
		read -r node lease < "${DRIVER_BOOT_OUTS[$i]}"
		NODE_DRIVERS[$i]="$node"
		LEASE_DRIVERS[$i]="$lease"
	else
		echo "FATAL: driver slot $i failed to boot and no replacement is available -- see experiments/$EXP/lease.log and experiments/$EXP/failed-nodes.log" >&2
		NODE_DRIVERS[$i]=""
		LEASE_DRIVERS[$i]=""
	fi
done
rm -f "${BOOT_OUTS[@]}"

# Still inside experiments/$EXP here: any node that DID boot successfully
# needs cleanup() (console/yar teardown) before its lease is released, same
# as boot_or_replace does internally for a node it discards -- _release_all
# (the EXIT trap) releases the leases below but doesn't call cleanup()
# itself, since it assumes run() already did as part of normal completion,
# which isn't true on this failure path.
if [[ $BOOT_FAILED -ne 0 ]]; then
	[[ -n "$LEASE_TARGET" ]] && cleanup "$NODE_TARGET"
	for i in "${!LEASE_DRIVERS[@]}"; do
		[[ -n "${LEASE_DRIVERS[$i]}" ]] && cleanup "${NODE_DRIVERS[$i]}"
	done
	popd > /dev/null
	exit 1
fi
popd > /dev/null

echo "Running experiment, output: experiments/$EXP/run.log"
set -x

run "$SRC" "$NODE_TARGET" "/srv/tftp" "$TARGET_IP" "${NODE_DRIVERS[*]}" "${DRIVER_IPS[*]}" > "$RUN_LOG" 2>&1
RUN_RET=$?
set +x
[[ $RUN_RET -ne 0 ]] && echo "run failed, see experiments/$EXP/run.log" >&2

plot
