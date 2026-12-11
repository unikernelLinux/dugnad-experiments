#!/bin/bash

if [[ -z $1 || -z $2 || -z $3 ]]; then
	echo "Missing required argument"
	echo "Usage:"
	echo "    $0 exp-name target-node /path/to/dugnad/source [num-drivers]"
	exit 1
fi
EXP=$1
NODE_TARGET=$2
SRC=$3
NUM_DRIVERS=${4:-1}

source common/baremetal-runner.sh
source common/inventory.sh
source common/buildcache.sh
cache_clear
source common/perf.sh

source config.sh
source exp-runners/$EXP/$EXP.sh

mkdir -p "experiments/$EXP"
BUILD_LOG="$(pwd)/experiments/$EXP/build.log"
BOOT_LOG="$(pwd)/experiments/$EXP/boot.log"
RUN_LOG="$(pwd)/experiments/$EXP/run.log"
FAILURE_LOG="$(pwd)/experiments/$EXP/failed-nodes.log"

# Stops the shared yar console multiplexer, however far the script got --
# installed as an EXIT trap as early as possible so a Ctrl-C during the
# boot phase doesn't leak a stray yar process. There are no leases to
# release anymore (nodes are permanently owned), so this is the only
# cleanup an early exit still needs.
_stop_yar_on_exit() {
	pushd "experiments/$EXP" > /dev/null 2>&1 && { stop_yar; popd > /dev/null; }
}
trap _stop_yar_on_exit EXIT

echo "Target node: $NODE_TARGET. Checking out $NUM_DRIVERS driver(s) (any type) from $NODES_CSV."
echo "  build output: experiments/$EXP/build.log"

build "$SRC" > "$BUILD_LOG" 2>&1 &
BUILD_PID=$!

if ! require_node "$NODE_TARGET"; then
	wait "$BUILD_PID"
	exit 1
fi

# Each driver slot is checked out with a growing exclude list (target +
# every driver picked so far) so two slots can't land on the same physical
# node -- there's no external lock to prevent that anymore.
CHECKOUT_EXCLUDE="$NODE_TARGET"
NODE_DRIVERS=()
for ((i = 0; i < NUM_DRIVERS; i++)); do
	node=$(checkout_node "" "$CHECKOUT_EXCLUDE")
	if [[ $? -ne 0 ]]; then
		echo "FATAL: no driver node available for driver slot $i" >&2
		wait "$BUILD_PID"
		exit 1
	fi
	NODE_DRIVERS+=("$node")
	CHECKOUT_EXCLUDE="$CHECKOUT_EXCLUDE $node"
done

TARGET_IP=$(node_field "$NODE_TARGET" ip_address)
DRIVER_IPS=()
for node in "${NODE_DRIVERS[@]}"; do
	DRIVER_IPS+=("$(node_field "$node" ip_address)")
done

wait "$BUILD_PID"; BUILD_RET=$?
if [[ $BUILD_RET -ne 0 ]]; then
	echo "build failed, see experiments/$EXP/build.log" >&2
	exit 1
fi

echo "Target: $NODE_TARGET ($TARGET_IP)"
for i in "${!NODE_DRIVERS[@]}"; do
	echo "Driver $i: ${NODE_DRIVERS[$i]} (${DRIVER_IPS[$i]})"
done

# Boot everything -- target and every driver slot -- in parallel. The
# target (pinned by name for reproducibility) uses boot_once, fatal with no
# replacement on failure; drivers use boot_or_replace's discard-and-replace
# with any free node. init() starts the shared yar console multiplexer as a
# persistent daemon before any of these boots begin, so there's no ordering
# constraint between them.
driver_boot_args
target_boot_args "$SRC"

pushd "experiments/$EXP" > /dev/null
init

BOOT_PIDS=() BOOT_OUTS=()

target_out=$(mktemp)
boot_once "$NODE_TARGET" "$FAILURE_LOG" \
	"/srv/tftp" "$TARGET_BOOT_KERNEL" "$TARGET_BOOT_INITRD" "$TARGET_BOOT_LABEL" \
	"$TARGET_BOOT_KARGS" "$TARGET_BOOT_AFFINITY" "$TARGET_BOOT_MARKER" \
	> "$target_out" 2>> "$BOOT_LOG" &
BOOT_PIDS+=($!); BOOT_OUTS+=("$target_out")

DRIVER_BOOT_OUTS=()
reset_replacement_claims "$FAILURE_LOG"
for ((i = 0; i < NUM_DRIVERS; i++)); do
	out=$(mktemp)
	boot_or_replace "" "${NODE_DRIVERS[$i]}" "$CHECKOUT_EXCLUDE" "$FAILURE_LOG" \
		"/srv/tftp" "$DRIVER_BOOT_KERNEL" "$DRIVER_BOOT_INITRD" "$DRIVER_BOOT_LABEL" \
		"$DRIVER_BOOT_KARGS" "$DRIVER_BOOT_AFFINITY" "$DRIVER_BOOT_MARKER" \
		> "$out" 2>> "$BOOT_LOG" &
	BOOT_PIDS+=($!); BOOT_OUTS+=("$out")
	DRIVER_BOOT_OUTS+=("$out")
done

BOOT_FAILED=0
for pid in "${BOOT_PIDS[@]}"; do
	wait "$pid" || BOOT_FAILED=1
done

# An empty $out here means the boot failed outright -- the real detail is
# in boot.log/failed-nodes.log, so don't assert a specific cause here that
# might be wrong. The target (boot_once) is never replaced on failure, so
# NODE_TARGET itself never changes here; drivers (boot_or_replace) may have
# swapped in a replacement, so their IPs still need re-reading below.
if [[ -s "$target_out" ]]; then
	TARGET_IP=$(node_field "$NODE_TARGET" ip_address)
else
	echo "FATAL: target ($NODE_TARGET) failed to boot -- see experiments/$EXP/boot.log and experiments/$EXP/failed-nodes.log" >&2
fi
for i in "${!DRIVER_BOOT_OUTS[@]}"; do
	if [[ -s "${DRIVER_BOOT_OUTS[$i]}" ]]; then
		NODE_DRIVERS[$i]=$(< "${DRIVER_BOOT_OUTS[$i]}")
		DRIVER_IPS[$i]=$(node_field "${NODE_DRIVERS[$i]}" ip_address)
	else
		echo "FATAL: driver slot $i failed to boot and no replacement is available -- see experiments/$EXP/boot.log and experiments/$EXP/failed-nodes.log" >&2
		NODE_DRIVERS[$i]=""
	fi
done
rm -f "${BOOT_OUTS[@]}"

# Guard: one node in two slots starts two mutilate agents on it and hangs
# the master.
DUP_NODES=$(duplicate_nodes "$NODE_TARGET" "${NODE_DRIVERS[@]}")
if [[ -n "$DUP_NODES" ]]; then
	echo "FATAL: node assigned to more than one slot: $DUP_NODES" >&2
	BOOT_FAILED=1
fi

# Still inside experiments/$EXP here: any node that DID boot successfully
# needs cleanup() (console/yar teardown) before we give up.
if [[ $BOOT_FAILED -ne 0 ]]; then
	[[ -n "$NODE_TARGET" ]] && cleanup "$NODE_TARGET"
	for i in "${!NODE_DRIVERS[@]}"; do
		[[ -n "${NODE_DRIVERS[$i]}" ]] && cleanup "${NODE_DRIVERS[$i]}"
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
