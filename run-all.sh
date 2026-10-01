#!/bin/bash

if [[ -z $1 || -z $2 || -z $3 || -z $4 || -z $5 || -z $6 ]]; then
	echo "Missing required argument"
	echo "Usage:"
	echo "    $0 exp-list target-class driver-class /path/to/upcall/source target-ip driver-ip [num-drivers]"
	echo "    exp-list: comma-separated experiment names, or 'all' for every exp-runners/ entry"
	exit 1
fi
EXP_LIST=$1
TARGET_CLASS=$2
DRIVER_CLASS=$3
SRC=$4
TARGET_IP=$5
DRIVER_IP=$6
NUM_DRIVERS=${7:-1}

if [[ "$EXP_LIST" == "all" ]]; then
	EXPS=($(ls exp-runners))
else
	IFS=',' read -r -a EXPS <<< "$EXP_LIST"
fi

source common/baremetal-runner.sh
source common/esi-lease.sh
source common/perf.sh
source config.sh

# Auto-increment driver IPs from the last octet of DRIVER_IP, one per driver
# -- shared across every experiment below, computed once since the number
# of leased drivers is fixed for the whole run.
IFS='.' read -r -a _ip_octets <<< "$DRIVER_IP"
DRIVER_IPS=()
for ((i = 0; i < NUM_DRIVERS; i++)); do
	DRIVER_IPS+=("${_ip_octets[0]}.${_ip_octets[1]}.${_ip_octets[2]}.$((_ip_octets[3] + i))")
done

BAD_NODES=$(grep -v '^\s*#' "$(dirname "$0")/bad-nodes.txt" 2>/dev/null | xargs)

# _release_all releases the target/driver leases -- shared across every
# experiment in this run (that's the whole point of this script), so this
# only runs once, at the very end or on fatal abort, unlike run-one.sh's
# per-experiment version. CURRENT_EXP (set at the top of each loop
# iteration, cleared once that experiment's own stop_yar below has run) is
# a safety net for Ctrl-C/abort mid-experiment -- the normal-completion
# path already stops each experiment's own yar instance itself, since
# init()/boot()/cleanup() all scope their state (yar.pid, console-*,
# boot-*.log) to that experiment's own experiments/$EXP directory.
# BUILD_PIPELINE_PID is the background job building every experiment after
# the first (see below) -- killed here too so Ctrl-C/abort doesn't leave it
# running after the leases it was racing against have been released.
LEASE_TARGET="" LEASE_DRIVERS=() CURRENT_EXP="" BUILD_PIPELINE_PID=""
_release_all() {
	[[ -n "$BUILD_PIPELINE_PID" ]] && kill "$BUILD_PIPELINE_PID" 2>/dev/null
	[[ -n "$LEASE_TARGET" ]] && release_node "$LEASE_TARGET"
	for lease in "${LEASE_DRIVERS[@]}"; do [[ -n "$lease" ]] && release_node "$lease"; done
	[[ -n "$CURRENT_EXP" ]] && pushd "experiments/$CURRENT_EXP" > /dev/null 2>&1 && { stop_yar; popd > /dev/null; }
}
trap _release_all EXIT

echo "Leasing target ($TARGET_CLASS) and $NUM_DRIVERS driver(s) ($DRIVER_CLASS), shared across ${#EXPS[@]} experiment(s): ${EXPS[*]}"

# exp[0]'s own build overlaps with leasing, same as run-one.sh -- backgrounded
# before the lease_node calls below, waited for alongside them. Needs
# exp[0]'s script sourced (and its experiment dir/log path set up) first.
EXP0="${EXPS[0]}"
mkdir -p "experiments/$EXP0"
EXP0_BUILD_LOG="$(pwd)/experiments/$EXP0/build.log"
source "exp-runners/$EXP0/$EXP0.sh"
echo "  building $EXP0... (experiments/$EXP0/build.log)"
build "$SRC" > "$EXP0_BUILD_LOG" 2>&1 &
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
[[ $LEASE_FAILED -ne 0 ]] && cat "$LEASE_TARGET_ERR" >&2

NODE_DRIVERS=() LEASE_DRIVERS=()
for ((i = 0; i < NUM_DRIVERS; i++)); do
	node="" lease=""
	read -r node lease < "${DRIVER_OUTS[$i]}"
	NODE_DRIVERS+=("$node")
	LEASE_DRIVERS+=("$lease")
	[[ -z "$node" ]] && cat "${DRIVER_ERRS[$i]}" >&2
done
rm -f "${LEASE_OUTS[@]}" "${LEASE_ERRS[@]}" "${DRIVER_ERRS[@]}"

wait "$BUILD_PID"; EXP0_BUILD_RET=$?
[[ $EXP0_BUILD_RET -ne 0 ]] && echo "  $EXP0: build failed, see experiments/$EXP0/build.log" >&2

if [[ $LEASE_FAILED -ne 0 ]]; then
	# _release_all (the EXIT trap) releases whatever did succeed on the way
	# out -- nothing booted yet, so a bare exit is enough.
	echo "FATAL: failed to lease hardware, aborting" >&2
	exit 1
fi
echo "Target: $NODE_TARGET (lease: $LEASE_TARGET)"
for i in "${!NODE_DRIVERS[@]}"; do
	echo "Driver $i: ${NODE_DRIVERS[$i]} (lease: ${LEASE_DRIVERS[$i]})"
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
	LEASE_LOG="$(pwd)/experiments/$EXP/lease.log"
	RUN_LOG="$(pwd)/experiments/$EXP/run.log"
	FAILURE_LOG="$(pwd)/experiments/$EXP/failed-nodes.log"

	if [[ "$exp_idx" -eq 0 ]]; then
		# Already built above (overlapped with leasing) -- nothing to wait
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

	# Empty output here means boot_or_replace already exhausted the entire
	# resource class trying replacements internally -- not "this one node
	# was bad" (that case is already handled by boot_or_replace's own
	# retry), but "there is no hardware of this class left anywhere". That
	# can't be scoped to just this experiment: there's nothing left to boot
	# the rest of the list on either, so this aborts the whole remaining
	# batch, unlike an ordinary build/run failure below.
	if [[ -s "$target_out" ]]; then
		read -r NODE_TARGET LEASE_TARGET < "$target_out"
	else
		echo "  $EXP: target failed to boot and no replacement is available -- see experiments/$EXP/lease.log and experiments/$EXP/failed-nodes.log" >&2
	fi
	for i in "${!DRIVER_BOOT_OUTS[@]}"; do
		if [[ -s "${DRIVER_BOOT_OUTS[$i]}" ]]; then
			read -r node lease < "${DRIVER_BOOT_OUTS[$i]}"
			NODE_DRIVERS[$i]="$node"
			LEASE_DRIVERS[$i]="$lease"
		else
			echo "  $EXP: driver slot $i failed to boot and no replacement is available -- see experiments/$EXP/lease.log and experiments/$EXP/failed-nodes.log" >&2
			NODE_DRIVERS[$i]=""
			LEASE_DRIVERS[$i]=""
		fi
	done
	rm -f "${BOOT_OUTS[@]}"

	if [[ $BOOT_FAILED -ne 0 ]]; then
		[[ -n "$LEASE_TARGET" ]] && cleanup "$NODE_TARGET"
		for i in "${!LEASE_DRIVERS[@]}"; do
			[[ -n "${LEASE_DRIVERS[$i]}" ]] && cleanup "${NODE_DRIVERS[$i]}"
		done
		stop_yar
		popd > /dev/null
		CURRENT_EXP=""
		NOT_ATTEMPTED=("${EXPS[@]:$((exp_idx + 1))}")
		echo "FATAL: hardware exhausted while booting for $EXP -- aborting, not attempting: ${NOT_ATTEMPTED[*]}" >&2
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
