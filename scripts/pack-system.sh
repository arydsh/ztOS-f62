#!/bin/bash
# Cut ztOS's system image into pieces that fit the phone's memory in recovery, for
# write-system.ps1. Needs build-system-f62.sh's result; run it in WSL.
#
#   scripts/pack-system.sh [<system image>]        -> out/system/ (about 2 GB)
#
# out/system/f62-system.txt says what the pieces are: a line for each with its number,
# the checksum of its content and the checksum of the packed file.
set -euo pipefail
export LC_ALL=C
PORT=$(cd "$(dirname "$0")/.." && pwd)
IMG=${1:-$HOME/ztos-f62/build/ztos/src/build/ztos/f62/root.img}
OUT=${OUT:-$PORT/out/system}
MB=256	# in a piece

die() { echo "pack-system: $*" >&2; exit 1; }
[ -s "$IMG" ] || die "no image $IMG (build-system-f62.sh layer)"
size=$(stat -c %s "$IMG")
[ $((size % (MB << 20))) = 0 ] || die "$size bytes are no multiple of $MB MB"
[ "$(dumpe2fs -h "$IMG" 2>/dev/null | sed -n 's/^Filesystem volume name: *//p')" = ZR_ARCH ] || die "$IMG is not a ztOS system"
e2fsck -fn "$IMG" > /dev/null 2>&1 || die "the file system in $IMG has faults"

mkdir -p "$OUT"
rm -f "$OUT"/f62-system.*
pack() {	# pack <number>: its line for the list
	local f new content packed
	f=$(printf '%s/f62-system.%02d.gz' "$OUT" "$1") new=$(printf '%s/f62-system.%02d.new' "$OUT" "$1")
	content=$(dd if="$IMG" bs=1M skip=$(($1 * MB)) count=$MB status=none | tee >(gzip -6 -n > "$new") | sha256sum | cut -d' ' -f1)
	while ! packed=$(gzip -dc "$new" 2>/dev/null | sha256sum | cut -d' ' -f1) || [ "$packed" != "$content" ]; do
		[ $((SECONDS)) -lt 300 ] || { echo "piece $1 does not unpack to what it was" >&2; return 1; }
		sleep 0.2	# tee's other end may still be writing
	done
	mv "$new" "$f"
	echo "$1 $content $(sha256sum < "$f" | cut -d' ' -f1)"
}
export -f pack
export IMG OUT MB
n=$((size / (MB << 20)))
seq 0 $((n - 1)) | xargs -P "${JOBS:-12}" -I{} bash -c 'pack {}' | sort -n > "$OUT/list"
[ "$(wc -l < "$OUT/list")" = $n ] || die "$(wc -l < "$OUT/list") of $n pieces"
{
	echo "size $size"
	echo "piece $((MB << 20))"
	cat "$OUT/list"
} > "$OUT/f62-system.txt"
rm "$OUT/list"
echo "$n pieces, $(du -cm "$OUT"/f62-system.*.gz | tail -n 1 | cut -f1) MB"
echo PACK_OK
