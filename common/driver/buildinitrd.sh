#!/bin/bash
# This file based in part on the mkinitramfs script for the LFS LiveCD
# written by Alexander E. Patrakov and Jeremy Huntwork.

copy()
{
  local file

  if [ "$2" = "lib" ]; then
    file=$(PATH=/usr/lib:/usr/lib64:/usr/lib/x86_64-linux-gnu type -p $1)
  else
    file=$(type -p $1)
  fi

  if [ -n "$file" ] ; then
    cp $file ${WDIR}$file
  else
    echo "Missing required file: $1 for directory $2"
    rm -rf ${WDIR}
    exit 1
  fi
}

printf "Creating initramfs structure ... "

binfiles="cat ls mkdir lspci mknod mount bash top touch awk less"
binfiles="$binfiles umount sed sleep ln rm uname grep nproc"
binfiles="$binfiles readlink basename chmod ps pidof pgrep pkill"
binfiles="$binfiles cut netstat ip kmod strace udevadm nohup hostname"

# dhclient-script is a shell script, not an ELF -- ldd on it below prints
# "not a dynamic executable" to stderr (not stdout), so it contributes no
# bogus entry to the library list.
sbinfiles="modprobe rmmod rdmsr wrmsr ethtool halt dropbear dhclient dhclient-script"

unsorted=$(mktemp /tmp/unsorted.XXXXXXXXXX)

INITIN=./init

WDIR=$1

mkdir -p ${WDIR}
chmod 775 ${WDIR}

for dir in "${WDIR}/dev" "${WDIR}/etc/dropbear" "${WDIR}/run" "${WDIR}/sys" \
           "${WDIR}/proc" "${WDIR}/usr/bin" "${WDIR}/usr/lib/x86_64-linux-gnu" \
           "${WDIR}/usr/lib64" "${WDIR}/usr/sbin" "${WDIR}/var/run" "${WDIR}/tmp"
do
	mkdir -p $dir
done
ln -s usr/bin  ${WDIR}/bin
ln -s usr/lib  ${WDIR}/lib
ln -s usr/sbin ${WDIR}/sbin
ln -s lib      ${WDIR}/lib64

mknod -m 640 ${WDIR}/dev/tty0    c 4 0
mknod -m 640 ${WDIR}/dev/tty1    c 4 1
mknod -m 640 ${WDIR}/dev/tty     c 5 0
mknod -m 640 ${WDIR}/dev/console c 5 1
mknod -m 644 ${WDIR}/dev/ptmx    c 5 2
mknod -m 664 ${WDIR}/dev/null    c 1 3
mknod -m 664 ${WDIR}/dev/zero    c 1 5
mknod -m 664 ${WDIR}/dev/random  c 1 8
mknod -m 664 ${WDIR}/dev/urandom c 1 9
mknod -m 664 ${WDIR}/dev/loop0   b 7 0
mknod -m 664 ${WDIR}/dev/loop1   b 7 1
mkdir -m 755 ${WDIR}/dev/pts
mknod -m 600 ${WDIR}/dev/pts/0   c 136 0
mknod -m 000 ${WDIR}/dev/pts/ptmx c 5 2

install -m0755 $INITIN ${WDIR}/init

# At somepoint dropbear stopped supporting scp directly and now requires access
# to an sftp server so we have to pull in enough of openssh to make that work
mkdir -p ${WDIR}/usr/lib/openssh/
ldd /usr/lib/openssh/sftp-server | sed "s/\t//" | cut -d " " -f1 >> $unsorted
copy /usr/lib/openssh/sftp-server usr/lib/openssh/
ln -s /usr/lib/openssh/sftp-server ${WDIR}/usr/lib/sftp-server

for f in $binfiles ; do
  ldd /usr/bin/$f | sed "s/\t//" | cut -d " " -f1 >> $unsorted
  copy /usr/bin/$f bin
done

ln -s bash ${WDIR}/usr/bin/sh

for f in $sbinfiles ; do
  ldd /usr/sbin/$f | sed "s/\t//" | cut -d " " -f1 >> $unsorted
  copy $f sbin
done

for f in `ls app/` ; do
  ldd app/$f | sed "s/\t//" | cut -d " " -f1 >> $unsorted
  cp app/$f ${WDIR}/usr/bin/
done

# systemd-udevd lives outside the standard bin/sbin paths
mkdir -p ${WDIR}/usr/lib/systemd
ldd /usr/lib/systemd/systemd-udevd | sed "s/\t//" | cut -d " " -f1 >> $unsorted
cp /usr/lib/systemd/systemd-udevd ${WDIR}/usr/lib/systemd/systemd-udevd

cp /usr/lib/x86_64-linux-gnu/systemd/libsystemd-shared* ${WDIR}/usr/lib/

sort $unsorted | uniq | while read library ; do
  if [[ "$library" == linux-vdso.so.1 ]] ||
     [[ "$library" == libsystemd-shared* ]] ||
     [[ "$library" == linux-gate.so.1 ]]; then
    continue
  fi
  copy $library lib
done

mkdir -p ${WDIR}/usr/share
cp -r /usr/share/terminfo ${WDIR}/usr/share

conf="bash.bashrc bash_completion.d group hosts passwd profile shells shadow security"
for f in $conf ; do
  cp -r /etc/$f ${WDIR}/etc/$f
done

# dhclient-script's wait_for_rw() does `exec 9>&0 </etc/fstab` before writing
# resolv.conf, to detect a read-only root needing a remount wait -- a normal
# Debian-boot concern that doesn't apply to this tmpfs-backed initramfs (no
# separate root to remount, always writable). Without this file, that bare
# exec's redirection failure exits dhclient-script outright per POSIX
# semantics (before it ever runs the actual `ip addr add`), which dhclient
# treats as a reason to DHCPDECLINE and exit -- leaving the interface
# unconfigured entirely. An empty file is enough: the fstab-parsing loop
# then simply never matches "/", leaving rootmode at its correct default of
# "rw".
touch ${WDIR}/etc/fstab

if [ ! -d lib/modules ]; then
  echo "ERROR: lib/modules not found — modules_install must be run before buildinitrd"
  rm -rf ${WDIR}
  exit 1
fi
mv lib/modules ${WDIR}/lib

mkdir -p ${WDIR}/lib/firmware
cp -R firmware/* ${WDIR}/lib/firmware

rm -f $unsorted

pushd ${WDIR} && find . | cpio -o -H newc | gzip -9 > ../driver-initrd.cpio.gz && popd

rm -rf ${WDIR}

printf "done.\n"
