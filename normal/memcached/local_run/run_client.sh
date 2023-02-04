#!/bin/bash

./mutilate --binary -s 127.0.0.1 --loadonly -K fb_key -V fb_value

echo "Loaded the server"

sleep 2

echo "Running client"
./mutilate --binary -s 127.0.0.1 --noload --agent=127.0.0.1 --threads=1\
       --keysize=fb_key --valuesize=fb_value --iadist=fb_ia --update=0.033 --connections=16 \
       --measure_qps=2000 --time=15  --scan=10000:150000:10000 |& tee memcached_log
       
sleep 2

echo "Running client"
./mutilate --binary -s 127.0.0.1 --noload --agent=127.0.0.1 --threads=1\
       --keysize=fb_key --valuesize=fb_value --iadist=fb_ia --update=0.033 --connections=16 \
       --measure_qps=2000 --time=15  --scan=10000:150000:10000 |& tee -a memcached_log
       
sleep 2

echo "Running client"
./mutilate --binary -s 127.0.0.1 --noload --agent=127.0.0.1 --threads=1\
       --keysize=fb_key --valuesize=fb_value --iadist=fb_ia --update=0.033 --connections=16 \
       --measure_qps=2000 --time=15  --scan=10000:150000:10000 |& tee -a memcached_log
       
#--search=95:500 |& tee memcached_log
