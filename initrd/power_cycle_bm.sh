#!/bin/bash

echo "POWER_CYCLING!!!"

ssh kzn << EOF
  hil node power cycle neu-19-37
EOF
