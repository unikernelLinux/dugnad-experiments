#!/bin/bash

cpio1=$1
cpio2=$2
cpioO=$3

echo "Merging the cpios"
cpio-merge -l $cpio1 -r $cpio2 -o $cpioO
echo "Done"

echo "Compressing the cpio"
gzip -k -9 $cpioO
echo "compressed " $cpioO".gz"
