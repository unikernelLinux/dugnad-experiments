.PHONY: new_lebench clone-new_lebench

#PATHS
DIR := ${CURDIR}/..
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

FLAGS=-ggdb -mno-red-zone

#-----------------------------------------------------------------------------
#-----------------------------------------------------------------------------

#MYBENCH_SMALL
new_lebench: clone-new_lebench
	- rm -rf new_lebench.static new_lebench.o
	gcc -c -o new_lebench.o new_lebench.c $(FLAGS) \
		-UUSE_VMALLOC -UBYPASS -UUSE_MALLOC \
                -DREF_TEST -DSEND_TEST -DRECV_TEST -UTHREAD_TEST \
                -UFORK_TEST -DWRITE_TEST -DREAD_TEST -DPF_TEST -DST_PF_TEST \
                -UDEBUG
	ld -static -o new_lebench.static $(CRT_STARTS) new_lebench.o \
		$(RT_LIB) $(MATH_LIB) $(PTHREAD_LIB) $(RT_LIB) $(MATH_LIB) $(PTHREAD_LIB) \
		--start-group $(SYS_LIBS) $(C_LIB) --end-group $(CRT_ENDS) --verbose


clone-new_lebench:
	if ! test -d new_lebench; then \
		git clone git@github.com:unikernelLinux/new_lebench.git; \
	fi
	touch $@
	cd new_lebench && git checkout new_lebench.c && cp new_lebench.c .. && cd ..


