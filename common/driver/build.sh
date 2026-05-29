#!/bin/bash
set -ex

SCRIPT_DIR=$(readlink -f $(dirname $0))
LINUX_SRC=${LINUX_SRC:-$HOME/upcalls/linux}
OUT=$(readlink -f ${1:-./build/driver})

mkdir -p $OUT

# Build kernel out-of-tree — reads ~/upcalls/linux but writes nothing back there
KERNEL_BUILD=$OUT/kernel-build
mkdir -p $KERNEL_BUILD
[ -f $KERNEL_BUILD/.config ] || cp $LINUX_SRC/.config $KERNEL_BUILD/
make -C $LINUX_SRC O=$KERNEL_BUILD -j$(nproc) bzImage modules

# Install modules into OUT so buildinitrd.sh can find them at lib/modules/
INSTALL_MOD_PATH=$OUT make -C $LINUX_SRC O=$KERNEL_BUILD modules_install

# Stage files the docker container needs at /src (= $OUT)
cp $SCRIPT_DIR/init          $OUT/
cp $SCRIPT_DIR/buildinitrd.sh $OUT/
cp $HOME/upcalls/initrd/set-passwd.sh $OUT/

# Populate app/ with client binaries — extend this list as new clients are added
mkdir -p $OUT/app
cp $SCRIPT_DIR/../../exp-runners/memcached/mutilate/mutilate $OUT/app/ 2>/dev/null || true

# Build initramfs inside the upcall-base container (reuses existing Dockerfile)
docker build $HOME/upcalls/initrd/upcall-base -t upcall-base:latest
CONTAINER=$(docker run --rm --privileged \
    -v $OUT:/src \
    -v /lib/firmware:/src/firmware \
    -dit upcall-base:latest /bin/bash)

docker exec -w /src -it $CONTAINER ./set-passwd.sh
docker exec -w /src -it $CONTAINER ./buildinitrd.sh driver-initrd

docker stop $CONTAINER >/dev/null 2>&1 &

# Clean up mounts left by modules_install and firmware
rm -rf $OUT/lib
rmdir  $OUT/firmware 2>/dev/null || true

# Copy kernel image to a predictable output path
cp $KERNEL_BUILD/arch/x86/boot/bzImage $OUT/driver-vmlinuz

echo "Built:"
echo "  kernel:   $OUT/driver-vmlinuz"
echo "  initramfs: $OUT/driver-initrd.cpio.xz"
