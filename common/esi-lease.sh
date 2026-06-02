#!/bin/bash

# Network to attach leased nodes to. Override by setting ESI_NETWORK before
# sourcing this file.
ESI_NETWORK="${ESI_NETWORK:-ukl-experimental}"

# Set ESI_LEASE_VERBOSE=1 to enable progress messages to stderr.
ESI_LEASE_VERBOSE="${ESI_LEASE_VERBOSE:-0}"

_lease_log() {
    [[ "$ESI_LEASE_VERBOSE" -eq 1 ]] && echo "$*" >&2
}

# lease_node <resource_class>
#
# Finds an available ESI offer matching <resource_class>, claims it, waits for
# the node to appear in baremetal, then runs _setup_node to manage, adopt, set
# persistent PXE boot, and attach to ESI_NETWORK.
#
# On success prints "node_name lease_uuid" to stdout and returns 0.
# On failure prints a message to stderr and returns 1.
lease_node() {
    local resource_class=$1
    local offers_json

    offers_json=$(openstack --os-cloud esi esi offer list --long -f json 2>&1)
    if [[ $? -ne 0 ]]; then
        echo "lease_node: failed to list offers: $offers_json" >&2
        return 1
    fi

    local -a offer_list
    readarray -t offer_list < <(echo "$offers_json" | jq -c --arg rc "$resource_class" \
        '.[] | select(.["Resource Class"] == $rc)')

    if [[ ${#offer_list[@]} -eq 0 ]]; then
        echo "lease_node: no machines of class '$resource_class' are available" >&2
        return 1
    fi

    local offer offer_uuid node_name lease_uuid node_json
    for offer in "${offer_list[@]}"; do
        offer_uuid=$(echo "$offer" | jq -r '.UUID')
        node_name=$(echo "$offer" | jq -r '.Resource')

        _lease_log "lease_node: trying offer $offer_uuid ($node_name)..."
        local try_json
        try_json=$(openstack --os-cloud esi esi offer claim -f json "$offer_uuid" 2>/dev/null)
        if [[ $? -ne 0 ]]; then
            _lease_log "lease_node: claim failed for $offer_uuid, trying next..."
            continue
        fi

        lease_uuid=$(echo "$try_json" | jq -r '.uuid')
        _lease_log "lease_node: claimed $node_name (lease $lease_uuid)"

        # Wait for the node to become visible in baremetal after lease acquisition.
        local -i i
        node_json=""
        for ((i=0; i<40; i++)); do
            sleep 10
            node_json=$(openstack --os-cloud esi baremetal node show "$node_name" -f json 2>/dev/null)
            [[ $? -eq 0 && -n "$node_json" ]] && break
            node_json=""
            _lease_log "lease_node: waiting for $node_name to appear in baremetal ($i)..."
        done
        if [[ -z "$node_json" ]]; then
            echo "lease_node: $node_name never appeared in baremetal, trying next offer..." >&2
            openstack --os-cloud esi esi lease delete "$lease_uuid" >/dev/null 2>&1
            continue
        fi

        if [[ "$(echo "$node_json" | jq -r '.maintenance')" == "true" ]]; then
            echo "lease_node: $node_name is in maintenance, trying next offer..." >&2
            openstack --os-cloud esi esi lease delete "$lease_uuid" >/dev/null 2>&1
            continue
        fi

        if ! _setup_node "$node_name"; then
            echo "lease_node: setup failed for $node_name, trying next offer..." >&2
            openstack --os-cloud esi esi lease delete "$lease_uuid" >/dev/null 2>&1
            continue
        fi

        echo "$node_name $lease_uuid"
        return 0
    done

    echo "lease_node: exhausted all '$resource_class' offers without success" >&2
    return 1
}

# release_node <lease_uuid>
#
# Deletes the ESI lease, returning the node to the free pool.
release_node() {
    local lease_uuid=$1
    _lease_log "release_node: deleting lease $lease_uuid"
    openstack --os-cloud esi esi lease delete "$lease_uuid"
}

# _setup_node <node_name>
#
# Drives the node to active state via manage+adopt, sets persistent PXE boot,
# and attaches it to ESI_NETWORK.
_setup_node() {
    local name=$1
    local state mac

    state=$(openstack --os-cloud esi baremetal node show \
                "$name" -f value -c provision_state 2>&1)
    _lease_log "_setup_node: $name provision_state is '$state'"

    case "$state" in
        active)
            ;;
        manageable)
            _lease_log "_setup_node: $name is manageable, adopting..."
            openstack --os-cloud esi baremetal node adopt "$name" >/dev/null || return 1
            _wait_provision_state "$name" active || return 1
            ;;
        *)
            _lease_log "_setup_node: $name is in '$state', managing then adopting..."
            openstack --os-cloud esi baremetal node manage "$name" --wait >/dev/null || return 1
            openstack --os-cloud esi baremetal node adopt "$name" >/dev/null || return 1
            _wait_provision_state "$name" active || return 1
            ;;
    esac

    _lease_log "_setup_node: setting $name to persistent PXE boot..."
    openstack --os-cloud esi baremetal node boot device set \
        "$name" pxe --persistent >/dev/null || return 1

    mac=$(openstack --os-cloud esi baremetal port list \
              --node "$name" -f value -c address | head -1)
    if [[ -z "$mac" ]]; then
        echo "_setup_node: could not find a MAC address for $name" >&2
        return 1
    fi

    _lease_log "_setup_node: attaching $name ($mac) to $ESI_NETWORK..."
    openstack --os-cloud esi esi node network attach \
        --network "$ESI_NETWORK" --mac-address "$mac" "$name" >/dev/null || return 1

    _lease_log "_setup_node: $name ready (active, PXE boot, attached to $ESI_NETWORK)"
}

# _wait_provision_state <node_name> <target_state> [max_retries]
#
# Polls provision_state until it matches target_state or retries are exhausted.
_wait_provision_state() {
    local name=$1 target=$2
    local -i max_retries=${3:-20} i
    local state

    for ((i=0; i<max_retries; i++)); do
        state=$(openstack --os-cloud esi baremetal node show \
                    "$name" -f value -c provision_state 2>&1)
        [[ "$state" == "$target" ]] && return 0
        _lease_log "_wait_provision_state: $name is '$state', waiting for '$target' ($i)..."
        sleep 10
    done

    echo "_wait_provision_state: $name did not reach '$target' (last: $state)" >&2
    return 1
}
