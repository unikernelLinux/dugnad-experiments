.PHONY: uperf stress-ng lebench netperf redis undefined_sys_hack.o mybench_reg mybench_small libevent memcached glibc-build

PARALLEL= -j$(shell nproc)

#PATHS
DIR := ${CURDIR}
GCC_LIB=$(DIR)/gcc-build-cpp/x86_64-pc-linux-gnu/libgcc/
LC_DIR=$(DIR)/glibc-build/
CRT_LIB=$(LC_DIR)csu/
C_LIB=$(LC_DIR)libc.a
PTHREAD_LIB=$(LC_DIR)nptl/libpthread.a
RT_LIB=$(LC_DIR)rt/librt.a
MATH_LIB=$(LC_DIR)math/libm.a
CRT_STARTS=$(CRT_LIB)crt1.o $(CRT_LIB)crti.o $(GCC_LIB)crtbeginT.o
CRT_ENDS=$(GCC_LIB)crtend.o $(CRT_LIB)crtn.o
SYS_LIBS=$(GCC_LIB)libgcc.a $(GCC_LIB)libgcc_eh.a
CPP_LIB=$(DIR)/gcc-build-cpp/x86_64-pc-linux-gnu/libstdc++-v3/src/.libs/libstdc++.a

FLAGS=-ggdb -mno-red-zone

cloneRepos:
	make gcc-dir
	make glibc-dir
	make min-initrd-dir
	make all -C min-initrd/
	make linux-dir

#-----------------------------------------------------------------------------
#-----------------------------------------------------------------------------

#MIN_INITRD
min-initrd-dir:
	        git clone git@github.com:unikernelLinux/min-initrd.git

#-----------------------------------------------------------------------------
#-----------------------------------------------------------------------------

#LINUX
linux-dir:
	git clone --depth 1 --branch v5.14 git@github.com:torvalds/linux.git

linux-clean:
	make distclean -C linux/
	cp saveconfig linux/.config
	make -C linux menuconfig
	cat linux/.config

linux-build:
	make -C linux $(PARALLEL)

linux-copy:
	cp linux/arch/x86/boot/bzImage /var/lib/tftpboot/ukl/

#-----------------------------------------------------------------------------
#-----------------------------------------------------------------------------

#GCC
gcc-dir:
	git clone --depth 1 --branch releases/gcc-9.3.0 'https://github.com/gcc-mirror/gcc.git'
	cd ./gcc; ./contrib/download_prerequisites

gcc-build:
	- mkdir $@
	- mkdir gcc-install
	cd $@; \
          TARGET=x86_64-elf ../gcc/configure --target=$(TARGET) \
          --enable-languages=c,c++ --without-headers \
          --with-multilib-list=m64 --disable-multilib
	make -C $@ all-gcc $(PARALLEL)
	make -C $@ all-target-libgcc CFLAGS_FOR_TARGET='-ggdb -O2 -mno-red-zone' $(PARALLEL)

#gcc-build-cpp:
#	- mkdir $@
#	- mkdir gcc-install
#	# Build for 64 bit only
#	cd $@; \
#	  TARGET=x86_64-elf ../gcc/configure --target=$(TARGET) \
#	  --enable-languages=c,c++ --without-headers \
#	  --with-multilib-list=m64 --disable-multilib
#	make -C $@ all-gcc $(PARALLEL)
#	# Expect this to fail.
#	- make -C $@ all-target-libgcc CFLAGS_FOR_TARGET='-ggdb -O2 -mno-red-zone' \
#		CXXFLAGS_FOR_TARGET='-ggdb -O2 -mno-red-zone' $(PARALLEL)
#	- make -C $@ all-target-libstdc++-v3 CFLAGS_FOR_TARGET='-ggdb -O2 -mno-red-zone' \
#		CXXFLAGS_FOR_TARGET='-ggdb -O2 -mno-red-zone' $(PARALLEL)
##	- make -C $@ install-gcc $(PARALLEL)
##	- make -C $@ install-target-libgcc $(PARALLEL)
##	- make -C $@ install-target-libstdc++-v3

#-----------------------------------------------------------------------------
#-----------------------------------------------------------------------------

#GLIBC
glibc-dir:
	git clone --depth 1 --branch glibc-2.31 https://sourceware.org/git/glibc.git

glibc-build:
	- rm -rf glibc-build
	mkdir glibc-build
	cd glibc-build && ../glibc/configure CFLAGS="-g -O2 -fthread-jumps -mno-red-zone" --prefix=/dev/null
	cd glibc-build && make $(PARALLEL)

#-----------------------------------------------------------------------------
#-----------------------------------------------------------------------------

#RUN
run:
	make runU -C min-initrd

debug:
	make debugU -C min-initrd

run2:
	make runU2 -C min-initrd

#-----------------------------------------------------------------------------
#-----------------------------------------------------------------------------

#MOUNT/UNMOUNT
mnt:
	mount min-initrd/min-initrd.d/root mntpt

umnt:
	umount mntpt

mnt2:
	mount min-initrd/min-initrd.d/root2 mntpt

umnt2:
	umount mntpt

#-----------------------------------------------------------------------------
#-----------------------------------------------------------------------------

#CLEAN
glibc-clean:
	rm -rf glibc-build

gcc-clean:
	rm -rf gcc-build

dist-clean: glibc-clean gcc-clean
	rm -rf gcc glibc 
