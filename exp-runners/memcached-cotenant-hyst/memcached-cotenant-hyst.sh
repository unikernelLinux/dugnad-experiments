#!/bin/bash

EXP_NAME="memcached-cotenant-hyst"

# Sweep the steal hold-down window (asymmetric scale hysteresis) under the
# co-tenant oscillating anti-phase load, to find where it best damps the
# core-ownership sawtooth without hurting throughput/latency.
#
# Upcall only -- steal_hold_ns (debugfs: upcall/steal_hold_ns) throttles ONLY
# the cross-app steal (release) path; growth is never throttled ("up like
# rockets, down like feathers"). 0 = original eager behavior (the A/B against
# which every nonzero window is compared). Everything else (two co-resident
# instances, the anti-phase GPareto load wave, ownership sampling) is inherited
# unchanged from memcached-cotenant -- that's what generates the thrash this
# window is meant to damp.
SYSTEMS=("upcall")
declare -A SYSTEM_IMAGE=(
	["upcall"]="upcall"
)
declare -A SYSTEM_CPU_MODE=(
	["upcall"]="none"
)

KEYSPACE=500000
UPDATE_FRAC=0.2
# fb_key/fb_value/fb_ia are mutilate's built-in Facebook ETC trace
# distributions (Atikoglu et al., SIGMETRICS 2012) -- a real, citable trace
# rather than ad-hoc sizes, and specifically required for the load-varying
# mechanism below (it manipulates the interarrival generator as a GPareto,
# which fb_ia is and exponential is not).
KEYSIZE="fb_key"
VALUESIZE="fb_value"
IADIST="fb_ia"

# Baseline target QPS (-q) for each instance's master -- this is the WAVE'S
# MIDPOINT, not its peak (the "add" mechanism below moves shape symmetrically
# above/below fb_ia's baseline shape, and since scale is fixed at connection
# setup, achieved QPS scales linearly with (1-shape), making the wave
# symmetric around TARGET_QPS in QPS-space too). Must be nonzero or lambda=0
# disables the GPareto interarrival dist entirely (see Connection ctor),
# breaking the live "add" shape-delta mechanism below.
#
# True anti-phase (B(t) = -A(t) around this midpoint, see below) means the
# COMBINED total across both instances is constant at exactly 2*TARGET_QPS
# at every point in the wave, not just at the midpoint -- the ramp only
# redistributes load between A and B, it never changes the aggregate. Set
# so that total lands at 1.2M: the memcached (single-app) experiment put
# this fleet's (fc430) own latency-spike/saturation point at ~1.1-1.2M QPS,
# and the cotenant experiments' total demand shouldn't exceed what a single
# instance alone already struggles with, 2026-10-01.
#   TARGET_QPS = 1,200,000 / 2 = 600,000
# Per-instance peak/trough still follow from H (SHAPE_RAMP_STEPS*
# SHAPE_DELTA/2 = 0.45, shape swings to 0.154971 +/- 0.45): peak/TARGET_QPS
# = (1-shape_min)/(1-shape_init) ~= 1.5325, so peak ~= 920K, trough ~=
# 1.2M - 920K ~= 280K. Recompute if H changes.
TARGET_QPS=600000

# Time-varying load via the mutilate `variable-load` branch's monloop
# console: each agent reads "add <shape_delta>\n" from stdin and applies it
# to its connections' GPareto interarrival shape. See oscillate() below.
# Trapezoid, not a pure triangle: SHAPE_RAMP_STEPS to climb/descend +
# SHAPE_DWELL_STEPS held flat at the peak/trough, not an instant reversal.
# B is phase-shifted from A by half a period -- true anti-phase (B(t) =
# -A(t) exactly, verified numerically) -- so A's peak lines up with B's
# trough and vice versa, deliberately maximizing the moments where one
# instance is starving for cores while the other is idle-ish: that's the
# scenario that most directly tests whether upcall will actually hand a
# majority of cores to whichever instance needs it, which a quarter-period
# offset (used previously) diluted by having both instances at similar
# demand much of the time. oscillate() recenters the wave on baseline
# (ranging -H to +H) specifically so a phase shift preserves the same
# peak/trough for both instances (a one-sided pulse from 0 would NOT --
# confirmed this the hard way: an earlier version of this design did
# exactly that, and A/B silently had different peak/trough despite looking
# "offset" at a glance).
#
# SHAPE_DELTA is NOT calibrated for QPS-swing magnitude (TODO(calibration):
# drive one agent by hand, watch `display`'s output). It IS bounded by a
# real constraint: GPareto has no finite mean for shape >= 1 (confirmed
# 2026-08-29 -- this caused a ~15-30x A-vs-B throughput asymmetry on real
# hardware). fb_ia's baseline shape is 0.154971; H = SHAPE_RAMP_STEPS *
# SHAPE_DELTA / 2 = 0.45 keeps shape in ~[-0.30, 0.60] -- SHAPE_DWELL_STEPS
# holds at that same extremum longer, it doesn't push past it.
SHAPE_DELTA=0.075
SHAPE_INTERVAL=10
SHAPE_RAMP_STEPS=12
SHAPE_DWELL_STEPS=2

# Whole number of up-down cycles fitting in BENCH_TIME, so cumulative shape
# returns to baseline each iteration (agents persist across iterations).
SHAPE_CYCLE_STEPS=$(( (SHAPE_RAMP_STEPS + SHAPE_DWELL_STEPS) * 2 ))

# Steps B lags behind A (half period -- anti-phase).
PHASE_OFFSET_STEPS=$((SHAPE_CYCLE_STEPS / 2))

# Long enough for several full oscillation cycles.
BENCH_TIME=$((SHAPE_INTERVAL * SHAPE_CYCLE_STEPS * 4))

SHAPE_TOTAL_STEPS=$(( (BENCH_TIME / SHAPE_INTERVAL / SHAPE_CYCLE_STEPS) * SHAPE_CYCLE_STEPS ))

# Sample interval (s) for cpu-sample.sh: per-instance CPU time and real
# request counts (memcached's own "stats" cmd_get+cmd_set) on the target.
CPU_SAMPLE_INTERVAL=2

# Steal hold-down windows to sweep, in nanoseconds. 0 = eager (original
# behavior, the baseline for the sweep). The rest span roughly the transient-
# idle gap (~µs) up to the load-change timescale (~10s SHAPE_INTERVAL), so we
# expect the sawtooth to shrink as the window rises, then throughput to fall
# once the window is long enough to starve a genuinely-busy co-tenant of cores.
# Each value is a full reboot + oscillating run (~BENCH_TIME each), so keep the
# list short; edit to refine once the knee is bracketed.
ITERS="0 100000 250000 500000 1000000"

# Ports the two co-resident memcached instances listen on.
MC_PORT_A=11211
MC_PORT_B=11212

# Mutilate cluster, split into two independent sub-clusters (one per
# instance) so each gets its own master + agents: node-drivers/driver-ips
# passed in from run-one.sh (num-drivers, default 4) are balanced by
# thread count into the two pools (see balance_threads() below). Bump
# run-one.sh's num-drivers if two nodes per instance isn't enough load
# once this is running for real.
#
# TOTAL_AGENT_THREADS is sized to the QPS EACH instance actually needs
# (TARGET_QPS=600K per pool), not to the recruited hardware's raw core
# count: each agent thread opens DRIVER_CONNS connections, and at ~9470
# qps/closed-loop-connection (measured on this hardware, see
# memcached.sh), the theoretical minimum is (600K/9470/8) ~= 8 threads;
# 10 gives a round number with ~25% headroom. Split evenly across
# however many agents are actually in each pool via even_split()
# (common/inventory.sh) -- using each node's full driver_threads()
# instead massively over-provisions connections on an FC830 (176 threads
# from a single agent alone).
TOTAL_AGENT_THREADS=20
DRIVER_CONNS=4

# Where common/driver/build.sh places its output (relative to repo root).
DRIVER_BUILD="build/$EXP_NAME/driver"

# numa_balancing=disable: automatic NUMA balancing's periodic per-thread
# page-protection scan + TLB shootdown (task_numa_work) causes a lock/IPI
# pileup under a many-threaded server (memcached, 20+ threads) taking a very
# high packet rate -- confirmed via soft-lockup traces (multiple CPUs stuck
# across task_numa_work/change_protection, the TLB-shootdown IPI wait, and
# unrelated socket-wait-queue/TCP paths that got caught behind it) on a real
# hung run, 2026-08-28. Not an upcall issue -- none of the stuck CPUs were
# executing upcall code. Disabling it removes the trigger entirely.
TARGET_KARGS="bnx2x.num_queues=20 sfc.rss_cpus=20 intel_idle.max_cstate=0 processor.max_cstate=0 file-max=16384 numa_balancing=disable"
DRIVER_KARGS="bnx2x.num_queues=20 sfc.rss_cpus=20 file-max=16384"

build() {
	local base=$1

	rm -Rf $DRIVER_BUILD

	# Build images. Cache keys cover everything that actually determines
	# each output (see common/buildcache.sh): linux/ is a plain nested
	# clone, gitignored by $base's own .gitignore, so it needs its own
	# repo_state_hash rather than relying on $base's diff/status to see
	# into it.
	pushd $base
	local vanilla_sha upcalls_sha kernel_key baseline_key upcall_key
	vanilla_sha=$(git -C memcached/memcached rev-parse vanilla)
	upcalls_sha=$(git -C memcached/memcached rev-parse upcalls)
	kernel_key=$(cache_key "$(repo_state_hash .)" "$(repo_state_hash linux)")
	baseline_key=$(cache_key "$kernel_key" "$vanilla_sha" baseline)
	upcall_key=$(cache_key "$kernel_key" "$upcalls_sha" upcall)

	if cache_get "$kernel_key" vmlinuz && cache_get "$baseline_key" memcached-baseline-initrd.cpio.gz; then
		echo "build cache hit: kernel + baseline initrd"
	else
		rm -f vmlinuz upcall-initrd.cpio.gz memcached-baseline-initrd.cpio.gz
		autoreconf -i
		./configure \
			--with-program=memcached
		pushd memcached
		make stamp-memcached-dir
		pushd memcached
		git checkout vanilla
		autoreconf -i
		popd
		popd
		make clean
		make -j$(nproc) vmlinuz
		make upcall-initrd.cpio.gz
		mv upcall-initrd.cpio.gz memcached-baseline-initrd.cpio.gz
		cache_put "$kernel_key" vmlinuz
		cache_put "$baseline_key" memcached-baseline-initrd.cpio.gz
	fi

	if cache_get "$upcall_key" memcached-upcall-initrd.cpio.gz; then
		echo "build cache hit: upcall initrd"
	else
		rm -f memcached-upcall-initrd.cpio.gz
		autoreconf -i
		./configure \
			--with-program=memcached \
			--enable-libupcall
		pushd memcached
		rm stamp-initrd data.tar.gz
		pushd memcached
		git checkout upcalls
		autoreconf -i
		rm -f memcached *.o
		popd
		popd
		make init-clean
		make upcall-initrd.cpio.gz
		mv upcall-initrd.cpio.gz memcached-upcall-initrd.cpio.gz
		cache_put "$upcall_key" memcached-upcall-initrd.cpio.gz
	fi
	popd

	# Build mutilate — the binary is picked up by the driver initramfs build below.
	pushd exp-runners/$EXP_NAME
	if [ ! -d mutilate ]; then
		git clone https://github.com/unikernelLinux/mutilate.git
	fi
	pushd mutilate
	# Pull every time, not just on first clone -- an existing checkout was
	# silently going stale (e.g. missing a zeromq fix pushed upstream).
	# mutilate_key's repo_state_hash includes any local uncommitted diff,
	# so this experiment's own locally-patched clone gets its own cache
	# entry instead of colliding with the other experiments' unpatched
	# ones.
	git pull
	local mutilate_key
	mutilate_key=$(cache_key "$(repo_state_hash .)")
	if cache_get "$mutilate_key" mutilate; then
		echo "build cache hit: mutilate"
	else
		scons -c
		scons
		cache_put "$mutilate_key" mutilate
	fi
	popd
	popd

	# Stage client binaries for the driver initramfs, then build it.
	# common/driver/build.sh builds its own kernel from the same
	# $base/linux + $base/savedconfig as the target kernel above (same
	# inputs -- kernel_key applies here too) plus packages the mutilate
	# binary into an initramfs; cached wholesale as a black box, keyed on
	# everything that determines its two output files.
	mkdir -p $DRIVER_BUILD/app
	cp exp-runners/$EXP_NAME/mutilate/mutilate $DRIVER_BUILD/app/
	local driver_recipe_hash driver_key
	driver_recipe_hash=$(sha256sum common/driver/build.sh common/driver/init common/driver/buildinitrd.sh | sha256sum | cut -d' ' -f1)
	driver_key=$(cache_key "$kernel_key" "$mutilate_key" "$driver_recipe_hash")
	if cache_get "${driver_key}-vmlinuz" "$DRIVER_BUILD/driver-vmlinuz" && cache_get "${driver_key}-initrd" "$DRIVER_BUILD/driver-initrd.cpio.gz"; then
		echo "build cache hit: driver kernel + initrd"
	else
		common/driver/build.sh $DRIVER_BUILD
		[ -f "$DRIVER_BUILD/driver-vmlinuz" ] && cache_put "${driver_key}-vmlinuz" "$DRIVER_BUILD/driver-vmlinuz"
		[ -f "$DRIVER_BUILD/driver-initrd.cpio.gz" ] && cache_put "${driver_key}-initrd" "$DRIVER_BUILD/driver-initrd.cpio.gz"
	fi

	if [ ! -f $DRIVER_BUILD/driver-vmlinuz ] || [ ! -f $DRIVER_BUILD/driver-initrd.cpio.gz ]; then
		echo "Driver build failed: missing output files" >&2
		exit 1
	fi

	if [ ! -f $base/vmlinuz ] || [ ! -f $base/memcached-baseline-initrd.cpio.gz ] || [ ! -f $base/memcached-upcall-initrd.cpio.gz ]; then
		echo "Upcall kernel build failed: missing output files" >&2
		exit 1
	fi

	# Copy the kernel/initrds out of the shared $base tree into this
	# experiment's own build/$EXP_NAME/ -- target_boot_args()/run()'s
	# internal reboot loop read from here instead of $base directly, so a
	# later experiment's build (which mutates $base in place) can safely
	# run while this one is still booting/rebooting.
	mkdir -p "build/$EXP_NAME"
	cp $base/vmlinuz "build/$EXP_NAME/vmlinuz"
	cp $base/memcached-baseline-initrd.cpio.gz "build/$EXP_NAME/memcached-baseline-initrd.cpio.gz"
	cp $base/memcached-upcall-initrd.cpio.gz "build/$EXP_NAME/memcached-upcall-initrd.cpio.gz"
}

# driver_boot_args / target_boot_args
#
# Called by run-one.sh, after build() has finished, to get this experiment's
# boot() arguments for its generic replace-on-failure initial provisioning
# boot of every driver slot and the (single, shared) target. Set as globals
# (rather than echoed) since kargs contains spaces and would not survive a
# read/word-split round trip. Both sub-clusters share the same driver image.
driver_boot_args() {
	DRIVER_BOOT_KERNEL=$(realpath $DRIVER_BUILD/driver-vmlinuz)
	DRIVER_BOOT_INITRD=$(realpath $DRIVER_BUILD/driver-initrd.cpio.gz)
	DRIVER_BOOT_LABEL="${EXP_NAME}-driver"
	DRIVER_BOOT_KARGS="$DRIVER_KARGS"
	DRIVER_BOOT_AFFINITY=""
	DRIVER_BOOT_MARKER="DRIVER READY"
}

target_boot_args() {
	local base=$1
	TARGET_BOOT_KERNEL="$(pwd)/build/$EXP_NAME/vmlinuz"
	TARGET_BOOT_INITRD="$(pwd)/build/$EXP_NAME/memcached-${SYSTEM_IMAGE[${SYSTEMS[0]}]}-initrd.cpio.gz"
	TARGET_BOOT_LABEL="$EXP_NAME"
	TARGET_BOOT_KARGS="$TARGET_KARGS"
	TARGET_BOOT_AFFINITY="1"
	TARGET_BOOT_MARKER=""
}

# _pty_send console log cmd marker [timeout]
#
# Writes cmd to the PTY at console (appending a completion echo), then waits
# up to timeout seconds for "marker_0" to appear in log (exit code 0 means
# the remote command succeeded).  Returns non-zero on timeout or failure.
_pty_send() {
	local console=$1 log=$2 cmd=$3 marker=$4 timeout=${5:-120}
	printf '%s\necho %s_$?\n' "$cmd" "$marker" > "$console"
	# -f/--foreground: keeps the wrapped command in this script's process
	# group instead of timeout's default isolated one, so Ctrl-C at the
	# terminal actually reaches it instead of being silently swallowed.
	timeout -f "$timeout" bash -c "(tail -F --lines=0 '$log' &) | grep -q '${marker}_0'"
}

# _core_groups target_ssh half_physical -> sets COREGROUP_A / COREGROUP_B
#
# Reads the target's CPU topology and splits *whole physical cores* (not a
# naive logical-CPU range) into two disjoint, sibling-aware groups, keyed by
# (socket, core_id) -- core_id alone is NOT unique across sockets (it
# commonly restarts at 0 per socket), so the old core_id-only keying merged
# same-numbered cores from different sockets into one bucket, badly
# undercounting distinct cores. Confirmed on real hardware (2026-09-06):
# instance B was capped at ~2 cores for an entire run instead of half the
# machine. Splitting each socket's own core list in half (instead of the
# global list) also fixes the separate NUMA confound this baseline already
# had (one instance getting an entire dedicated socket) -- both instances
# now get an equal share of every socket, regardless of core_id numbering
# or how logical CPU numbers are laid out across sockets.
_core_groups() {
	local target_ssh=$1 half_physical=$2
	local topo
	topo=$($target_ssh "for c in /sys/devices/system/cpu/cpu[0-9]*; do echo \"\$(basename \$c | sed 's/cpu//') \$(cat \$c/topology/core_id) \$(cat \$c/topology/physical_package_id)\"; done")

	local groups
	groups=$(echo "$topo" | awk '
		{ cpu=$1; core=$2; sock=$3; key = sock SUBSEP core
		  if (!(key in seen)) {
		    seen[key]=1
		    order[sock, cnt[sock]++] = key
		    if (!(sock in sock_seen)) { sock_seen[sock]=1; sock_order[nsocks++]=sock }
		  }
		  group[key] = (key in has_cpu ? group[key] "," : "") cpu
		  has_cpu[key] = 1
		}
		END {
		  outA=""; outB=""
		  for (si=0; si<nsocks; si++) {
		    sock = sock_order[si]
		    n = cnt[sock]
		    half = int(n/2)
		    for (i=0;i<half;i++) { key=order[sock,i]; outA = outA (outA?",":"") group[key] }
		    for (i=half;i<n;i++) { key=order[sock,i]; outB = outB (outB?",":"") group[key] }
		  }
		  print outA
		  print outB
		}')
	COREGROUP_A=$(echo "$groups" | sed -n '1p')
	COREGROUP_B=$(echo "$groups" | sed -n '2p')

	local count_a count_b
	count_a=$(echo "$COREGROUP_A" | tr ',' '\n' | grep -c .)
	count_b=$(echo "$COREGROUP_B" | tr ',' '\n' | grep -c .)
	if [ "$count_a" -ne "$half_physical" ] || [ "$count_b" -ne "$half_physical" ]; then
		echo "WARNING: _core_groups gave A=$count_a B=$count_b cores, expected $half_physical each -- topology assumption may not hold on this node" >&2
	fi
}

run() {
	local base=$1
	# Read from this experiment's own build/$EXP_NAME/ copy, not $base
	# directly -- $base may be concurrently mutated by a later
	# experiment's build while this run() is still rebooting.
	local kernel_build_dir
	kernel_build_dir=$(realpath "build/$EXP_NAME")
	local node_target=$2
	local tftp=$3
	local target_ip=$4
	local node_drivers=($5)
	local driver_ips=($6)

	# Split the already-leased-and-booted drivers into two independent
	# sub-clusters, one per memcached instance, balanced by total thread
	# count (not node count -- the driver pool is a heterogeneous mix of
	# FC430/FC830 core counts, so a plain half/half count split can give
	# one pool far more aggregate capacity than the other). Group 0 of
	# each is that instance's mutilate master; the rest are its agents.
	local balance
	balance=$(balance_threads "${node_drivers[@]}")
	local drivers_a=($(sed -n '1p' <<< "$balance"))
	local drivers_b=($(sed -n '2p' <<< "$balance"))
	local ips_a=() ips_b=() node
	for node in "${drivers_a[@]}"; do ips_a+=("$(node_field "$node" ip_address)"); done
	for node in "${drivers_b[@]}"; do ips_b+=("$(node_field "$node" ip_address)"); done

	# Each pool's own agents' -T, split evenly out of TOTAL_AGENT_THREADS
	# (see above) rather than each node's own driver_threads() hardware
	# count. One entry per agent (excludes each pool's own master).
	local agent_thread_shares_a=() agent_thread_shares_b=()
	[ "${#drivers_a[@]}" -gt 1 ] && agent_thread_shares_a=($(even_split "$TOTAL_AGENT_THREADS" $((${#drivers_a[@]} - 1))))
	[ "${#drivers_b[@]}" -gt 1 ] && agent_thread_shares_b=($(even_split "$TOTAL_AGENT_THREADS" $((${#drivers_b[@]} - 1))))

	# Query hardware properties of the target node from nodes.csv.
	local total_logical_cpus
	total_logical_cpus=$(node_field "$node_target" cpus)
	local server_threads
	server_threads=$(server_threads "$node_target")
	local half_physical=$(( server_threads / 2 ))
	local node_mem_mb
	node_mem_mb=$(node_field "$node_target" memory_mb)
	local server_mem=$(( node_mem_mb * 80 / 100 ))
	local instance_mem=$(( server_mem / 2 ))
	local cgroup_quota_us=$(( (total_logical_cpus / 2) * 100000 ))
	# cpu.max.burst: lets a cgroup bank *its own* previously-unused quota
	# from earlier periods and spend it later to briefly exceed cpu.max --
	# NOT the same as "use idle cores elsewhere" (cpu.max is a hard ceiling
	# regardless of system-wide idleness; there's no cgroup-CPU-controller
	# setting for that). Starting value, unmeasured -- see if it changes
	# anything before treating 100ms as calibrated.
	local cgroup_burst_us=100000

	echo "Target $node_target: ${total_logical_cpus} logical CPUs (${server_threads} physical), ${node_mem_mb} MB RAM"

	local target_ssh="sshpass -p root ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@${target_ip}"

	# Resolved before the pushd below changes cwd -- same pattern plot()
	# uses for plot.py.
	local cpu_sample_script core_sample_script
	cpu_sample_script=$(realpath exp-runners/$EXP_NAME/cpu-sample.sh)
	core_sample_script=$(realpath exp-runners/$EXP_NAME/core-sample.sh)

	mkdir -p experiments/$EXP_NAME
	pushd experiments/$EXP_NAME

	if [ "${#drivers_a[@]}" -eq 0 ] || [ "${#drivers_b[@]}" -eq 0 ]; then
		echo "FATAL: one of the two sub-clusters has no drivers, cannot run both instances" >&2
		popd
		return 1
	fi

	local master_ip_a="${ips_a[0]}"
	local master_ip_b="${ips_b[0]}"

	# Persistent per-agent FIFO + backgrounded ssh (not nohup'd -- monloop
	# needs a live stdin for "add"/"display"). ctl_fds_a[idx]/ctl_ssh_pids_a
	# etc are indexed by idx = driver-array-position - 1 (index 0 = master).
	local agent_flags_a="" agent_flags_b=""
	local ctl_fds_a=() ctl_fds_b=() ctl_fifos_a=() ctl_fifos_b=() ctl_ssh_pids_a=() ctl_ssh_pids_b=()

	# Starts/restarts one agent at (sub, idx) -> ip, closing its old fd first
	# if any. Used for initial startup and for replacing a crashed agent.
	_start_agent() {
		local sub=$1 idx=$2 ip=$3
		local fifo="ctl-${sub}-${idx}"
		local -n fds="ctl_fds_${sub}" pids="ctl_ssh_pids_${sub}" fifos="ctl_fifos_${sub}" shares="agent_thread_shares_${sub}"
		if [ -n "${fds[$idx]:-}" ]; then
			local fd=${fds[$idx]}
			exec {fd}>&- 2>/dev/null
		fi
		rm -f "$fifo"
		mkfifo "$fifo"
		# No --binary here: agents never read their own command-line binary
		# flag when serving a benchmark round -- prep_agent() broadcasts a
		# fresh options_t (including .binary) from the MASTER on every
		# single mutilate invocation, so these same persistent agents
		# correctly follow whichever protocol each round's master
		# invocation uses.
		sshpass -p root ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@${ip} \
			"ulimit -n 65536; mutilate -T ${shares[$idx]} -c $DRIVER_CONNS -A > /tmp/mutilate-agent.log 2>&1" \
			< "$fifo" &
		pids[$idx]=$!
		exec {fd}> "$fifo"
		fds[$idx]=$fd
		fifos[$idx]=$fifo
	}

	# Restarts any agent whose local ssh reader has died (e.g. a crashed
	# mutilate agent) -- called at the top of every iteration attempt so a
	# crash invalidates/retries that run without permanently losing a driver.
	_replace_dead_agents() {
		for ((i = 0; i < ${#ctl_ssh_pids_a[@]}; i++)); do
			kill -0 "${ctl_ssh_pids_a[$i]}" 2>/dev/null ||
				_start_agent a "$i" "${ips_a[$((i + 1))]}"
		done
		for ((i = 0; i < ${#ctl_ssh_pids_b[@]}; i++)); do
			kill -0 "${ctl_ssh_pids_b[$i]}" 2>/dev/null ||
				_start_agent b "$i" "${ips_b[$((i + 1))]}"
		done
	}

	for ((i = 1; i < ${#drivers_a[@]}; i++)); do
		_start_agent a $((i - 1)) "${ips_a[$i]}"
		agent_flags_a+=" -a ${ips_a[$i]}"
	done
	for ((i = 1; i < ${#drivers_b[@]}; i++)); do
		_start_agent b $((i - 1)) "${ips_b[$i]}"
		agent_flags_b+=" -a ${ips_b[$i]}"
	done

	# Closes every control fd, kills the backgrounded ssh-to-agent
	# processes, and removes the fifo files.
	_cleanup_agent_control() {
		for fd in "${ctl_fds_a[@]}" "${ctl_fds_b[@]}"; do
			exec {fd}>&- 2>/dev/null
		done
		for pid in "${ctl_ssh_pids_a[@]}" "${ctl_ssh_pids_b[@]}"; do
			kill "$pid" 2>/dev/null
		done
		rm -f "${ctl_fifos_a[@]}" "${ctl_fifos_b[@]}"
	}

	# Direction (+1 ramp up / 0 dwell / -1 ramp down) of the trapezoid wave
	# at step index s -- s=0 is the start of an up-ramp: SHAPE_RAMP_STEPS of
	# +1, then SHAPE_DWELL_STEPS of 0 (holding flat at the peak),
	# SHAPE_RAMP_STEPS of -1, then SHAPE_DWELL_STEPS of 0 (holding flat at
	# the trough). Negative s (used to look up B's phase-shifted position
	# before step 0) wraps via a shifted modulo rather than bash's
	# truncating "%", which would otherwise give the wrong phase for
	# negative s.
	_dir_at() {
		local s=$1
		local m=$(( ((s % SHAPE_CYCLE_STEPS) + SHAPE_CYCLE_STEPS) % SHAPE_CYCLE_STEPS ))
		if [ "$m" -lt "$SHAPE_RAMP_STEPS" ]; then
			echo 1
		elif [ "$m" -lt "$((SHAPE_RAMP_STEPS + SHAPE_DWELL_STEPS))" ]; then
			echo 0
		elif [ "$m" -lt "$((SHAPE_RAMP_STEPS * 2 + SHAPE_DWELL_STEPS))" ]; then
			echo -1
		else
			echo 0
		fi
	}

	# Sends each sub-cluster's agents an "add" step per tick: A follows the
	# square wave directly, B follows the same wave but PHASE_OFFSET_STEPS
	# behind (see the design note above SHAPE_DELTA). The caller starts this
	# in the background right before each iteration's timed benchmark calls
	# and waits for it to finish alongside them -- SHAPE_TOTAL_STEPS is
	# sized so it naturally completes within BENCH_TIME at net-zero
	# cumulative shift for both A and B (a phase-shifted copy of a
	# sum-zero-per-period wave still sums to zero over whole periods; see
	# the constant's definition for why that matters).
	oscillate() {
		# Recenter both instances on -H before the timed loop starts, so the
		# wave ranges -H..+H instead of a one-sided 0..2H pulse (see the
		# design note above SHAPE_RAMP_STEPS -- this is what makes A and B
		# actually share the same peak/trough). A starts at -H directly; B
		# additionally gets "primed" through PHASE_OFFSET_STEPS of its own
		# pre-history (_dir_at at negative indices, already wraparound-safe)
		# to reach ITS correct starting phase before the synchronized loop.
		# The leading sleep matches the main loop's per-step cadence, giving
		# agent connections time to exist before any "add" is sent -- a bare
		# instant send here would silently no-op against an empty connection
		# list (see AppData::increment_iagen_shape).
		sleep "$SHAPE_INTERVAL"
		local H neg_h
		H=$(awk -v r="$SHAPE_RAMP_STEPS" -v d="$SHAPE_DELTA" 'BEGIN{printf "%.6f", r*d/2}')
		neg_h=$(awk -v h="$H" 'BEGIN{printf "%.6f", -h}')
		for fd in "${ctl_fds_a[@]}" "${ctl_fds_b[@]}"; do echo "add $neg_h" >&$fd; done
		local k prime_dir prime_delta
		for ((k = -PHASE_OFFSET_STEPS; k < 0; k++)); do
			# Negated: W(-lag) = W(0) - sum(dir_at(k)*delta for k in -lag..-1),
			# not +sum -- verified this sign against the explicit W(s)
			# formula after an initial (wrong) same-sign version failed a
			# direct simulation.
			prime_dir=$(_dir_at "$k")
			prime_delta=$(awk -v d="$prime_dir" -v s="$SHAPE_DELTA" 'BEGIN{printf "%.6f", -d*s}')
			for fd in "${ctl_fds_b[@]}"; do echo "add $prime_delta" >&$fd; done
		done

		local step=0
		while [ "$step" -lt "$SHAPE_TOTAL_STEPS" ]; do
			sleep "$SHAPE_INTERVAL"
			local dir_a dir_b delta_a delta_b
			dir_a=$(_dir_at "$step")
			dir_b=$(_dir_at $((step - PHASE_OFFSET_STEPS)))
			# SHAPE_DELTA is fractional (must be, now that the shape=1
			# correctness boundary rules out integer-only steps -- see
			# SHAPE_DELTA's definition) -- bash's $(( )) is integer-only,
			# so the multiply has to happen outside it.
			delta_a=$(awk -v d="$dir_a" -v s="$SHAPE_DELTA" 'BEGIN{printf "%.6f", d*s}')
			delta_b=$(awk -v d="$dir_b" -v s="$SHAPE_DELTA" 'BEGIN{printf "%.6f", d*s}')
			for fd in "${ctl_fds_a[@]}"; do echo "add $delta_a" >&$fd; done
			for fd in "${ctl_fds_b[@]}"; do echo "add $delta_b" >&$fd; done
			step=$((step + 1))
		done
	}

	local ssh_a="sshpass -p root ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@${master_ip_a}"
	local ssh_b="sshpass -p root ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@${master_ip_b}"

	for system in "${SYSTEMS[@]}"; do
		local image="${SYSTEM_IMAGE[$system]}"
		local cpu_mode="${SYSTEM_CPU_MODE[$system]}"
		local initrd="$kernel_build_dir/memcached-${image}-initrd.cpio.gz"

		local mc_threads=$server_threads
		[ "$cpu_mode" == "static" ] || [ "$cpu_mode" == "cgroup" ] && mc_threads=$half_physical

		# Each pool's own memcached instance -c must cover only that pool's
		# own master -C override plus TOTAL_AGENT_THREADS*DRIVER_CONNS,
		# plus a buffer of 3*mc_threads for memcached's own per-thread fd
		# usage -- pool A's mutilate cluster never talks to pool B's
		# instance -- then *2: memcached sets its OWN process open-files
		# rlimit to exactly -c (confirmed via /proc/<pid>/limits) and
		# separately zeroes its listen backlog forever
		# (do_accept_new_conns(false) -> listen(fd,0), never re-enabled
		# under sustained load) the moment accept() hits EMFILE -- so -c
		# needs real headroom beyond the raw count, not just enough to
		# cover it exactly. 2x was sufficient empirically (2026-10-15);
		# drain-looping accept() to EAGAIN (already fixed in vanilla
		# memcached.c) alone did not fix this, since EMFILE is a
		# different error entirely.
		local mc_conns_a=$(( (DRIVER_CONNS + TOTAL_AGENT_THREADS * DRIVER_CONNS + 3 * mc_threads) * 2 ))
		local mc_conns_b=$(( (DRIVER_CONNS + TOTAL_AGENT_THREADS * DRIVER_CONNS + 3 * mc_threads) * 2 ))

		# -b sized to each pool's own mc_conns -- memcached's listen()
		# backlog has to absorb that pool's whole mutilate cluster opening
		# connections at once when a round starts; confirmed via
		# /proc/net/netstat's ListenOverflows/ListenDrops on the target
		# that the default backlog (1024) was overflowing. somaxconn_min
		# (below) is the single shared net.core.somaxconn value both
		# instances need, raised to cover whichever pool's backlog is larger.
		local mc_args_a="-u root -t ${mc_threads} -m ${instance_mem} -p ${MC_PORT_A} -c ${mc_conns_a} -b ${mc_conns_a} -o no_maxconns_fast"
		local mc_args_b="-u root -t ${mc_threads} -m ${instance_mem} -p ${MC_PORT_B} -c ${mc_conns_b} -b ${mc_conns_b} -o no_maxconns_fast"
		local somaxconn_min=$(( mc_conns_a > mc_conns_b ? mc_conns_a : mc_conns_b ))

		for iter in $ITERS; do
			local fin=1
			while [ "$fin" != "0" ]; do
				# The target already booted successfully once (run-one.sh's
				# initial provisioning boot); a reboot failing here means the
				# hardware regressed mid-experiment, not a bad initial lease
				# -- so this is fatal, not something to retry or replace.
				if ! boot "$node_target" "$tftp" "$kernel_build_dir/vmlinuz" "$initrd" \
					"$EXP_NAME" "$TARGET_KARGS" "1"; then
					echo "$(date -u +%FT%TZ) node=$node_target boot_log=boot-${node_target}.log" >> failed-nodes.log
					echo "FATAL: $node_target failed to reboot for system=$system iter=$iter after booting successfully before -- likely hardware failure, aborting." >&2
					_cleanup_agent_control
					for d in "${drivers_a[@]}" "${drivers_b[@]}"; do cleanup "$d"; done
					popd
					exit 1
				fi

				_replace_dead_agents

				local target_console="console-$node_target"
				local target_log="boot-$node_target.log"

				local launch_a="ulimit -n 65536; memcached $mc_args_a &"
				local launch_b="ulimit -n 65536; memcached $mc_args_b &"
				if [ "$cpu_mode" == "static" ]; then
					_core_groups "$target_ssh" "$half_physical"
					launch_a="ulimit -n 65536; taskset -c $COREGROUP_A memcached $mc_args_a &"
					launch_b="ulimit -n 65536; taskset -c $COREGROUP_B memcached $mc_args_b &"
				fi

				# Queue and IRQ setup; must follow any change to the online CPUs.
				_pty_send "$target_console" "$target_log" \
					"/exp/net-affinity.sh" "NETAFF_${system}_${iter}" 60 &&
				_pty_send "$target_console" "$target_log" "echo $somaxconn_min > /proc/sys/net/core/somaxconn" "SOMAXCONN_${system}_${iter}" 10
				local mc_ret=$?
				if [ "$mc_ret" -eq "0" ]; then
					_pty_send "$target_console" "$target_log" "$launch_a" "MC_A_${system}_${iter}" 30
					mc_ret=$?
				fi
				if [ "$mc_ret" -eq "0" ]; then
					_pty_send "$target_console" "$target_log" "$launch_b" "MC_B_${system}_${iter}" 30
					mc_ret=$?
				fi

				if [ "$mc_ret" -ne "0" ]; then
					fin=$mc_ret
				else
					# Needed regardless of cpu_mode now -- also used below to
					# point cpu-sample.sh (CPU-allocation-over-time
					# instrumentation) at the right processes.
					local pid_a pid_b
					pid_a=$($target_ssh "pgrep -f 'memcached.*-p ${MC_PORT_A}'")
					pid_b=$($target_ssh "pgrep -f 'memcached.*-p ${MC_PORT_B}'")

					# The target reboots every iteration (see the boot call
					# above), so cpu-sample.sh has to be re-copied fresh each
					# time too -- nothing scp'd to the target persists across
					# a reboot.
					sshpass -p root scp -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
						"$cpu_sample_script" "root@${target_ip}:/tmp/cpu-sample.sh"
					if [ "$system" == "upcall" ]; then
						sshpass -p root scp -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
							"$core_sample_script" "root@${target_ip}:/tmp/core-sample.sh"
					fi

					# The swept parameter: this run's steal hold-down window.
					# $iter holds the ns value (see ITERS). debugfs mount is
					# idempotent (repeated for core-sample below).
					$target_ssh "mount -t debugfs none /sys/kernel/debug 2>/dev/null; echo $iter > /sys/kernel/debug/upcall/steal_hold_ns; echo 1 > /sys/kernel/debug/upcall/steal_age"

					if [ "$cpu_mode" == "cgroup" ]; then
						$target_ssh "mount -t cgroup2 none /sys/fs/cgroup 2>/dev/null; \
							echo +cpu > /sys/fs/cgroup/cgroup.subtree_control 2>/dev/null; \
							mkdir -p /sys/fs/cgroup/mc0 /sys/fs/cgroup/mc1; \
							echo '$cgroup_quota_us 100000' > /sys/fs/cgroup/mc0/cpu.max; \
							echo '$cgroup_quota_us 100000' > /sys/fs/cgroup/mc1/cpu.max; \
							echo $cgroup_burst_us > /sys/fs/cgroup/mc0/cpu.max.burst; \
							echo $cgroup_burst_us > /sys/fs/cgroup/mc1/cpu.max.burst; \
							echo $pid_a > /sys/fs/cgroup/mc0/cgroup.procs; \
							echo $pid_b > /sys/fs/cgroup/mc1/cgroup.procs"
					fi

					# Populate each instance's keyspace from its own master
					# only (no agents attached, so it isn't redundantly
					# reloaded on every agent) -- once per boot, not per
					# protocol below: ascii/binary are just wire encodings
					# of the same SET/GET commands, the stored data is
					# identical either way.
					$ssh_a "ulimit -n 65536; mutilate --binary -s ${target_ip}:${MC_PORT_A} -T $(driver_threads "${drivers_a[0]}") -c 1 -d 64 --keysize=$KEYSIZE --valuesize=$VALUESIZE -r $KEYSPACE --loadonly"
					local load_ret_a=$?
					$ssh_b "ulimit -n 65536; mutilate --binary -s ${target_ip}:${MC_PORT_B} -T $(driver_threads "${drivers_b[0]}") -c 1 -d 64 --keysize=$KEYSIZE --valuesize=$VALUESIZE -r $KEYSPACE --loadonly"
					local load_ret_b=$?

					if [ "$load_ret_a" -eq "0" ] && [ "$load_ret_b" -eq "0" ]; then
						fin=0
						# Compare ascii vs binary wire protocol -- modern
						# literature reports binary as significantly faster
						# client/server-side; this is the upcall-relevant
						# question of whether that gap changes under upcall
						# vs baseline. Results kept separate via the
						# ${protocol} filename component below.
						for protocol in "ascii" "binary"; do
							local protocol_flag=""
							[ "$protocol" == "binary" ] && protocol_flag="--binary"

							# Two independent, concurrent mutilate runs — one per
							# instance/port — so each reports its own throughput
							# and latency. A single mutilate run spanning both
							# servers would aggregate stats and hide whether one
							# instance's load is affecting the other, which is
							# the whole point of this experiment.
							#
							# The phase-shifted oscillation between A and B comes
							# from oscillate() sending "add" steps to each
							# sub-cluster's agents -- start it right before the
							# timed benchmark calls and wait for it alongside them.
							#
							# -D bounds the master's own open-loop request depth.
							# -d also sets every AGENT's depth: prep_agent() ships
							# the master's options.depth to agents before applying
							# -D's override (mutilate.cc ~342 vs ~376). -d 8 is a
							# conservative, unverified value -- -d 64 segfaulted
							# an agent on real hardware; root cause not found.
							oscillate &
							local osc_pid=$!

							# Also polls each instance's real cmd_get+cmd_set via
							# its memcached "stats" response -- ground truth,
							# unlike the .stats files (master's -Q side channel
							# only). See cpu-sample.sh.
							$target_ssh "nohup bash /tmp/cpu-sample.sh $pid_a $pid_b $MC_PORT_A $MC_PORT_B $CPU_SAMPLE_INTERVAL < /dev/null > /tmp/cpu-${system}-${iter}-${protocol}.stats 2>&1 &"

							# Per-core upcall manager ownership over time -- only
							# meaningful under upcall. mgr ids reset on reboot and
							# A launches before B, so lower id = A (see core-sample.sh).
							if [ "$system" == "upcall" ]; then
								$target_ssh "mount -t debugfs none /sys/kernel/debug 2>/dev/null; nohup bash /tmp/core-sample.sh $CPU_SAMPLE_INTERVAL < /dev/null > /tmp/core-${iter}-${protocol}.stats 2>&1 &"
							fi

							$ssh_b "ulimit -n 65536; mutilate $protocol_flag -s ${target_ip}:${MC_PORT_B} -q $TARGET_QPS -D 32 -d 8 -C $DRIVER_CONNS $agent_flags_b -u $UPDATE_FRAC -i $IADIST --keysize=$KEYSIZE --valuesize=$VALUESIZE -r $KEYSPACE --time=$BENCH_TIME -Q 1000 --noload --save=/tmp/mutilate-${system}-${iter}-${protocol}-b.stats > /tmp/mutilate-${system}-${iter}-${protocol}-b.out 2>&1" &
							local bench_b_pid=$!

							$ssh_a "ulimit -n 65536; mutilate $protocol_flag -s ${target_ip}:${MC_PORT_A} -q $TARGET_QPS -D 32 -d 8 -C $DRIVER_CONNS $agent_flags_a -u $UPDATE_FRAC -i $IADIST --keysize=$KEYSIZE --valuesize=$VALUESIZE -r $KEYSPACE --time=$BENCH_TIME -Q 1000 --noload --save=/tmp/mutilate-${system}-${iter}-${protocol}-a.stats > /tmp/mutilate-${system}-${iter}-${protocol}-a.out 2>&1"
							local fin_a=$?

							wait $bench_b_pid
							local fin_b=$?

							kill "$osc_pid" 2>/dev/null
							wait "$osc_pid" 2>/dev/null
							$target_ssh "pkill -f cpu-${system}-${iter}-${protocol}.stats" 2>/dev/null
							if [ "$system" == "upcall" ]; then
								$target_ssh "pkill -f core-${iter}-${protocol}.stats" 2>/dev/null
								# Age-at-steal histogram for this window (its first
								# line echoes the steal_hold_ns actually in effect --
								# built-in verification that the knob was applied).
								$target_ssh "cat /sys/kernel/debug/upcall/steal_age > /tmp/steal-age-${iter}-${protocol}.txt"
							fi

							fin=$fin_a
							[ "$fin" -eq "0" ] && fin=$fin_b
							[ "$fin" -ne "0" ] && break
						done
					else
						fin=1
					fi
				fi

				for protocol in "ascii" "binary"; do
					if [ "$fin" -eq "0" ]; then
						for suffix in "a.stats" "a.out"; do
							sshpass -p root scp \
								-o StrictHostKeyChecking=no \
								-o UserKnownHostsFile=/dev/null \
								"root@${master_ip_a}:/tmp/mutilate-${system}-${iter}-${protocol}-${suffix}" \
								"mutilate-${system}-${iter}-${protocol}-${suffix}"
							fin=$?
							[ "$fin" -ne "0" ] && break
						done
					fi
					if [ "$fin" -eq "0" ]; then
						for suffix in "b.stats" "b.out"; do
							sshpass -p root scp \
								-o StrictHostKeyChecking=no \
								-o UserKnownHostsFile=/dev/null \
								"root@${master_ip_b}:/tmp/mutilate-${system}-${iter}-${protocol}-${suffix}" \
								"mutilate-${system}-${iter}-${protocol}-${suffix}"
							fin=$?
							[ "$fin" -ne "0" ] && break
						done
					fi
					if [ "$fin" -eq "0" ]; then
						sshpass -p root scp \
							-o StrictHostKeyChecking=no \
							-o UserKnownHostsFile=/dev/null \
							"root@${target_ip}:/tmp/cpu-${system}-${iter}-${protocol}.stats" \
							"cpu-${system}-${iter}-${protocol}.stats"
						fin=$?
					fi
					if [ "$fin" -eq "0" ] && [ "$system" == "upcall" ]; then
						sshpass -p root scp \
							-o StrictHostKeyChecking=no \
							-o UserKnownHostsFile=/dev/null \
							"root@${target_ip}:/tmp/core-${iter}-${protocol}.stats" \
							"core-${iter}-${protocol}.stats"
						fin=$?
					fi
					if [ "$fin" -eq "0" ] && [ "$system" == "upcall" ]; then
						sshpass -p root scp \
							-o StrictHostKeyChecking=no \
							-o UserKnownHostsFile=/dev/null \
							"root@${target_ip}:/tmp/steal-age-${iter}-${protocol}.txt" \
							"steal-age-${iter}-${protocol}.txt"
						fin=$?
					fi
				done

				sleep 5
				cleanup "$node_target"
			done
		done
	done

	_cleanup_agent_control
	for d in "${drivers_a[@]}" "${drivers_b[@]}"; do
		cleanup "$d"
	done
	cleanup "$node_target"
	popd
}

plot() {
	script=$(realpath exp-runners/$EXP_NAME/plot.py)
	pushd experiments/$EXP_NAME
	python3 ${script}
	popd
}

$(return >/dev/null 2>&1)

if [ "$?" -ne "0" ]; then
	build $1
	run $1 $2 $3 $4 $5 $6
	plot
fi
