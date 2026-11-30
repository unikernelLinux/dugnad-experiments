#!/bin/bash

if [[ -z $1 || -z $2 || -z $3 ]]; then
	echo "Missing required argument"
	echo "Usage:"
	echo "    $0 exp-list target-node /path/to/upcall/source [num-drivers]"
	echo "    exp-list: comma-separated experiment names, or 'all' for every exp-runners/ entry"
	exit 1
fi
EXP_LIST=$1
NODE_TARGET=$2
SRC=$3
NUM_DRIVERS=${4:-1}

if [[ "$EXP_LIST" == "all" ]]; then
	EXPS=($(ls exp-runners))
else
	IFS=',' read -r -a EXPS <<< "$EXP_LIST"
fi

source common/baremetal-runner.sh
source common/inventory.sh
source common/buildcache.sh
cache_clear
source common/perf.sh
source config.sh

# _cleanup_on_exit is shared across every experiment in this run (that's the
# whole point of this script), so this only runs once, at the very end or on
# fatal abort, unlike run-one.sh's per-experiment version. CURRENT_EXP (set
# at the top of each loop iteration, cleared once that experiment's own
# stop_yar below has run) is a safety net for Ctrl-C/abort mid-experiment --
# the normal-completion path already stops each experiment's own yar
# instance itself, since init()/boot()/cleanup() all scope their state
# (yar.pid, console-*, boot-*.log) to that experiment's own
# experiments/$EXP directory. BUILD_PIPELINE_PID is the background job
# building every experiment after the first (see below) -- killed here too
# so Ctrl-C/abort doesn't leave it running after hardware has been given up.
# There are no leases to release anymore (nodes are permanently owned).
CURRENT_EXP="" BUILD_PIPELINE_PID=""
_cleanup_on_exit() {
	[[ -n "$BUILD_PIPELINE_PID" ]] && kill "$BUILD_PIPELINE_PID" 2>/dev/null
	[[ -n "$CURRENT_EXP" ]] && pushd "experiments/$CURRENT_EXP" > /dev/null 2>&1 && { stop_yar; popd > /dev/null; }
}
trap _cleanup_on_exit EXIT

echo "Target node: $NODE_TARGET. Checking out $NUM_DRIVERS driver(s) (any type) from $NODES_CSV, shared across ${#EXPS[@]} experiment(s): ${EXPS[*]}"

# exp[0]'s own build overlaps with checkout, same as run-one.sh --
# backgrounded before the checkout_node calls below, waited for alongside
# them. Needs exp[0]'s script sourced (and its experiment dir/log path set
# up) first.
EXP0="${EXPS[0]}"
mkdir -p "experiments/$EXP0"
EXP0_BUILD_LOG="$(pwd)/experiments/$EXP0/build.log"
source "exp-runners/$EXP0/$EXP0.sh"
echo "  building $EXP0... (experiments/$EXP0/build.log)"
build "$SRC" > "$EXP0_BUILD_LOG" 2>&1 &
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

wait "$BUILD_PID"; EXP0_BUILD_RET=$?
[[ $EXP0_BUILD_RET -ne 0 ]] && echo "  $EXP0: build failed, see experiments/$EXP0/build.log" >&2

echo "Target: $NODE_TARGET ($TARGET_IP)"
for i in "${!NODE_DRIVERS[@]}"; do
	echo "Driver $i: ${NODE_DRIVERS[$i]} (${DRIVER_IPS[$i]})"
done

# Builds are always sequential (never two at once -- every build() mutates
# the shared $SRC tree, and common/driver/build.sh's own $LINUX_SRC, in
# place), but as soon as exp[0]'s own build attempt is done (succeeded or
# not -- a later experiment doesn't depend on exp[0] specifically building
# cleanly), kick off ALL remaining experiments' builds in one background
# pipeline so they happen back-to-back while exp[0] (and later, each
# subsequent experiment) boots/runs/plots -- not just one experiment
# prefetched ahead. Each pipeline build signals completion via a marker
# file, consumed in the main loop below.
if [[ ${#EXPS[@]} -gt 1 ]]; then
	(
		for ((pipe_idx = 1; pipe_idx < ${#EXPS[@]}; pipe_idx++)); do
			PIPE_EXP="${EXPS[$pipe_idx]}"
			mkdir -p "experiments/$PIPE_EXP"
			source "exp-runners/$PIPE_EXP/$PIPE_EXP.sh"
			if build "$SRC" > "experiments/$PIPE_EXP/build.log" 2>&1; then
				touch "experiments/$PIPE_EXP/.build-ok"
			else
				touch "experiments/$PIPE_EXP/.build-failed"
			fi
		done
	) &
	BUILD_PIPELINE_PID=$!
fi

SKIPPED_EXPS=() NOT_ATTEMPTED=() FATAL_ABORT=0

for ((exp_idx = 0; exp_idx < ${#EXPS[@]}; exp_idx++)); do
	EXP="${EXPS[$exp_idx]}"
	CURRENT_EXP="$EXP"
	echo "=== $EXP ==="
	source "exp-runners/$EXP/$EXP.sh"

	mkdir -p "experiments/$EXP"
	BUILD_LOG="$(pwd)/experiments/$EXP/build.log"
	BOOT_LOG="$(pwd)/experiments/$EXP/boot.log"
	RUN_LOG="$(pwd)/experiments/$EXP/run.log"
	FAILURE_LOG="$(pwd)/experiments/$EXP/failed-nodes.log"

	if [[ "$exp_idx" -eq 0 ]]; then
		# Already built above (overlapped with checkout) -- nothing to wait
		# for here.
		BUILD_RET=$EXP0_BUILD_RET
	else
		# Built by the background pipeline started above, right after
		# exp[0]'s own build finished -- wait for its per-experiment marker
		# instead of assuming it's already done by the time we get here.
		echo "  waiting for background build... (experiments/$EXP/build.log)"
		while [[ ! -e "experiments/$EXP/.build-ok" && ! -e "experiments/$EXP/.build-failed" ]]; do
			sleep 5
		done
		if [[ -e "experiments/$EXP/.build-failed" ]]; then
			BUILD_RET=1
		else
			BUILD_RET=0
		fi
		rm -f "experiments/$EXP/.build-ok" "experiments/$EXP/.build-failed"
	fi

	if [[ "$BUILD_RET" -ne 0 ]]; then
		echo "  $EXP: build failed, see experiments/$EXP/build.log -- skipping, keeping hardware for the rest of the list" >&2
		SKIPPED_EXPS+=("$EXP")
		CURRENT_EXP=""
		continue
	fi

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

	# An empty $out for the target (boot_once, never replaced) or a driver
	# (boot_or_replace exhausted) means there's nothing left to boot the
	# rest of the list on either, so this aborts the whole remaining batch,
	# unlike an ordinary build/run failure below.
	#
	# boot_or_replace may have swapped in a replacement driver node on a
	# boot failure, so driver IPs still need re-reading below; the target
	# is pinned by name and never changes here.
	if [[ -s "$target_out" ]]; then
		TARGET_IP=$(node_field "$NODE_TARGET" ip_address)
	else
		echo "  $EXP: target ($NODE_TARGET) failed to boot -- see experiments/$EXP/boot.log and experiments/$EXP/failed-nodes.log" >&2
	fi
	for i in "${!DRIVER_BOOT_OUTS[@]}"; do
		if [[ -s "${DRIVER_BOOT_OUTS[$i]}" ]]; then
			NODE_DRIVERS[$i]=$(< "${DRIVER_BOOT_OUTS[$i]}")
			DRIVER_IPS[$i]=$(node_field "${NODE_DRIVERS[$i]}" ip_address)
		else
			echo "  $EXP: driver slot $i failed to boot and no replacement is available -- see experiments/$EXP/boot.log and experiments/$EXP/failed-nodes.log" >&2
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

	if [[ $BOOT_FAILED -ne 0 ]]; then
		[[ -n "$NODE_TARGET" ]] && cleanup "$NODE_TARGET"
		for i in "${!NODE_DRIVERS[@]}"; do
			[[ -n "${NODE_DRIVERS[$i]}" ]] && cleanup "${NODE_DRIVERS[$i]}"
		done
		stop_yar
		popd > /dev/null
		CURRENT_EXP=""
		NOT_ATTEMPTED=("${EXPS[@]:$((exp_idx + 1))}")
		echo "FATAL: failed to boot the shared target/drivers for $EXP -- aborting, not attempting: ${NOT_ATTEMPTED[*]}" >&2
		FATAL_ABORT=1
		break
	fi
	popd > /dev/null

	echo "  running... (experiments/$EXP/run.log)"
	set -x
	run "$SRC" "$NODE_TARGET" "/srv/tftp" "$TARGET_IP" "${NODE_DRIVERS[*]}" "${DRIVER_IPS[*]}" > "$RUN_LOG" 2>&1
	RUN_RET=$?
	set +x
	if [[ $RUN_RET -ne 0 ]]; then
		echo "  $EXP: run failed, see experiments/$EXP/run.log -- continuing to the next experiment" >&2
		SKIPPED_EXPS+=("$EXP")
	fi

	plot

	# Each experiment's yar instance is scoped to its own experiments/$EXP
	# directory (see init()'s comment in common/baremetal-runner.sh) --
	# torn down here so it doesn't linger across the rest of the list.
	pushd "experiments/$EXP" > /dev/null 2>&1 && { stop_yar; popd > /dev/null; }
	CURRENT_EXP=""
done

if [[ $FATAL_ABORT -ne 0 ]]; then
	echo "Not attempted: ${NOT_ATTEMPTED[*]}" >&2
	exit 1
fi
if [[ ${#SKIPPED_EXPS[@]} -ne 0 ]]; then
	echo "Failed: ${SKIPPED_EXPS[*]}" >&2
	exit 1
fi
