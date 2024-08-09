#!/bin/bash

# Where to pin any benchmark running on this machine
[[ -z "${CPU0}" ]] && CPU0=8
[[ -z "${RUNS}" ]] && RUNS=10

# redis-benchmark configurationd
[[ -z "${REPS}" ]] && REPS=1000000
[[ -z "${CONCURRENT_CONNS}" ]] && CONCURRENT_CONNS=1
[[ -z "${PAYLOAD_SIZE}" ]] && PAYLOAD_SIZE=3
[[ -z "${PIPELINING}" ]] && PIPELINING=1
[[ -z "${QUERIES}" ]] && QUERIES=set,get

