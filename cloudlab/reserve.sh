#!/bin/bash
# Make one CloudLab reservation for runs that overlap, and print the
# schedule.sh line of each run.
#
# Usage: reserve.sh "<schedule.sh arguments of run 1>" ["<... of run 2>" ...]
#        for example:
#        reserve.sh "d430 d430:1,d710:3 cloudlab/params-d430-test.sh memcached" \
#                   "d430 d430:1,d710:3 cloudlab/params-d430-test.sh memcached-perf"
#
# The reservation has the nodes of all the runs and the duration of the longest
# run. JUMP_TYPE, CLUSTER and START_AT in the environment: as for schedule.sh.
# Without START_AT the reservation starts now.
#
# CloudLab can leave a reservation pending. A pending reservation holds no
# nodes, and schedule.sh refuses it.
set -e
PROJECT=Kairos
CLUSTER=${CLUSTER:-utah.cloudlab.us}
export PORTAL_HTTP=https://boss.emulab.net:43794
export PATH=$HOME/.local/bin:$PATH
portal-cli() { command portal-cli --timeout 300 "$@"; }
[ $# -ge 1 ] || { grep -A3 '^# Usage' "$0"; exit 1; }
cd "$(dirname "$0")/.."
PORTAL_TOKEN=$(cat ~/.config/cloudlab/token)
export PORTAL_TOKEN

hours=0 node_args=()
for run in "$@"; do
	read -r -a a <<< "$run"
	[ ${#a[@]} -ge 4 ] || { echo "not <server type> <drivers> <parameter file or -> <experiment>...: $run" >&2; exit 1; }
	param_arg=()
	[ "${a[2]}" != - ] && param_arg=("${a[2]}")
	secs=0
	for e in "${a[@]:3}"; do
		s=$(ESTIMATE=1 cloudlab/run.sh "$e" "${param_arg[@]}")
		secs=$((secs + s))
	done
	# As in schedule.sh: whole hours, plus one for the start of the nodes and the setup.
	h=$(( (secs + 3599) / 3600 + 1 ))
	echo "$run: estimated $((secs / 60)) minutes, $h hours"
	[ $h -le $hours ] || hours=$h
	node_args+=("${a[0]}" "${a[1]}")
done

nodes=$(mktemp)
trap 'rm -f "$nodes"' EXIT
python3 - "urn:publicid:IDN+$CLUSTER+authority+cm" "$JUMP_TYPE" "${node_args[@]}" > "$nodes" <<'P' || { echo "drivers must be type:count,type:count" >&2; exit 1; }
import json, sys
urn, jump_type = sys.argv[1:3]
count = {}
for server, drivers in zip(sys.argv[3::2], sys.argv[4::2]):
    count[server] = count.get(server, 0) + 1
    jump = jump_type
    for part in drivers.split(","):
        t, n = part.split(":")
        count[t] = count.get(t, 0) + int(n)
        jump = jump or t
    count[jump] = count.get(jump, 0) + 1
print(json.dumps({"nodetypes": [{"urn": urn, "nodetype": t, "count": c} for t, c in count.items()]}))
P

if [ -n "$START_AT" ]; then
	# In two steps: with -u, date reads the time as UTC, not as local time.
	start=$(date -d "$START_AT" +%s) && start=$(date -u -d "@$start" +%FT%TZ) || exit 1
	[ "$(date -d "$start" +%s)" -gt "$(date +%s)" ] || { echo "START_AT is not in the future: $start" >&2; exit 1; }
	time_args=(--start-at "$start" --expires-at "$(date -u -d "$start +$hours hours" +%FT%TZ)")
	when="$(date -d "$start"), $hours hours"
else
	time_args=(--duration $hours)
	when="now, $hours hours"
fi

cat <<EOF

project      $PROJECT
cluster      $CLUSTER
nodes        $(cat "$nodes")
time slot    $when
EOF
read -r -p "Reserve? [y/N] " answer
[ "$answer" == y ] || exit 1

res=$(portal-cli resgroup create --reason "Dugnad experiments, $# runs" --project $PROJECT --nodetypes "@$nodes" "${time_args[@]}" 2>&1) || true
res_id=$(python3 -c 'import json, sys; print(json.load(sys.stdin)["id"])' <<< "$res" 2> /dev/null) ||
	{ echo "no reservation: $res" >&2; echo "After a timeout it can exist anyway: portal-cli resgroup list" >&2; exit 1; }

echo "reservation $res_id"
if portal-cli resgroup get --resgroup-id "$res_id" | python3 cloudlab/res-approved.py; then
	echo "approved"
else
	echo "PENDING: the nodes are not held. To remove it: portal-cli resgroup delete --resgroup-id $res_id"
fi
echo
for run in "$@"; do
	echo "RES_ID=$res_id${JUMP_TYPE:+ JUMP_TYPE=$JUMP_TYPE} CLUSTER=$CLUSTER cloudlab/schedule.sh $run"
done
