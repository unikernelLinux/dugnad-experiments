#!/bin/bash
# Pack mutilate with all its libraries, so that it runs on stock Ubuntu with no
# package installation.
# Usage: bundle-mutilate.sh <mutilate binary> <output.tar.gz>
# Install on a driver: sudo tar -C / -xzf <output.tar.gz>
set -e
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
mkdir -p "$d/opt/mutilate/lib" "$d/usr/local/bin"
cp "$1" "$d/opt/mutilate/mutilate"
ldd "$1" | grep -o '/[^ ]*' | xargs cp -L -t "$d/opt/mutilate/lib"
cat > "$d/usr/local/bin/mutilate" <<'EOF'
#!/bin/sh
d=/opt/mutilate
exec $d/lib/ld-linux-x86-64.so.2 --library-path $d/lib $d/mutilate "$@"
EOF
chmod 755 "$d" "$d/usr/local/bin/mutilate"
tar -C "$d" --owner=0 --group=0 -czf "$2" opt usr
