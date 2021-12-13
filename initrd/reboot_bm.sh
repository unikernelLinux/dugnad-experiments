#!/bin/bash

USER=root
MACHINE=192.168.19.37


echo "REBOOTING!!!"

ssh $USER@$MACHINE '{ sleep 1; echo b > /proc/sysrq-trigger; } >/dev/null &'

