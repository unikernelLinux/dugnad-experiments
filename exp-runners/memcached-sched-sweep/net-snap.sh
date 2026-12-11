#!/bin/bash
# One-shot snapshot of system-wide TCP counters, dumped to stdout. Taken before
# and after each benchmark level (on BOTH systems -- no dugnad-only bias) and
# diffed by plot.py. /proc only, no iproute2/gawk dependency.
#
#   Tcp:     <header row> / <value row>   (InSegs, OutSegs, RetransSegs, ...)
#   TcpExt:  <header row> / <value row>   (TCPTimeouts, TCPLostRetransmit,
#                                           TCPOFOQueue, TCPBacklogDrop, ...)
grep '^Tcp:' /proc/net/snmp
grep '^TcpExt:' /proc/net/netstat
