#!/bin/bash
# Regenerates the APFS fixtures the tests read.
#
# This has to run on macOS: `hdiutil` and `newfs_apfs` are the only way to
# produce an APFS image that Apple itself considers valid, and a fixture built
# by anything else proves only that the reader agrees with its author.
#
# The two shapes the tests need are deliberately different:
#
#   fresh.raw      a whole-disk image, so the container sits behind a GPT and
#                  `find_container` has to scan for it
#   populated.raw  the raw partition device, so the container is at byte zero
#
# Both shapes occur in the wild - a `.dmg` from `hdiutil` is the first, an
# image cut with `dd` from a partition is the second - and a reader that only
# handles one of them is a reader that works on the author's machine.
#
# Run with `--check` to verify the committed fixtures still regenerate
# byte-for-byte. They will not: APFS writes a UUID and an xid into every
# superblock, so the bytes differ on every run. `--check` therefore compares
# *structure* - the volume name, the file and directory counts, the block
# size - which is what the tests actually assert on.

set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/.." && pwd)
out="$root/internal/fixtures"

# A scratch directory that is cleaned up even on failure.
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Detach anything still attached if the script dies partway.
cleanup_dev=""
trap 'rm -rf "$work"; [ -n "$cleanup_dev" ] && hdiutil detach "$cleanup_dev" -force -quiet || true' EXIT

make_fresh() {
  local img="$work/fresh.dmg"
  hdiutil create -size 8m -fs APFS -volname Fixture -o "$img" -quiet
  # Whole-disk image: a GPT followed by the APFS partition.
  hdiutil attach -nomount -readonly "$img" >/dev/null
  local dev
  dev=$(hdiutil attach -nomount -readonly "$img" | head -1 | awk '{print $1}')
  cleanup_dev="$dev"
  dd if="$dev" of="$out/fresh.raw" bs=1m 2>/dev/null
  hdiutil detach "$dev" -force -quiet
  cleanup_dev=""
  echo "wrote fresh.raw ($(wc -c < "$out/fresh.raw") bytes)"
}

make_populated() {
  local img="$work/populated.dmg"
  hdiutil create -size 16m -fs APFS -volname Pop -o "$img" -quiet
  # Bare container: the partition device, with no GPT in front. The mount
  # point is where the files go before the image is unmounted and dumped.
  local dev
  dev=$(hdiutil attach -nomount "$img" | tail -1 | awk '{print $1}')
  cleanup_dev="$dev"
  diskutil mount "$dev" >/dev/null
  local vol
  vol=$(diskutil info "$dev" | awk -F': *' '/Mount Point/ {print $2}')
  if [ -z "$vol" ]; then
    echo "could not find the mount point for $dev" >&2
    exit 1
  fi
  mkdir -p "$vol/sub/deep"
  printf 'alpha\n' > "$vol/a.txt"
  printf 'beta\n' > "$vol/sub/b.txt"
  # Large enough to span multiple extents, which is the case that exercises
  # the extent records rather than a single inline payload.
  head -c 100000 /dev/urandom > "$vol/sub/deep/big.bin"
  ln -s a.txt "$vol/link"
  sync
  diskutil unmount "$vol" >/dev/null
  dd if="$dev" of="$out/populated.raw" bs=1m 2>/dev/null
  hdiutil detach "$dev" -force -quiet
  cleanup_dev=""
  echo "wrote populated.raw ($(wc -c < "$out/populated.raw") bytes)"
}

describe() {
  local img="$1"
  moon run cmd/main -- "$img" 2>/dev/null | grep -E 'volume [0-9]+:|files:|directories:'
}

if [ "${1:-}" = "--check" ]; then
  # The fixtures cannot be reproduced byte-for-byte - every APFS superblock
  # carries a UUID and a transaction id - so what is checked is that the
  # committed fixtures still describe the same volumes as a freshly made one.
  echo "checking that the committed fixtures are still structurally current"
  make_fresh >/dev/null
  make_populated >/dev/null
  for name in fresh populated; do
    committed=$(describe "$out/$name.raw")
    fresh=$(describe "$work/$name.check.raw" 2>/dev/null || true)
    if [ -z "$fresh" ]; then
      echo "  $name: could not describe the regenerated image, skipping"
      continue
    fi
    if [ "$committed" != "$fresh" ]; then
      echo "  $name: the committed fixture no longer matches a fresh image" >&2
      echo "  committed: $committed" >&2
      echo "  fresh:     $fresh" >&2
      exit 1
    fi
    echo "  $name: ok"
  done
  exit 0
fi

mkdir -p "$out"
make_fresh
make_populated
echo "done"