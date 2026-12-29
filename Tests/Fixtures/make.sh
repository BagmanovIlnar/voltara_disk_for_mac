#!/bin/sh
# Regenerates the test images. Needs e2fsprogs: brew install e2fsprogs
set -e
cd "$(dirname "$0")"
E2FS=/opt/homebrew/opt/e2fsprogs/sbin
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT

# ext4.img: extents, 64bit, metadata_csum, 4-block directory with 1000 files, fast + slow symlink, journal.
# /many/f0500 is then unlinked with debugfs. (mke2fs -d never builds htree dirs; that layout is synthesized in a test.)
src="$tmp/a"; mkdir -p "$src/dir/nested" "$src/many"
printf 'Hello from ext4!\n' > "$src/hello.txt"
: > "$src/empty.txt"
yes 0123456789 | head -c 100000 > "$src/big.txt"
seq 1 1000 > "$src/dir/nested/deep.bin"
ln -s hello.txt "$src/link"
ln -s "$(printf './%.0s' $(seq 25))dir/nested/deep.bin" "$src/longlink"   # 69 bytes → slow symlink
for i in $(seq -f '%04g' 0 999); do : > "$src/many/f$i"; done
"$E2FS/mke2fs" -q -F -t ext4 -b 4096 -I 256 -N 2048 -L voltara -U 12345678-1234-1234-1234-123456789abc -d "$src" ext4.img 8M
"$E2FS/debugfs" -w -R "rm /many/f0500" ext4.img 2>/dev/null

# ext3.img: block-mapped inodes (indirect.bin needs single + double indirect), 32-byte group descriptors.
src="$tmp/b"; mkdir -p "$src/dir"
printf 'ext3\n' > "$src/hello.txt"
yes 0123456789 | head -c 300000 > "$src/indirect.bin"
"$E2FS/mke2fs" -q -F -t ext3 -b 1024 -I 128 -N 512 -L voltara3 -d "$src" ext3.img 2M
