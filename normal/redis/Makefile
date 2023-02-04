.PHONY: redis

#PATHS
DIR := ${CURDIR}/..
GCC_LIB=$(DIR)/gcc-build/x86_64-pc-linux-gnu/libgcc/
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

redis: undefined_sys_hack.o clone-redis
	- rm log
	- rm -rf redis-server.static redis-cli.static redis-benchmark.static
	make distclean -C redis/
	make MALLOC=libc V=1 CFLAGS='-ggdb -mno-red-zone' -C redis/ |& tee log
	- rm -rf redis/src/redis-server redis/src/redis-cli redis/src/redis-benchmark
	cd redis/deps/lua/src/ && ld -static -o lua $(CRT_STARTS) lua.o liblua.a \
		$(MATH_LIB) --start-group $(SYS_LIBS) $(C_LIB) --end-group $(CRT_ENDS) --verbose |& tee log
	cd redis/deps/lua/src/ && ld -static -o luac $(CRT_STARTS) luac.o print.o liblua.a \
		$(MATH_LIB) --start-group $(SYS_LIBS) $(C_LIB) --end-group $(CRT_ENDS) --verbose |& tee log
	cd redis/src/ && ld -static -o redis-server $(CRT_STARTS)  adlist.o quicklist.o ae.o \
		anet.o dict.o server.o sds.o zmalloc.o lzf_c.o lzf_d.o pqsort.o zipmap.o sha1.o \
		ziplist.o release.o networking.o util.o object.o db.o replication.o rdb.o t_string.o \
		t_list.o t_set.o t_zset.o t_hash.o config.o aof.o pubsub.o multi.o debug.o sort.o \
		intset.o syncio.o cluster.o crc16.o endianconv.o slowlog.o scripting.o bio.o rio.o \
		rand.o memtest.o crcspeed.o crc64.o bitops.o sentinel.o notify.o setproctitle.o \
		blocked.o hyperloglog.o latency.o sparkline.o redis-check-rdb.o redis-check-aof.o \
		geo.o lazyfree.o module.o evict.o expire.o geohash.o geohash_helper.o childinfo.o \
		defrag.o siphash.o rax.o t_stream.o listpack.o localtime.o lolwut.o lolwut5.o \
		lolwut6.o acl.o gopher.o tracking.o connection.o tls.o sha256.o timeout.o setcpuaffinity.o \
		monotonic.o mt19937-64.o ../deps/hiredis/libhiredis.a ../deps/lua/src/liblua.a \
		$(MATH_LIB) $(RT_LIB) --start-group ../../undefined_sys_hack.o \
		$(SYS_LIBS) $(PTHREAD_LIB) $(C_LIB) --end-group $(CRT_ENDS) --verbose |& tee log
	cd redis/src/ && ld -static -o redis-cli $(CRT_STARTS) anet.o adlist.o dict.o redis-cli.o \
		zmalloc.o release.o ae.o crcspeed.o crc64.o siphash.o crc16.o monotonic.o cli_common.o \
		mt19937-64.o ../deps/hiredis/libhiredis.a ../deps/linenoise/linenoise.o \
		$(MATH_LIB) $(RT_LIB) --start-group ../../undefined_sys_hack.o \
		$(SYS_LIBS) $(PTHREAD_LIB) $(C_LIB) --end-group $(CRT_ENDS) --verbose |& tee log
	cd redis/src/ && ld -static -o redis-benchmark $(CRT_STARTS) ae.o anet.o redis-benchmark.o \
		adlist.o dict.o zmalloc.o release.o crcspeed.o crc64.o siphash.o crc16.o monotonic.o \
		cli_common.o mt19937-64.o ../deps/hiredis/libhiredis.a ../deps/hdr_histogram/hdr_histogram.o \
		$(MATH_LIB) $(RT_LIB) --start-group ../../undefined_sys_hack.o \
		$(SYS_LIBS) $(PTHREAD_LIB) $(C_LIB) --end-group $(CRT_ENDS) --verbose |& tee log
	cp redis/src/redis-server redis-server.static
	cp redis/src/redis-cli redis-cli.static
	cp redis/src/redis-benchmark redis-benchmark.static

undefined_sys_hack.o: undefined_sys_hack.c
	gcc -c -o $@ $< -ggdb -mno-red-zone

clone-redis:
	if ! test -d redis; then \
		git clone -b 6.2.2 git@github.com:unikernelLinux/redis.git; \
	fi
	touch $@


