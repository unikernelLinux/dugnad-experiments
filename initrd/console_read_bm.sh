#!/bin/bash

MY_PID=$$
PIDS=$(ps aux | grep 'console_read' | awk '{print $2}' | grep -v "$MY_PID")
kill -9 $PIDS

echo $PIDS
echo $MY_PID
while true; do
ssh -tt kzn << EOF
  while true; do hil node console show neu-19-37 && exit; done
EOF
sleep 1
done

