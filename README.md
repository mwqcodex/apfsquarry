# apfsquarry

[![CI](https://github.com/mwqcodex/apfsquarry/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/mwqcodex/apfsquarry/actions/workflows/ci.yml)
[![mooncakes.io](https://img.shields.io/badge/mooncakes.io-mwqcodex%2Fapfsquarry-blue)](https://mooncakes.io/docs/mwqcodex/apfsquarry)

Reads Apple File System (APFS) disk images in pure MoonBit: containers,
checkpoints, volumes, both object maps, B-trees, every name in the directory
tree, and the bytes behind every file. No macOS, no `mount`, no Apple
framework, no FUSE.

APFS is the filesystem behind every Mac boot volume, every external drive
macOS formats, and every iOS device backup. Reading one without mounting it is
what a CI job on Linux needs to do to check a build artifact, what a backup
tool needs to do to read a sparse bundle, and what an incident responder needs
to do to look at a disk that is not the one they are booted from. Every tool
that does it today is either macOS-only (`diskutil`, `hdiutil`) or a FUSE
driver with a C++ dependency. This is neither.

```
$ moon run cmd/main -- --list internal/fixtures/populated.raw
internal/fixtures/populated.raw: 16736256 bytes
container at byte 0
  block size:  4096
  blocks:      4086
  next xid:    7
  volumes:     1

volume 0: Pop
  oid:         1026
  files:       26
  directories: 6
  encrypted:   false
  case-insensitive: true
  formatted by: newfs_apfs (2811.160.7.0.4)
  incompat:    0x1
  fs tree oid: 1028
  fs tree: oid 1028 at block 137
  entries: 12
    1/private-dir  d  inode 3
    1/root  d  inode 2
    2/sub  d  inode 18
    2/link  l  inode 23
    2/a.txt  f  inode 20
    2/.fseventsd  d  inode 16
    16/fseventsd-uuid  f  inode 17
    16/0000000007107c6e  f  inode 24
    16/0000000007107c6f  f  inode 25
    18/deep  d  inode 19
    18/b.txt  f  inode 21
    19/big.bin  f  inode 22
```
```
$ moon run cmd/main -- --list --long internal/fixtures/populated.raw
internal/fixtures/populated.raw: 16736256 bytes
container at byte 0
  block size:  4096
  blocks:      4086
  next xid:    7
  volumes:     1

volume 0: Pop
  oid:         1026
  files:       26
  directories: 6
  encrypted:   false
  case-insensitive: true
  formatted by: newfs_apfs (2811.160.7.0.4)
  incompat:    0x1
  fs tree oid: 1028
  fs tree: oid 1028 at block 137
  entries: 12
    1/private-dir  d  040644  0  0 ext  inode 3
    1/root  d  040755  0  0 ext  inode 2
    2/sub  d  040755  0  0 ext  inode 18
    2/link  l  120755  0  0 ext  inode 23
    2/a.txt  f  100644  6  1 ext  inode 20
    2/.fseventsd  d  040700  0  0 ext  inode 16
    16/fseventsd-uuid  f  100600  36  1 ext  inode 17
    16/0000000007107c6e  f  100600  130  1 ext  inode 24
    16/0000000007107c6f  f  100600  71  1 ext  inode 25
    18/deep  d  040755  0  0 ext  inode 19
    18/b.txt  f  100644  5  1 ext  inode 21
    19/big.bin  f  100644  100000  1 ext  inode 22
```
```
$ moon run cmd/main -- --extract=22:/tmp/big.bin internal/fixtures/populated.raw
  extract: inode 22 (big.bin) -> /tmp/big.bin (100000 bytes)
$ shasum -a 256 /tmp/big.bin
f6e11f58a29c75773af6311623cf103268a536cb3d0b7bef268f1a95a1005909  /tmp/big.bin
```

## Version and compatibility target

APFS has no single version number field. What a container declares is a set
of incompatible-feature bits in `nx_incompatible_features`, and a volume
declares another set in `apfs_incompatible_features`, plus the name and build
of the formatter in `apfs_formatted_by`.

This reader targets **APFS version 2**: a container with
`nx_incompatible_features` bit 1 (`VERSION2`) set, and no incompatible bit
outside the set it knows. Every image in the repository was written by macOS
26.6 (`newfs_apfs (2811.160.7.0.4)`) and says `VERSION2`. What is refused,
by name, is:

- **version 1 containers** (bit 0 instead of bit 1) - the early layout,
  whose offsets this reader was not checked against;
- **unknown container or volume incompatible bits** - a bit not in the
  known set means the format has said the layout may differ, and guessing is
  how a reader returns plausible wrong answers. The sets known here:
  - container: `VERSION2` (0x2), `FUSION` (0x100, itself refused - see below);
  - volume: `CASE_INSENSITIVE` 0x1, `DATALESS_SNAPS` 0x2, `ENC_ROLLED` 0x4,
    `NORMALIZATION_INSENSITIVE` 0x8, `INCOMPLETE_RESTORE` 0x10,
    `SEALED_VOLUME` 0x20, `EXTENT_PREALLOC_FLAG` 0x80. Bits 0x40 and 0x100
    are refused: the two reference headers name them differently, and a bit
    whose meaning is not agreed cannot be said to leave the layout unchanged;
- **Fusion containers** (bit 8): the second tier is a separate device, so the
  first tier alone is a container with blocks missing.

The full set of things the reader is built and tested against:

| Area | Read | Not read |
| --- | --- | --- |
| Container | version 2, 4 KiB blocks, single tier, GPT or bare | Fusion, version 1, unknown incompat bits |
| Volumes | superblock, name, counts, flags, formatter name, incompat bits | roles beyond the superblock |
| Object maps | container and volume maps, any depth reached in testing (0 and 1) | - |
| Filesystem tree | any depth (0..2 seen), interior and leaf nodes | records other than inode, dir record, xattr, extent |
| File data | uncompressed extents, including holes and multiple runs | compressed (`com.apple.decmpfs`), encrypted volume data |
| Names | UTF-8, up to 255 bytes, case-sensitive and case-insensitive volumes | Unicode normalisation (names are returned as stored) |
| Snapshots | the snapshot tree oid in each object map (`omap_phys_t`) | browsing a snapshot |

The images the tests read were made by macOS 26.6, whose formatter version
is `2811.160.7.0.4`; `--list` prints that string and the volume's incompat
bits so a caller can see what it is reading.

## What it reads

- **The container**: `NXSB` superblock, block size, block count, the
  checkpoint descriptor and data areas, the container's object map, and the
  virtual object ids of every volume in it;
- **Object headers and checksums**: every object is a 32-byte header plus a
  body, and the header carries a Fletcher-64 checksum over the whole block. A
  damaged block is reported, not silently read;
- **B-trees**: the node layout shared by every index in a container - the two
  maps, the filesystem tree, the extent tree. Both fixed-size and
  variable-size key/value layouts;
- **Volumes**: `APSB` superblock, name, file and directory counts, encryption
  and case-sensitivity flags, and the virtual object ids of the volume's own
  object map and filesystem tree;
- **Directory entries**: every name in the volume's filesystem tree, with the
  inode it points at, whether it is a file, a directory or a symlink, and the
  parent it belongs to. `FileSystem::list(inode)` returns one directory; the
  entries are grouped by parent because APFS stores no paths, only
  `(parent inode, name)` pairs;
- **File contents**: `FileSystem::read_file(inode)` returns a file's bytes.
  The size comes from the inode's `DSTREAM` xfield - not from the extent list,
  whose last run is padded to a block boundary - and the bytes are gathered
  from the file-extent records, which may be several runs with holes between
  them. `FileSystem::inode(inode)` gives the mode, size, name and extent list;
  `readlink(inode)` gives a symlink's target, which APFS stores as an xattr
  rather than a data stream. `FileSystem::inodes()` returns every inode from
  one walk as a table, which is what `--list --long` uses: a `inode(id)` per
  listed entry is a whole-tree scan per row, 16 seconds on the 2400-file
  fixture against under half a second through the table;
- **Multi-level filesystem trees**: a volume with more than a leaf's worth of
  records has an interior root, and the walk descends through it, resolving
  each child through the volume's own object map. The committed `deepmap.raw`
  (2400 files, 4 MB) has a three-level tree - root at level 2 - and reads in
  full;
- **Multi-level object maps**: an object map is a B-tree too, and macOS moves
  a volume's map from one leaf to a root with two children at around two
  thousand inodes. The map search descends interior nodes, following the
  child whose key range covers the oid; children are physical blocks whose
  header `oid` must equal the block number the entry named. The committed
  `deepmap.raw` (2400 files, 4 MB) is exactly this shape;
- **A `--long` listing**: `--list --long` adds each entry's mode, size and
  extent count, which needs the inode lookup rather than the directory record
  alone. The modes match `ls -l` on a live volume, sticky bit included;
- **Images in either shape**: a bare container (as cut from a partition
  device) or a whole-disk image with a GPT in front of it. The container is
  located either way, by scanning for a superblock that passes its checksum.

## What it does not read

Stated plainly, because a reader that does not say where it stops is a reader
whose wrong answers look like right ones.

- **Encrypted volume data.** The volume metadata is readable and this
  library reports the volume as encrypted, and a listing still works; the
  file data is ciphertext and the keybag machinery to produce a key is not
  implemented. `read_file` refuses with `Unsupported` rather than handing
  back ciphertext as if it were the file;
- **Writing.** Nothing in this library writes to an image. Writing APFS means
  maintaining the checkpoint chain and the space manager, which is a different
  project;
- **Compressed file data.** A file whose content is compressed
  (`com.apple.decmpfs`) stores bytes in the xattr, not in its extents, and
  this reader has no decompressor. `read_file` on such a file returns the
  extent bytes it can see - usually nothing - rather than decompressing;
- **Snapshots as a browsing mode.** The snapshot metadata tree's oid is parsed
  but walking history is not implemented.

## Checksums are the point

An APFS block's Fletcher-64 checksum verifies by *summing to zero*, not by
matching a value:

```
fold words[2..]        -> running state
fold words[0..2] into  -> must be (0, 0)
```

The two checksum words are folded in last, after the body. Doing it the other
way round makes the accumulator depend on the value being checked, and every
block appears valid. This is the single easiest thing to get wrong in the
whole format, and it is why `block.mbt` is a separate layer with its own
tests: a block that does not verify means the bytes are not what was written,
and continuing to parse them produces a directory listing assembled out of
half-written metadata.

Two checksum values are not checksums at all: all-zero means the block was
never written, and all-ones means the producer chose not to checksum it (the
space manager's bitmaps are written that way). Both are accepted, and the test
that sweeps every block of a real container found both.

## Virtual object ids are not block numbers

This is the second thing that makes APFS different from reading, say, ext4.
`nx_fs_oid[0]` in a fresh image reads as **1026**. Block 1026 is in the middle
of nothing. The volume superblock is at whatever physical block the container's
object map says object 1026 lives at - block **90** in the fixture.

There are two maps and they are not interchangeable: the container's answers
questions about volume superblocks, and each volume's answers questions about
everything inside that volume. Resolving a file's inode through the container's
map returns a plausible block number that is wrong. The reader follows both,
each in its own place: `container.mbt` for `nx_fs_oid`, `fs.mbt` for
`apsb_root_tree_oid`. They share one search function because the key and value
types are the same - a second copy would be a second place for the value-offset
rule to be wrong.

The chain is worth stating because it is not the obvious one. `apsb_omap_oid`
is a *physical* block number: an object map cannot be found by a lookup inside
itself, so the format fixes it in place. Only the map's B-tree root answers by
virtual id. In the fixture the volume superblock at block 90 names map block
85, and querying that map for oid 1028 returns block 89 - a node of subtype
`OBJECT_TYPE_FSTREE`. An older superblock in the same image names a different
map and gets a different tree at the same oid, which is what makes the chain
observable: a reader that scanned for the highest `xid` would return the newest
tree for every superblock and look correct on the newest one.

## Layout of the library

| File | What it holds |
| --- | --- |
| `apfs.mbt` | the error type, hex formatting, image scanning |
| `block.mbt` | the object header, Fletcher-64, block reads |
| `btree.mbt` | the B-tree node layout, both key/value forms |
| `container.mbt` | `NXSB`, the container object map, volume lookup |
| `volume.mbt` | `APSB`, volume fields |
| `fs.mbt` | the volume's object map, `FSTREE` records, directory entries |
| `inode.mbt` | inodes, file extents, xattrs, reading a file's bytes |

The split follows the format, not the file sizes: a bug in the checksum is not
a bug in the B-tree, and a test that fails should say which layer it was in.

## Tests

```
moon test --target native
moon test --target wasm-gc
moon test --target js
```

100 tests: 39 that read the committed images and exercise the format end to end,
40 that cover the edges the fixtures do not reach, and 21 for the command line.

The edge cases are every error variant
rendered, a block size of zero, a negative block number, an unmapped virtual
object id, an entry index past the end of a node, a block that verifies but is
too short for its header, and the length boundaries on a directory record's
key and value.

All three backends, because `Int` is 32 bits on wasm-gc and js and 64 on native,
and every offset here is an `Int64` precisely so that they agree.

The fixtures in `internal/fixtures` were written by macOS: `fresh.raw` by
`hdiutil create -fs APFS` as a whole-disk image, `populated.raw` cut from
the partition device of a volume with directories, a symlink and a 100 KB
file, and `deepmap.raw` a 4 MB volume with 2400 empty files, whose object map
is a root with two children rather than one leaf. `scripts/make_fixtures.sh`
regenerates them on macOS.

Eighteen tests are too, each building its image in memory: `populated.raw` or
`deepmap.raw` with a handful of bytes changed and that block's checksum
recomputed. Among them: a second occupied `nx_fs_oid` slot, a
superblock whose block size disagrees with the reader's, a volume map that
answers with a valid block of the wrong kind, three names rewritten in place to
reach the 2-byte, 3-byte and invalid UTF-8 paths, the only volume moved to
slot 99 of 100, a file in two runs with a hole between them, a symlink whose
target length overruns its record, the map root pointing at itself, and the
version / incompat / Fusion refusals. They exist because a real image cannot
reach the check they reach, and a derivation in code is the version a reader
can audit - a binary diff is not.

The tests that matter are the ones that use those bytes rather than bytes
assembled by hand. Three bugs were found by reading those bytes by hand, and
the tests were written afterwards to pin them:

1. `btn_flags` and `btn_level` are two bytes each; reading them as four
   shifted the node header by two bytes per field, and a one-entry node
   reported 29,360,128 keys;
2. the table of contents is two parallel runs of 4-byte slots, not one run of
   8-byte records - read as one run, a key at offset 0 and a value at offset
   16 combine into 1,048,576 and index a megabyte into a 4 KiB block;
3. `apfs_volname` sits at byte 704 of the volume superblock, not at the 696
   the published struct sizes add up to, because of a reserved gap the
   reference does not spell out. Parsed wrong, the volume name came out of a
   UUID as `"\u{02}"` and 16 files reported as 0.

None of those are visible to a fixture written by someone who already believes
they know the layout.

Writing the tests afterwards is a hazard, and this suite has been audited for
it. The audit mutated each guard in turn and checked that a test went red. The
surviving mutations were all one of two things, and telling them apart matters:

- **a real gap.** The "keep the newest xid" rule in the object map, the
  variable-size branch of `entry`, the ten-bit name-length mask, and the loop
  bound over `nx_fs_oid`. Each had no input that could reach it. The first two
  now have tests against real nodes; the mask needed a name longer than 32
  bytes, which no macOS-made fixture has, so it is tested on constructed key
  bytes; the loop bound needed the volume moved to the last slot;
- **an equivalent mutant.** Reading the table of contents' two halves as one
  run, or overrunning `nx_fs_oid` by one slot, happens to find the same answer:
  the bytes past the end are zero. A mutation that survives because the program
  is still correct has not found a bug, and chasing it with a fixture that
  cannot exist would be worse than leaving it. Those cases are written down
  here rather than papered over.

Three tests also turned out not to test what their names said: one asserted
that a bad block size was refused but the checksum fired first; one was named
for a short block and used a full one; one claimed the usage text was printed
and never observed it. Those are fixed, and the block size is now rewritten
with its checksum recomputed so the block-size check can be reached at all.

## Reference

The format comes from Apple's *Apple File System Reference*, which describes
the container, the checkpoints and the encryption design but stops short of
publishing every object layout. The layouts here were transcribed from the two
independent readers that exist - `apfs-fuse` (GPL-2.0) and the Linux kernel's
`apfs` module - and cross-checked against bytes macOS wrote. No code from
either is used; what was taken is the struct layout, which is a fact about the
format rather than an implementation.

License: Apache-2.0.