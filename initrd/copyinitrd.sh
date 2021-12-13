#!/bin/bash

gzName=$1
fullName="/var/lib/tftpboot/ukl/ukl-initrd-final.cpio.gz"

echo "deleting" $fullName
rm -f $fullName

echo "copying" $gzName "to" $fullName
cp $gzName $fullName

echo "Done"

