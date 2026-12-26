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
  local dest="${1:-$out}"
  local img="$work/fresh.dmg"
  hdiutil create -size 8m -fs APFS -volname Fixture -o "$img" -quiet
  # Whole-disk image: a GPT followed by the APFS partition.
  hdiutil attach -nomount -readonly "$img" >/dev/null
  local dev
  dev=$(hdiutil attach -nomount -readonly "$img" | head -1 | awk '{print $1}')
  cleanup_dev="$dev"
  dd if="$dev" of="$dest/fresh.raw" bs=1m 2>/dev/null
  hdiutil detach "$dev" -force -quiet
  cleanup_dev=""
  echo "wrote fresh.raw ($(wc -c < "$dest/fresh.raw") bytes)"
}

make_populated() {
  local dest="${1:-$out}"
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
  # Read the whole disk, not the partition device: a partition slice comes
  # back empty on some macOS versions once the volume is unmounted, and the
  # point of this fixture is that the container sits at byte zero, which the
  # whole-disk read of a single-partition image gives.
  local whole="${dev%%s[0-9]*}"
  dd if="$whole" of="$dest/populated.raw" bs=1m 2>/dev/null
  hdiutil detach "$whole" -force -quiet
  cleanup_dev=""
  echo "wrote populated.raw ($(wc -c < "$dest/populated.raw") bytes)"
}

# deepmap.raw is the third committed image: a 4 MB volume with 2400 empty
# files, so the volume's object map grows from one leaf to a root with two
# children. That is the shape `search_map` used to refuse.
make_deepmap() {
  local dest="${1:-$out}"
  local img="$work/deepmap.dmg"
  hdiutil create -size 4m -fs APFS -volname DeepMap -o "$img" -quiet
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
  mkdir -p "$vol/d"
  # 2400 empty files is past the point where the volume map is a single
  # leaf: the root comes out at level 1 with two children.
  for i in $(seq -w 0 2399); do
    : > "$vol/d/f$i.txt"
  done
  sync
  diskutil unmount "$vol" >/dev/null
  dd if="${dev%%s[0-9]*}" of="$dest/deepmap.raw" bs=1m 2>/dev/null
  hdiutil detach "${dev%%s[0-9]*}" -force -quiet
  cleanup_dev=""
  echo "wrote deepmap.raw ($(wc -c < "$dest/deepmap.raw") bytes)"
}

# The damaged variants a test needs - a second occupied volume slot, a superblock
# whose block size disagrees with the reader's, a map that answers with a valid
# block of the wrong kind, names that are not ASCII, a volume in the last of
# the 100 slots - are derived in memory by the tests themselves, in
# `real_wbtest.mbt` and `unit_wbtest.mbt`. Each is a handful of changed bytes
# in a 16 MB image; committing the images would be 80 MB for four checks, and
# a derivation in code is also the version a reader can audit.

describe() {
  local img="$1"
  # Run from the module root: `moon run cmd/main` resolves relative to the
  # project, and `--check` calls this from a scratch directory.
  ( cd "$root" && moon run cmd/main -- "$img" 2>/dev/null \
      | grep -E 'volume [0-9]+:|files:|directories:' )
}

if [ "${1:-}" = "--check" ]; then
  # The images cannot be reproduced byte-for-byte - every APFS superblock
  # carries a UUID and a transaction id - so what is checked is that the
  # committed fixtures still describe the same volumes as a freshly made one.
  # The derived variants are built in memory by the tests, so the fixtures to
  # check are the two macOS wrote.
  echo "checking that the committed fixtures are still structurally current"
  mkdir -p "$work/regen"
  make_fresh "$work/regen" >/dev/null
  make_populated "$work/regen" >/dev/null
  make_deepmap "$work/regen" >/dev/null
  failed=0
  for name in fresh populated deepmap; do
    committed=$(describe "$out/$name.raw")
    regen=$(describe "$work/regen/$name.raw" 2>/dev/null || true)
    if [ -z "$regen" ]; then
      echo "  $name: could not describe the regenerated image" >&2
      failed=1
      continue
    fi
    if [ "$committed" != "$regen" ]; then
      echo "  $name: the committed fixture no longer matches a fresh image" >&2
      echo "    committed: $committed" >&2
      echo "    regen:     $regen" >&2
      failed=1
      continue
    fi
    echo "  $name: ok"
  done
  exit "$failed"
fi

#
# The multi-level tree fixture is opt-in and not committed.
#
# Every committed image is small enough that one B-tree leaf holds the whole
# filesystem tree, so the code that descends into interior nodes has no
# committed image behind it. A 24 MB volume with 120 files on it does need two
# levels. That is 24 MB for one check, so it is generated on request rather
# than checked in:
#
#   ./scripts/make_fixtures.sh --big
#
# and `moon test` picks it up when it is there, skipping otherwise.
make_multilevel() {
  local dest="${1:-$out}"
  local img="$work/multilevel.dmg"
  hdiutil create -size 24m -fs APFS -volname ML -o "$img" -quiet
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
  # 120 files is past the point where one leaf holds the tree; the root comes
  # out at level 1 with about a dozen children.
  for i in $(seq -w 0 119); do
    printf 'x' > "$vol/f$i.txt"
  done
  sync
  diskutil unmount "$vol" >/dev/null
  dd if="${dev%%s[0-9]*}" of="$dest/multilevel.raw" bs=1m 2>/dev/null
  hdiutil detach "${dev%%s[0-9]*}" -force -quiet
  cleanup_dev=""
  echo "wrote multilevel.raw ($(wc -c < "$dest/multilevel.raw") bytes)"
}

if [ "${1:-}" = "--big" ]; then
  mkdir -p "$out"
  make_multilevel
  echo "done"
  exit 0
fi

mkdir -p "$out"
make_fresh
make_populated
make_deepmap
echo "done"