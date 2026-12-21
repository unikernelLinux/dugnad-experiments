#!/bin/bash
# Reserve the earliest free time slot on CloudLab, start an experiment from the
# profile in it, run the experiments, and terminate if all of them passed.
#
# Usage: schedule.sh <server type> <drivers> <parameter file or -> <experiment>...
#        <drivers> is type:count,type:count (for example xl170:9,m510:6). The
#        first type is also the type of the mutilate master and the jump node.
#        schedule.sh --run <name>      (systemd calls this at the start time)
#        schedule.sh --release <name>  (after a failed run: remove everything)
#
# START_AT in the environment (a time that date(1) reads, for example "16:15")
# sets the start time. Without it, the script tries a reservation from now,
# then from each full hour. The last time that it tries is the time slot that
# the CloudLab search offers.
#
# JUMP_TYPE in the environment sets the type of the jump node. Without it,
# the jump node has the first driver type.
#
# CLUSTER in the environment sets the cluster of all nodes (for example
# emulab.net). Without it, the cluster is utah.cloudlab.us.
#
# BUILD in the environment names a directory that cloudlab/build.sh made
# earlier: the run uses it, and there is no build of the current sources.
#
# RES_ID in the environment names a reservation that exists (for example after
# a timeout): no new one is made. Give the same START_AT as its start time.
#
# The parameter file goes to cloudlab/run.sh. SERVER_PORT in it sets the
# serverPort parameter of the profile. SERVER_LINK_SPEED and MASTER_LINK_SPEED
# in it set serverSpeed and masterSpeed, and MASTERS sets masters (the number
# of drivers that get masterSpeed): the profile requests the speed that
# run.sh checks.
#
# The run uses a new ssh key, made here and deleted after a successful run.
# A systemd user timer starts the run. If a run fails, the experiment and the
# reservation stay for diagnosis until CloudLab expires them.
# Each run has its own ssh config and manifest in cloudlab/scheduled/, so runs
# can overlap.
set -eE
trap 'echo "schedule.sh stopped at line $LINENO: $BASH_COMMAND" >&2' ERR
PROJECT=Kairos
PROFILE=memcached-dry
CLUSTER=${CLUSTER:-utah.cloudlab.us}
export PORTAL_HTTP=https://boss.emulab.net:43794
export PATH=$HOME/.local/bin:$PATH
# CloudLab needs more than the default 30 s to make a reservation. After a
# timeout the reservation can exist anyway.
portal-cli() { command portal-cli --timeout 300 "$@"; }

# portal-cli exit status 1 is no answer (timeout); 244 and up is HTTP 5xx.
# Other failures are an answer from CloudLab.
no_answer() { [ "$1" -eq 1 ] || [ "$1" -ge 244 ]; }

# api <portal-cli arguments>: only for calls that are safe to repeat.
api() {
	local n rc
	for n in 1 2 3 4 5; do
		portal-cli "$@" && return
		rc=$?
		no_answer $rc || return $rc
		echo "$(date -u +%FT%TZ) no answer from CloudLab for '$1 $2' (try $n of 5)" >&2
		[ $n -eq 5 ] || sleep 60
	done
	return $rc
}

cd "$(dirname "$0")/.."
PORTAL_TOKEN=$(cat ~/.config/cloudlab/token)
export PORTAL_TOKEN
state_dir=$PWD/cloudlab/scheduled
units=~/.config/systemd/user

# field <name>: read one top-level field of the JSON on stdin
# (empty if there is no JSON or no such field)
field() { python3 -c 'import json, sys
try: v = json.load(sys.stdin).get(sys.argv[1])
except Exception: v = None
print("" if v is None else v)' "$1"; }

run() {
	source "$state_dir/$1.env"
	local status e dir failed=0 param_arg=()
	export SSH_CONFIG=$state_dir/$NAME.ssh_config
	[ "$PARAMS" != - ] && param_arg=("$PARAMS")

	echo "$(date -u +%FT%TZ) wait for experiment $NAME ($EXP_ID)"
	while :; do
		status=$(portal-cli experiment get --experiment-id "$EXP_ID" | field status) || status=
		[ -n "$status" ] || echo "$(date -u +%FT%TZ) no status from CloudLab, next try in 60 s"
		[ "$status" == ready ] && break
		[ "$status" == failed ] && { echo "the experiment failed; the reason is in the web portal"; exit 1; }
		[ "$(date +%s)" -lt "$(date -d "$EXPIRES" +%s)" ] || { echo "not ready before $EXPIRES, last status '$status'"; exit 1; }
		sleep 60
	done

	# The API can time out: try until the reservation ends.
	until portal-cli experiment manifests get --experiment-id "$EXP_ID" > "$state_dir/$NAME.manifest.json" &&
	      [ -s "$state_dir/$NAME.manifest.json" ]; do
		echo "$(date -u +%FT%TZ) no manifest from CloudLab, next try in 60 s"
		[ "$(date +%s)" -lt "$(date -d "$EXPIRES" +%s)" ] || { echo "no manifest before $EXPIRES"; exit 1; }
		sleep 60
	done
	cloudlab/setup.sh "$state_dir/$NAME.manifest.json" "$CL_USER" "$KEY" "$SSH_CONFIG"

	for e in $EXPERIMENTS; do
		# mkdir without -p fails if another run took the same name.
		mkdir -p experiments/cloudlab
		until dir=experiments/cloudlab/$e-$(date -u +%Y%m%dT%H%M%SZ) && mkdir "$dir" 2> /dev/null; do sleep 1; done
		OUT_DIR=$dir IMAGES=$BUILD cloudlab/run.sh "$e" "${param_arg[@]}" || true
		if ! grep -q 'DONE, failures: 0$' "$dir/run.log"; then
			echo "$e: failures or no end of run in $dir"; failed=1
		elif [ -n "$(find "$dir" -type f -empty)" ] || grep -L '^Total QPS' "$dir"/mutilate-*.out | grep -q .; then
			echo "$e: empty files or mutilate output with no result in $dir"; failed=1
		else
			echo "$e: passed, data in $dir"
		fi
	done

	if [ $failed -ne 0 ]; then
		echo "$(date -u +%FT%TZ) FAILED. Experiment $EXP_ID and reservation $RES_ID stay until $EXPIRES."
		echo "To remove them: cloudlab/schedule.sh --release $NAME"
		exit 1
	fi
	release
	echo "$(date -u +%FT%TZ) all passed, experiment terminated"
}

# Terminate the experiment, delete the reservation, and remove the key, the
# state and the systemd units of the run in the loaded state file.
release() {
	api experiment terminate --experiment-id "$EXP_ID" || echo "could not terminate experiment $EXP_ID"
	api resgroup delete --resgroup-id "$RES_ID" || echo "could not delete reservation $RES_ID"
	rm -f "$KEY" "$KEY.pub"
	mv "$state_dir/$NAME.env" "$state_dir/$NAME.done"
	systemctl --user disable "cloudlab-$NAME.timer" || true
	rm -f "$units/cloudlab-$NAME.timer" "$units/cloudlab-$NAME.service"
}

if [ "$1" == --run ]; then
	run "$2"
	exit
fi
if [ "$1" == --release ]; then
	source "$state_dir/$2.env"
	systemctl --user stop "cloudlab-$NAME.timer" "cloudlab-$NAME.service" || true
	release
	echo "released $NAME"
	exit
fi

[ $# -ge 4 ] || { grep -A3 '^# Usage' "$0"; exit 1; }
server_type=$1 drivers=$2 params=$3; shift 3
experiments=$*
mkdir -p "$state_dir" "$units"
param_arg=() server_port= server_speed= master_speed= masters=1
if [ "$params" != - ]; then
	params=$(realpath "$params")
	param_arg=("$params")
	server_port=$(source "$params"; echo "$SERVER_PORT")
	server_speed=$(source "$params"; echo "$SERVER_LINK_SPEED")
	master_speed=$(source "$params"; echo "$MASTER_LINK_SPEED")
	masters=$(source "$params"; echo "${MASTERS:-1}")
fi

secs=0
for e in $experiments; do
	s=$(ESTIMATE=1 cloudlab/run.sh "$e" "${param_arg[@]}")
	echo "$e: estimated $((s / 60)) minutes"
	secs=$((secs + s))
done
# Whole hours, plus one for the start of the nodes and the setup.
hours=$(( (secs + 3599) / 3600 + 1 ))

# Before the reservation: a build can take longer than the wait for the nodes.
if [ -n "$BUILD" ]; then
	build=$(realpath "$BUILD")
	[ -f "$build/SOURCES" ] || { echo "no build in $BUILD" >&2; exit 1; }
else
	build=$(cloudlab/build.sh) || exit 1
fi

name=dugnad-$(date -u +%m%d%H%M)
python3 - "urn:publicid:IDN+$CLUSTER+authority+cm" "$server_type" "$drivers" "$JUMP_TYPE" > "$state_dir/$name.nodes.json" <<'P' || { rm "$state_dir/$name.nodes.json"; echo "drivers must be type:count,type:count" >&2; exit 1; }
import json, sys
urn, server, drivers, jump = sys.argv[1:]
count = {server: 1}
for part in drivers.split(","):
    t, n = part.split(":")
    count[t] = count.get(t, 0) + int(n)
    jump = jump or t
count[jump] = count.get(jump, 0) + 1
print(json.dumps({"nodetypes": [{"urn": urn, "nodetype": t, "count": c} for t, c in count.items()]}))
P
bindings=$(python3 -c 'import json, sys; print(json.dumps(dict(zip(["serverType", "serverPort", "drivers", "jumpType", "cluster", "serverSpeed", "masterSpeed", "masters"], sys.argv[1:]))))' \
	"$server_type" "$server_port" "$drivers" "$JUMP_TYPE" "$CLUSTER" "$server_speed" "$master_speed" "$masters")

if [ -n "$START_AT" ]; then
	# In two steps: with -u, date reads the time as UTC, not as local time.
	start=$(date -d "$START_AT" +%s) && start=$(date -u -d "@$start" +%FT%TZ) || exit 1
	[ "$(date -d "$start" +%s)" -gt "$(date +%s)" ] || { echo "START_AT is not in the future: $start" >&2; exit 1; }
	expires=$(date -u -d "$start +$hours hours" +%FT%TZ)
	when="$(date -d "$start") to $(date -d "$expires")"
else
	slot=$(api resgroup search --project $PROJECT --duration $hours --nodetypes "@$state_dir/$name.nodes.json") ||
		{ echo "the search for a time slot failed. Nothing was reserved or created." >&2; rm "$state_dir/$name.nodes.json"; exit 1; }
	start=$(field start_at <<< "$slot") expires=$(field expires_at <<< "$slot")
	[ -n "$start" ] && [ -n "$expires" ] || { echo "no time slot in the answer: $slot" >&2; exit 1; }
	when="the first that CloudLab accepts: now, then each full hour, at the latest $(date -d "$start")"
fi

cat <<EOF

experiment   $name, profile $PROFILE, project $PROJECT
cluster      $CLUSTER
nodes        $(cat "$state_dir/$name.nodes.json")
bindings     $bindings
experiments  $experiments
images       $build
parameters   $params
duration     $hours hours
time slot    $when
EOF
read -r -p "Reserve and schedule? [y/N] " answer
[ "$answer" == y ] || { rm "$state_dir/$name.nodes.json"; exit 1; }

res_ids() {
	local out
	out=$(api resgroup list) || { echo "portal-cli resgroup list failed: ${out:0:300}" >&2; return 1; }
	python3 -c 'import json, sys; print("\n".join(sorted(r["id"] for r in json.load(sys.stdin)["resgroups"])))' <<< "$out" 2> /dev/null ||
		{ echo "portal-cli resgroup list gave no reservation list: ${out:0:300}" >&2; return 1; }
}

# try_reserve <time arguments>: sets res_id if CloudLab made the reservation,
# else the answer is in res.
try_reserve() {
	local before after n rc
	before=$(res_ids) || { echo "Nothing was reserved or created." >&2; rm "$state_dir/$name.nodes.json"; exit 1; }
	for n in 1 2 3 4 5; do
		rc=0
		res=$(portal-cli resgroup create --reason "Dugnad experiments: $experiments" --project $PROJECT \
			--nodetypes "@$state_dir/$name.nodes.json" "$@" 2>&1) || rc=$?
		res_id=$(field id <<< "$res" 2> /dev/null) || res_id=
		[ -n "$res_id" ] && return
		no_answer $rc || return 0
		# After a timeout the reservation can exist anyway. Without this
		# check, the next attempt competes with it.
		echo "no answer from CloudLab for the reservation (try $n of 5): $res"
		sleep 60
		after=$(res_ids) || { echo "Cannot tell if CloudLab made a reservation: look with portal-cli resgroup list (RES_ID=<id> uses it)" >&2
			rm "$state_dir/$name.nodes.json"; exit 1; }
		res_id=$(comm -13 <(echo "$before") <(echo "$after") | head -1) || res_id=
		[ -n "$res_id" ] && { echo "CloudLab made reservation $res_id"; return; }
	done
	return 0
}

# The search offers later times than necessary (it never offers the present
# time), so its answer is only the last time to try.
start_arg=() res_id=$RES_ID
if [ -n "$RES_ID" ]; then
	echo "use reservation $RES_ID"
	[ -n "$START_AT" ] && start_arg=(--start-at "$start")
elif [ -n "$START_AT" ]; then
	start_arg=(--start-at "$start")
	try_reserve "${start_arg[@]}" --expires-at "$expires"
else
	try_reserve --duration $hours
	if [ -n "$res_id" ]; then
		start=$(date -u +%FT%TZ) expires=$(date -u -d "+$hours hours" +%FT%TZ)
		echo "reserved from now to $(date -d "$expires")"
	else
		echo "no reservation from now: $res"
		last=$(date -d "$start" +%s)
		t=$(( ($(date +%s) / 3600 + 1) * 3600 ))
		while :; do
			[ $t -lt $last ] || t=$last
			start=$(date -u -d "@$t" +%FT%TZ) expires=$(date -u -d "@$((t + hours * 3600))" +%FT%TZ)
			try_reserve --start-at "$start" --expires-at "$expires"
			[ -n "$res_id" ] && break
			echo "no reservation from $(date -d "$start"): $res"
			[ $t -lt $last ] || break
			t=$((t + 3600))
		done
		if [ -n "$res_id" ]; then
			start_arg=(--start-at "$start")
			echo "reserved $(date -d "$start") to $(date -d "$expires")"
		fi
	fi
fi
if [ -z "$res_id" ]; then
	echo "no reservation: $res" >&2
	grep -qi 'timed out' <<< "$res" && echo "After a timeout, look for it with: portal-cli resgroup list (RES_ID=<id> uses it)" >&2
	rm "$state_dir/$name.nodes.json"
	exit 1
fi

key=~/.ssh/cloudlab-$name
ssh-keygen -q -t ed25519 -N '' -C "$name" -f "$key"

# exp_by_name: the experiment $name as JSON, empty if there is none
exp_by_name() {
	local out
	out=$(api experiment list) || return 1
	python3 -c 'import json, sys
try: l = json.load(sys.stdin)["experiments"]
except Exception: sys.exit(1)
print(next((json.dumps(e) for e in l if e.get("name") == sys.argv[1]), ""))' "$name" <<< "$out"
}

for n in 1 2 3 4 5; do
	rc=0
	exp=$(portal-cli experiment create --name "$name" --project $PROJECT --profile-name $PROFILE \
		--profile-project $PROJECT "${start_arg[@]}" --duration $hours --bindings "$bindings" \
		--sshpubkey "$(cat "$key.pub")") || rc=$?
	[ -n "$(field id <<< "$exp")" ] && break
	no_answer $rc || break
	# After a timeout the experiment can exist anyway.
	echo "no answer from CloudLab for the creation of experiment $name (try $n of 5)"
	sleep 60
	exp=$(exp_by_name) || { echo "cannot read the experiment list" >&2; break; }
	[ -n "$exp" ] && { echo "CloudLab made experiment $name"; break; }
done
if [ -z "$(field id <<< "$exp")" ]; then
	echo "the creation of experiment $name failed: $exp" >&2
	echo "After a timeout the experiment can exist anyway: look with portal-cli experiment list." >&2
	echo "Now deleting reservation $res_id." >&2
	portal-cli resgroup delete --resgroup-id "$res_id" || echo "reservation $res_id was not deleted" >&2
	rm -f "$key" "$key.pub" "$state_dir/$name.nodes.json"
	exit 1
fi

cat > "$state_dir/$name.env" <<EOF
NAME=$name
EXP_ID=$(field id <<< "$exp")
RES_ID=$res_id
CL_USER=$(field creator <<< "$exp")
KEY=$key
EXPIRES="$expires"
PARAMS=$params
EXPERIMENTS="$experiments"
BUILD=$build
EOF

# Without lingering, the user manager and its timers stop at logout.
[ "$(loginctl show-user "$USER" -p Linger --value)" == yes ] || loginctl enable-linger "$USER"
cat > "$units/cloudlab-$name.service" <<EOF
[Unit]
Description=CloudLab run $name

[Service]
WorkingDirectory=$PWD
ExecStart=$PWD/cloudlab/schedule.sh --run $name
StandardOutput=append:$state_dir/$name.log
StandardError=inherit
EOF
cat > "$units/cloudlab-$name.timer" <<EOF
[Unit]
Description=Start of CloudLab run $name

[Timer]
OnCalendar=$(date -u -d "$start" '+%Y-%m-%d %H:%M:%S UTC')
Persistent=true

[Install]
WantedBy=timers.target
EOF
systemctl --user daemon-reload
systemctl --user enable --now "cloudlab-$name.timer"
[ ${#start_arg[@]} -eq 0 ] && systemctl --user start --no-block "cloudlab-$name.service"

echo "scheduled: $name at $(date -d "$start"), log $state_dir/$name.log"
echo "to cancel: systemctl --user disable --now cloudlab-$name.timer; portal-cli experiment terminate --experiment-id $(field id <<< "$exp"); portal-cli resgroup delete --resgroup-id $res_id"
