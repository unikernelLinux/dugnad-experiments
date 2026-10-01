#!/bin/bash

SCRIPT_DIR=$(readlink -f $(dirname $0))
LINUX_SRC=${LINUX_SRC:-$HOME/upcalls/linux}
OUT=$(readlink -f ${1:-./build/driver})

mkdir -p $OUT

# Build kernel out-of-tree — reads ~/upcalls/linux but writes nothing back there
KERNEL_BUILD=$OUT/kernel-build
mkdir -p $KERNEL_BUILD
pushd $LINUX_SRC
cp ../savedconfig .config
make olddefconfig
make -j$(nproc) bzImage modules
cp arch/x86/boot/bzImage $OUT/driver-vmlinuz
if [ ! -f $OUT/driver-vmlinuz ]; then
    echo "Failed to build kernel"
    exit 1
fi

# Install modules into OUT so buildinitrd.sh can find them at lib/modules/
INSTALL_MOD_PATH=$OUT make modules_install -j$(nproc)
popd

# Stage files the docker container needs at /src (= $OUT)
cp $SCRIPT_DIR/init          $OUT/
cp $SCRIPT_DIR/buildinitrd.sh $OUT/
cp $HOME/upcalls/initrd/set-passwd.sh $OUT/

# Build initramfs inside the upcall-base container (reuses existing Dockerfile).
# Kept alive via `sleep infinity` (not a shell on an allocated tty) since
# nothing ever attaches to the container's own console -- docker exec below
# does all the work -- and -it requires a real controlling terminal, which
# is unreliable when this script itself is run in the background.
docker build $HOME/upcalls/initrd/upcall-base -t upcall-base:latest
CONTAINER=$(docker run --rm --privileged \
    -v $OUT:/src \
    -v /lib/firmware:/src/firmware \
    -d upcall-base:latest sleep infinity)

docker exec -w /src $CONTAINER ./set-passwd.sh
docker exec -w /src $CONTAINER ./buildinitrd.sh driver-initrd

docker stop $CONTAINER >/dev/null 2>&1 &

# Clean up mounts left by modules_install and firmware
rm -rf $OUT/lib
rmdir  $OUT/firmware 2>/dev/null || true

echo "Built:"
echo "  kernel:   $OUT/driver-vmlinuz"
echo "  initramfs: $OUT/driver-initrd.cpio.gz"
