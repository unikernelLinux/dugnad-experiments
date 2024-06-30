#!/bin/bash

source exp-runners/epoll-latency.sh

build

source exp-runners/redis-latency.sh

build
