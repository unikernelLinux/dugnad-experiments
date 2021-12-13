#!/bin/bash

zipName=$1
dirName=$2
cpioName=$2'.cpio'

echo "unzipping" $zipName into $cpioName
gzip -dkc $zipName > $cpioName
echo "done"

echo "unpacking" $cpioName into $dirName directory
cpio-unpack -f $cpioName -d $dirName
echo "done"

