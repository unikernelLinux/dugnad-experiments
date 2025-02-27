#!/bin/bash

source $3/bin/activate

source $2

openstack esi console auth token delete $1

openstack baremetal node console enable $1

openstack esi console auth token create $1

openstack baremetal node reboot $1

deactivate
