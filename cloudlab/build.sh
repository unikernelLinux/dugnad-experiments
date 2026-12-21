#!/bin/bash
# Build the kernel, a second kernel with CONFIG_DUGNAD_STATS and
# CONFIG_DUGNAD_ANCHOR_STATS, the two memcached
# appliance images and the mutilate bundle for CloudLab, then boot each image
# once in QEMU.
#
# Usage: cloudlab/build.sh
#
# The result goes to build/cloudlab/<key>/. The key is made from the state of
# the source trees, uncommitted changes included, so the same sources give the
# same directory and no second build. The last line of the output is that
# directory; all other output goes to stderr.
#
# Sources: ~/dugnad (with linux/ and memcached/memcached, branches vanilla and
# dugnad) and exp-runners/memcached/mutilate (the binary must exist).
set -e -o pipefail
cd "$(dirname "$0")/.."
source common/buildcache.sh
exec 3>&1 1>&2

base=$HOME/dugnad
mc=$base/memcached/memcached
mutilate=$PWD/exp-runners/memcached/mutilate
[ -x "$mutilate/mutilate" ] || { echo "no mutilate binary in $mutilate"; exit 1; }

key=$(cache_key "$(repo_state_hash "$base")" "$(repo_state_hash "$base/linux")" "$(repo_state_hash "$mc")" \
	"$(git -C "$mc" rev-parse vanilla)" "$(git -C "$mc" rev-parse dugnad)" "$(repo_state_hash "$mutilate")" | cut -c1-12)
dir=$PWD/build/cloudlab/$key
if [ -f "$dir/SOURCES" ]; then
	echo "build $key exists"
	echo "$dir" >&3
	exit
fi

out=$dir.tmp
rm -rf "$out"
mkdir -p "$out"
qemu=
trap '[ -z "$qemu" ] || kill $qemu 2> /dev/null; rm -rf "$out/tree" "$out/kstats"' EXIT

# The record is written first: it must describe the sources as they are now.
# A diff file exists only for a tree with uncommitted changes.
state() { # label, repository
	local diff=$out/$1.diff
	git -C "$2" diff HEAD > "$diff"
	if [ -s "$diff" ]; then
		echo "$1 $(git -C "$2" rev-parse HEAD) + uncommitted, see $1.diff"
	else
		rm "$diff"
		echo "$1 $(git -C "$2" rev-parse HEAD)"
	fi
}
{ state linux "$base/linux"
  state dugnad "$base"
  state memcached-tree "$mc"
  echo "memcached baseline $(git -C "$mc" rev-parse vanilla), dugnad $(git -C "$mc" rev-parse dugnad)"
  state mutilate "$mutilate"; } > "$out/SOURCES.tmp"

make -C "$base/linux" -j"$(nproc)" > "$out/kernel-build.log" 2>&1 || { tail -n 20 "$out/kernel-build.log"; exit 1; }

# The stats kernel is built in a copy: the .config of the tree must not change.
# The copy has no git data, so LOCALVERSION gives it the release of the tree.
# The images hold the modules of the tree, and modprobe finds them by release.
release=$(cat "$base/linux/include/config/kernel.release")
mkdir "$out/kstats"
git -C "$base/linux" archive HEAD | tar -x -C "$out/kstats"
[ ! -f "$out/linux.diff" ] || patch -d "$out/kstats" -p1 -s < "$out/linux.diff"
cp "$base/linux/.config" "$out/kstats/.config"
(cd "$out/kstats" && scripts/config -e DUGNAD_STATS -e DUGNAD_ANCHOR_STATS && make olddefconfig &&
 make -j"$(nproc)" LOCALVERSION="${release#"$(make -s kernelversion)"}" bzImage) > "$out/kernel-stats-build.log" 2>&1 ||
	{ tail -n 20 "$out/kernel-stats-build.log"; exit 1; }
grep -q '^CONFIG_DUGNAD_STATS=y' "$out/kstats/.config" || { echo "the stats kernel has no CONFIG_DUGNAD_STATS"; exit 1; }
grep -q '^CONFIG_DUGNAD_ANCHOR_STATS=y' "$out/kstats/.config" || { echo "the stats kernel has no CONFIG_DUGNAD_ANCHOR_STATS"; exit 1; }
[ "$(cat "$out/kstats/include/config/kernel.release")" == "$release" ] ||
	{ echo "the stats kernel has release $(cat "$out/kstats/include/config/kernel.release"), the tree has $release"; exit 1; }
cp "$out/kstats/arch/x86/boot/bzImage" "$out/vmlinuz-stats"
cp "$out/kstats/vmlinux" "$out/vmlinux-stats"
rm -rf "$out/kstats"

# The images are built in a copy: the build changes the memcached branch.
rsync -a --exclude=/linux --exclude=/.git "$base/" "$out/tree/"
ln -s "$base/linux" "$out/tree/linux"
image() { # branch, arm, configure flags
	rm -f dugnad-initrd.cpio.gz memcached/stamp-initrd memcached/data.tar.gz
	autoreconf -i
	./configure --with-program=memcached $3
	git -C memcached/memcached checkout "$1"
	(cd memcached/memcached && autoreconf -i)
	make -C libdugnad clean
	make -C memcached clean
	make -C initrd clean
	cp linux/tools/perf/perf initrd/perf
	make -o linux/arch/x86/boot/bzImage -o linux/.config -o vmlinuz -o initrd/perf -o linux/tools/perf/perf dugnad-initrd.cpio.gz
	mv dugnad-initrd.cpio.gz "$out/memcached-$2-initrd.cpio.gz"
	mkdir -p "$out/symfs-$2/usr/bin"
	cp memcached/memcached/memcached "$out/symfs-$2/usr/bin/memcached"
}
(cd "$out/tree"
 cp linux/arch/x86/boot/bzImage vmlinuz
 image vanilla baseline ""
 image dugnad dugnad --enable-libdugnad) > "$out/image-build.log" 2>&1 || { tail -n 20 "$out/image-build.log"; exit 1; }
cp "$base/linux/arch/x86/boot/bzImage" "$out/vmlinuz"
cp "$base/linux/vmlinux" "$out/vmlinux"
cloudlab/bundle-mutilate.sh "$mutilate/mutilate" "$out/mutilate.tar.gz"

# Boot check. An image that does not boot here costs a reservation there.
mkdir "$out/tree/mutilate"
tar -C "$out/tree/mutilate" -xzf "$out/mutilate.tar.gz"
m=$out/tree/mutilate/opt/mutilate
mutilate() { "$m/lib/ld-linux-x86-64.so.2" --library-path "$m/lib" "$m/mutilate" "$@"; }
for check in baseline dugnad dugnad-stats; do
	arm=${check%-stats} kernel=vmlinuz
	[ $check == dugnad-stats ] && kernel=vmlinuz-stats
	echo "boot check: $check"
	read -r ssh_port mc_port < <(python3 -c 'import socket; s = [socket.socket() for i in range(2)]; [x.bind(("127.0.0.1", 0)) for x in s]; print(*[x.getsockname()[1] for x in s])')
	qemu-system-x86_64 -cpu host -accel kvm -smp 4 -m 8G -nodefaults -display none -no-reboot \
		-serial "file:$out/boot-$check.log" -kernel "$out/$kernel" -initrd "$out/memcached-$arm-initrd.cpio.gz" \
		-append "console=ttyS0 net.ifnames=0 biosdevname=0 numa_balancing=disable transparent_hugepage=never -- IP=10.0.2.15/24 AFFINITY=1" \
		-netdev "user,id=n,hostfwd=tcp:127.0.0.1:$ssh_port-:22,hostfwd=tcp:127.0.0.1:$mc_port-:11211" -device virtio-net-pci,netdev=n &
	qemu=$!
	guest() { sshpass -p root ssh -n -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o PubkeyAuthentication=no -o LogLevel=ERROR -o ConnectTimeout=3 -p "$ssh_port" root@127.0.0.1 "$@"; }
	for i in $(seq 60); do guest true 2> /dev/null && break; sleep 2; done
	guest true || { echo "$check does not boot, see $out/boot-$check.log"; exit 1; }
	threads=; [ $arm == baseline ] && threads="-t 4"
	guest "ulimit -n 65536; memcached -u root $threads -m 1024 -c 4096 -o no_maxconns_fast,hashpower=19 > /tmp/memcached.log 2>&1 < /dev/null &"
	sleep 3
	mutilate --binary -s "127.0.0.1:$mc_port" --keysize=fb_key --valuesize=fb_value -r 10000 --loadonly
	mutilate -s "127.0.0.1:$mc_port" --keysize=fb_key --valuesize=fb_value -i fb_ia -r 10000 -c 4 -u 0.1 --time=5 -q 2000 | tee "$out/boot-$check.mutilate"
	grep -q '^Misses = 0 ' "$out/boot-$check.mutilate" && ! grep -q '^Total QPS = 0\.0' "$out/boot-$check.mutilate" ||
		{ echo "$check: memcached does not serve the test load"; exit 1; }
	guest "pgrep memcached > /dev/null" || { echo "$check: memcached stopped"; exit 1; }
	[ $check != dugnad-stats ] || guest "grep -q hunts_attempted /sys/kernel/debug/dugnad/managers/*" ||
		{ echo "$check: no manager counters"; exit 1; }
	kill $qemu; wait $qemu 2> /dev/null || true; qemu=
	! grep -E 'BUG:|WARNING:|Oops|Kernel panic|Call Trace|rcu.*stall|lockup' "$out/boot-$check.log" ||
		{ echo "$check: kernel errors in $out/boot-$check.log"; exit 1; }
done

rm -rf "$out/tree"
mv "$out/SOURCES.tmp" "$out/SOURCES"
mv "$out" "$dir"
echo "build $key done"
echo "$dir" >&3
