#!/bin/bash
# common/buildcache.sh -- shared content-addressed cache for build() outputs
# (kernels, initramfs', mutilate binaries) so experiments with an identical
# build recipe (most of them share one upcalls checkout + one mutilate
# upstream) don't pay a full rebuild every time, regardless of which
# experiment happens to build first.

BUILD_CACHE_DIR="${BUILD_CACHE_DIR:-$(pwd)/build-cache}"

# repo_state_hash <repo_dir>
#
# HEAD SHA + working-tree diff against HEAD, hashed together -- so a local
# uncommitted tweak (e.g. memcached-stats.sh's own savedconfig sed, or
# memcached.sh's own locally-patched mutilate clone) changes the key instead
# of silently colliding with the unmodified tree's cache entry. Caller is
# responsible for including any gitignored nested checkout (e.g. upcalls'
# own linux/) as a separate repo_state_hash component -- a parent repo's
# diff/status never sees into a gitignored subdirectory.
repo_state_hash() {
	{ git -C "$1" rev-parse HEAD; git -C "$1" diff HEAD; } | sha256sum | cut -d' ' -f1
}

# cache_key <token>...
#
# Combines any number of hash/tag tokens (e.g. several repo_state_hash
# results plus a literal tag like "baseline"/"upcall") into one key.
cache_key() {
	printf '%s\n' "$@" | sha256sum | cut -d' ' -f1
}

# cache_get <key> <dest_path>
#
# Copies the cached file for <key> to <dest_path> (preserving the mode bit --
# matters for the mutilate/driver-vmlinuz binaries) if present. Returns 1
# (dest_path untouched) on a miss.
cache_get() {
	local key=$1 dest=$2
	[ -f "$BUILD_CACHE_DIR/$key" ] || return 1
	cp -p "$BUILD_CACHE_DIR/$key" "$dest"
}

# cache_put <key> <src_path>
#
# Stores <src_path> under <key> for later cache_get calls.
cache_put() {
	local key=$1 src=$2
	mkdir -p "$BUILD_CACHE_DIR"
	cp -p "$src" "$BUILD_CACHE_DIR/$key"
}

# cache_clear
#
# Wipes the whole build cache. Called once at the start of run-one.sh/
# run-all.sh so a run never serves an artifact left over from an earlier
# invocation -- within a single run-all.sh invocation's own experiment list,
# cache sharing across experiments still works as normal (the cache just
# starts cold and fills in as the list's own builds run).
cache_clear() {
	rm -rf "$BUILD_CACHE_DIR"
}
