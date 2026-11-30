#!/bin/bash
# common/inventory.sh -- static hardware inventory, replacing ESI leasing.
#
# Nodes are now permanently owned (no lease to acquire/release) -- this file
# reads node facts out of nodes.csv (repo root) instead of calling
# `openstack esi offer ...`. OpenStack is still used for hardware control
# (console/reboot), unchanged in common/baremetal-runner.sh.

# Absolute at source time: several callers (exp-runner run() functions) use
# node_field/server_threads/driver_threads after a pushd into experiments/$EXP,
# where a relative "nodes.csv" would no longer resolve.
NODES_CSV="${NODES_CSV:-$(pwd)/nodes.csv}"

# node_field <node_name> <column>
#
# Header-aware lookup: prints the value of <column> for <node_name>'s row in
# NODES_CSV. Empty output (and no error) if the node or column isn't found.
node_field() {
	local node_name=$1 col=$2
	awk -F, -v node="$node_name" -v col="$col" '
		NR==1 { for (i=1;i<=NF;i++) if ($i==col) c=i; next }
		$1==node { print $c; exit }
	' "$NODES_CSV"
}

# checkout_node <node_type> [<exclude_node_names>]
#
# Finds the first NODES_CSV row matching <node_type> with status=ok, not in
# the space-separated <exclude_node_names>. An empty <node_type> matches any
# type (for callers like a mutilate driver that don't care what hardware
# they land on). <exclude_node_names> is purely for within-run
# double-booking/retry avoidance (e.g. a target already picked, or a node
# boot_or_replace already tried and discarded) -- bad hardware is already
# filtered via the status column, not a separate exclude list the way
# bad-nodes.txt used to work.
#
# On success prints "node_name" to stdout and returns 0. On failure prints a
# message to stderr and returns 1.
checkout_node() {
	local node_type=$1
	local exclude_node_names=${2:-}

	local name type status excluded ex
	while IFS=, read -r name type _ _ _ _ _ status _; do
		[[ "$name" == "node_name" ]] && continue
		[[ -n "$node_type" && "$type" != "$node_type" ]] && continue
		[[ "$status" != "ok" ]] && continue

		excluded=0
		for ex in $exclude_node_names; do
			[[ "$name" == "$ex" ]] && { excluded=1; break; }
		done
		[[ $excluded -eq 1 ]] && continue

		echo "$name"
		return 0
	done < "$NODES_CSV"

	echo "checkout_node: no free '${node_type:-any type}' nodes available in $NODES_CSV" >&2
	return 1
}

# require_node <node_name>
#
# Validates a node pinned by name (e.g. a reproducibility target) rather
# than picked via checkout_node: it must exist in NODES_CSV and not be
# status=bad. Unlike checkout_node, status="" (not yet reviewed/approved)
# is accepted -- the caller already made a deliberate choice of this exact
# node, so there's no pool to fall back to if it's merely unreviewed.
#
# Returns 0 if valid. On failure prints a message to stderr and returns 1.
require_node() {
	local node_name=$1
	local type status
	type=$(node_field "$node_name" node_type)
	if [[ -z "$type" ]]; then
		echo "require_node: '$node_name' not found in $NODES_CSV" >&2
		return 1
	fi
	status=$(node_field "$node_name" status)
	if [[ "$status" == "bad" ]]; then
		echo "require_node: '$node_name' is marked bad in $NODES_CSV" >&2
		return 1
	fi
	return 0
}

# server_threads <node_name>
#
# memcached worker thread count for a target node. nodes.csv's cpus field
# is the raw logical CPU count (includes hyperthreads), but experiment
# targets boot with hyperthreading disabled, so only half of it is real.
server_threads() {
	echo $(( $(node_field "$1" cpus) / 2 ))
}

# driver_threads <node_name>
#
# mutilate thread count for a driver node. Unlike server_threads, this is
# nodes.csv's cpus field unhalved: the driver initramfs's init script never
# disables hyperthreading (no nosmt, no smt/control write) the way the
# target does.
driver_threads() {
	node_field "$1" cpus
}

# total_connections <master_conns> <per_agent_conns> <mc_threads> <agent_node_name...>
#
# The value to pass memcached's own -c: <master_conns> (the master's own -C/
# --measure_connections override, which replaces its thread/connection
# calculation rather than adding to it) plus, for each agent node, that
# node's own thread count (driver_threads) times <per_agent_conns> --
# whatever -c each agent was actually launched with (mutilate's own default
# is 1 per thread if the caller never passed -c to the agent at all) --
# plus a buffer of 3 * <mc_threads> (the memcached instance's OWN worker
# thread count, i.e. whatever -t it's actually started with). The buffer is
# required, not just a safety margin: memcached sets its own process
# open-files rlimit to exactly -c regardless of the shell's ulimit
# (confirmed via /proc/<pid>/limits), so without headroom above the raw
# client-connection count it starves its own fd usage -- which scales with
# its thread count (2 fds/thread: epollfd + eventfd), hence the per-thread
# buffer rather than a flat constant.
total_connections() {
	local master_conns=$1 per_agent_conns=$2 mc_threads=$3
	shift 3
	local total=$master_conns node
	for node in "$@"; do
		total=$(( total + $(driver_threads "$node") * per_agent_conns ))
	done
	echo $(( total + 3 * mc_threads ))
}

# balance_threads <node_name...>
#
# Partitions the given driver nodes into two groups, printed as two lines
# (space-separated node names, group A then group B), balancing each
# group's total thread count (driver_threads) as evenly as possible --
# greedy longest-processing-time-first: nodes sorted by thread count
# descending, each assigned in turn to whichever group currently has the
# smaller running total. For the cotenant experiments' two independent
# memcached instances: an even split by node COUNT (the old approach)
# only produced even load when every driver was identical hardware: with
# the driver pool now a heterogeneous mix of FC430/FC830 core counts, a
# count-based half/half split can land one pool with far more aggregate
# capacity than the other.
balance_threads() {
	local node t
	local -a lines=()
	for node in "$@"; do
		t=$(driver_threads "$node")
		lines+=("$t $node")
	done
	local sum_a=0 sum_b=0
	local -a group_a=() group_b=()
	while read -r t node; do
		if [ "$sum_a" -le "$sum_b" ]; then
			group_a+=("$node")
			sum_a=$(( sum_a + t ))
		else
			group_b+=("$node")
			sum_b=$(( sum_b + t ))
		fi
	done < <(printf '%s\n' "${lines[@]}" | sort -rn)
	echo "${group_a[*]}"
	echo "${group_b[*]}"
}

# even_split <total> <count>
#
# Prints <count> integers (one line, space-separated) that sum exactly to
# <total>, distributed as evenly as possible -- the first (total % count)
# shares get one extra. For sizing a fixed total thread/connection budget
# (derived from the QPS actually needed, not from recruited hardware's
# raw core count) evenly across however many driver machines are in play.
even_split() {
	local total=$1 count=$2
	local base=$(( total / count )) extra=$(( total % count )) i
	local -a shares=()
	for ((i = 0; i < count; i++)); do
		if (( i < extra )); then
			shares+=($(( base + 1 )))
		else
			shares+=($base)
		fi
	done
	echo "${shares[*]}"
}

# set_rx_ring <ssh command> <entries>
#
# Sets eth0's receive ring on a node and checks the result. The driver
# restarts the interface, so the ssh session can hang: hence the timeouts.
set_rx_ring() {
	local node_ssh=$1 ring=$2
	timeout 30 $node_ssh "ethtool -G eth0 rx $ring" < /dev/null
	sleep 5
	timeout 30 $node_ssh "ethtool -g eth0" < /dev/null \
		| sed -n '/^Current/,$p' | grep -q "^RX:[[:space:]]*${ring}\$"
}

# weighted_split <total> <weight...>
#
# Prints one integer share per weight (one line, space-separated), in
# proportion to the weights. The shares sum exactly to <total>: the
# remainder after rounding down goes one each to the first shares.
weighted_split() {
	local total=$1; shift
	local sum=0 given=0 w i
	local -a shares=()
	for w in "$@"; do sum=$(( sum + w )); done
	for w in "$@"; do
		shares+=($(( total * w / sum )))
		given=$(( given + total * w / sum ))
	done
	for ((i = 0; given < total; i++, given++)); do
		shares[$i]=$(( shares[$i] + 1 ))
	done
	echo "${shares[*]}"
}

# boot_or_replace <node_type> <node_name> <in_use_node_names> <failure_log> <boot args...>
#
# Attempts to PXE-boot <node_name> via boot() (from
# common/baremetal-runner.sh, expected already sourced by the caller),
# passing <boot args...> straight through. On success, prints <node_name>
# (possibly a replacement, see below) to stdout and returns 0.
#
# On boot failure: logs one line to <failure_log>, cleans up, then checks
# out a fresh node of the same <node_type> -- excluding every node already
# tried this call AND every space-separated name in <in_use_node_names>
# (the target plus every other driver slot already claimed this run; we
# have no leasing layer anymore to enforce this for us, so the caller is
# responsible for passing its own complete in-use set). Repeats until a
# boot succeeds or checkout_node reports the type exhausted, in which case
# this returns 1.
#
# boot()'s own stdout must stay redirected here: every caller of
# boot_or_replace captures its entire stdout to parse the returned
# node_name line, and boot() prints several openstack console commands'
# output unredirected.
# replacement_claims_file <failure_log>
#
# Replacement nodes that boot_or_replace has taken in the current round of
# parallel boots. Lives next to the failure log.
replacement_claims_file() {
	echo "${1%/*}/replacement-claims.txt"
}

# reset_replacement_claims <failure_log>
#
# Call before each round of parallel boot_or_replace calls.
reset_replacement_claims() {
	: > "$(replacement_claims_file "$1")"
}

# duplicate_nodes <node_name...>
#
# Prints each non-empty name that occurs more than once.
duplicate_nodes() {
	printf '%s\n' "$@" | grep -v '^$' | sort | uniq -d
}

boot_or_replace() {
	local node_type=$1 node_name=$2 in_use_node_names=$3 failure_log=$4
	shift 4
	local tried_nodes="$in_use_node_names"

	while true; do
		if boot "$node_name" "$@" > /dev/null; then
			echo "$node_name"
			return 0
		fi

		echo "$(date -u +%FT%TZ) node=$node_name type=$node_type boot_log=boot-${node_name}.log" >> "$failure_log"
		echo "boot_or_replace: $node_name failed to boot, trying a replacement..." >&2
		cleanup "$node_name" > /dev/null
		tried_nodes="$tried_nodes $node_name"

		# Driver slots boot in parallel. Pick and record the replacement
		# under one lock, so two failed slots cannot take the same node.
		local claims
		claims=$(replacement_claims_file "$failure_log")
		node_name=$({
			flock 9
			pick=$(checkout_node "$node_type" "$tried_nodes $(tr '\n' ' ' < "$claims")") || exit 1
			echo "$pick" >> "$claims"
			echo "$pick"
		} 9>> "$claims")
		if [[ $? -ne 0 ]]; then
			echo "boot_or_replace: '$node_type' exhausted, no replacement available" >&2
			return 1
		fi
	done
}

# boot_once <node_name> <failure_log> <boot args...>
#
# Boots <node_name> via boot(), passing <boot args...> straight through.
# Unlike boot_or_replace, a boot failure is never retried or replaced with
# a different node -- for a node pinned by name (e.g. a reproducibility
# target), silently substituting a different one would defeat the purpose.
#
# On success prints <node_name> to stdout and returns 0. On failure logs
# one line to <failure_log>, cleans up, and returns 1 without printing
# anything (same stdout-redirection contract as boot_or_replace).
boot_once() {
	local node_name=$1 failure_log=$2
	shift 2

	if boot "$node_name" "$@" > /dev/null; then
		echo "$node_name"
		return 0
	fi

	echo "$(date -u +%FT%TZ) node=$node_name boot_log=boot-${node_name}.log" >> "$failure_log"
	cleanup "$node_name" > /dev/null
	return 1
}
