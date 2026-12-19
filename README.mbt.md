# apfsquarry

Reads Apple File System (APFS) disk images in pure MoonBit: containers,
checkpoints, volumes, and the object maps that connect them. No macOS, no
`mount`, no Apple framework.

APFS is the filesystem behind every Mac boot volume, every external drive
macOS formats, and every iOS device backup. Reading one without mounting it is
what a CI job on Linux needs to do to check a build artifact, what a backup
tool needs to do to read a sparse bundle, and what an incident responder needs
to do to look at a disk that is not the one they are booted from. Every tool
that does it today is either macOS-only (`diskutil`, `hdiutil`) or a FUSE
driver with a C++ dependency. This is neither.

```
$ moon run cmd/main -- --list internal/fixtures/populated.raw
internal/fixtures/fresh.raw: 8388608 bytes
container at byte 20480
  block size:  4096
  blocks:      2038
  next xid:    3
  volumes:     1

volume 0: Pop
  oid:         1026
  files:       26
  directories: 6
  encrypted:   false
  case-insensitive: true
  fs tree oid: 138
  entries: 12
    1/private-dir  d  inode 3
    1/root  d  inode 2
    2/sub  d  inode 18
    2/link  l  inode 23
    2/a.txt  f  inode 20
    2/.fseventsd  d  inode 16
    16/fseventsd-uuid  f  inode 17
    18/deep  d  inode 19
    18/b.txt  f  inode 21
    19/big.bin  f  inode 22
```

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
- **Images in either shape**: a bare container (as cut from a partition
  device) or a whole-disk image with a GPT in front of it. The container is
  located either way, by scanning for a superblock that passes its checksum.

## What it does not read

Stated plainly, because a reader that does not say where it stops is a reader
whose wrong answers look like right ones.

- **Encrypted volumes.** The volume metadata is readable and this library
  reports the volume as encrypted; the file data is not, and the keybag
  machinery to produce a key is not implemented;
- **Writing.** Nothing in this library writes to an image. Writing APFS means
  maintaining the checkpoint chain and the space manager, which is a different
  project;
- **Object maps with interior nodes.** Every container this reader has been
  pointed at has a single-leaf map. A map large enough to need a second level
  is reported as unsupported rather than searched wrongly;
- **Snapshots.** The snapshot metadata tree's oid is parsed, but walking it and
  reading historical versions of a file is not implemented;
- **File contents.** Names and inodes are read; the bytes behind a file are
  not. The extent records (type 5) are in the same tree and would be the next
  step, but this reader does not decode them yet;
- **The volume object map.** `apsb_root_tree_oid` is a virtual id that has to
  be resolved through the volume's own map, and that map's location is reached
  through a chain this reader does not follow - the `apsb_omap_oid` values in
  real images do not resolve through the container's map. The filesystem tree
  is found by scanning for `FSTREE` nodes and taking the highest `xid`
  instead. That is stated here because it is weaker: it would return a tree
  the volume has abandoned, and cannot tell two volumes' trees apart.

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
map returns a plausible block number that is wrong.

## Layout of the library

| File | What it holds |
| --- | --- |
| `apfs.mbt` | the error type, hex formatting, image scanning |
| `block.mbt` | the object header, Fletcher-64, block reads |
| `btree.mbt` | the B-tree node layout, both key/value forms |
| `container.mbt` | `NXSB`, the container object map, volume lookup |
| `volume.mbt` | `APSB`, volume fields |

The split follows the format, not the file sizes: a bug in the checksum is not
a bug in the B-tree, and a test that fails should say which layer it was in.

## Tests

```
moon test --target native
moon test --target wasm-gc
```

42 tests: 12 that read the committed images and exercise the format end to
end, 22 that cover the edges the fixtures do not reach, and 8 for the command
line. The edge cases are every error variant
rendered, a block size of zero, a negative block number, an unmapped virtual
object id, an entry index past the end of a node, a block that verifies but is
too short for its header.

Both backends, because `Int` is 32 bits on one and 64 on the other, and every
offset here is an `Int64` precisely so that the two agree.

The fixtures in `internal/fixtures` were written by macOS: `fresh.raw` by
`hdiutil create -fs APFS` as a whole-disk image, and `populated.raw` cut from
the partition device of a volume with directories, a symlink and a 100 KB
file. `scripts/make_fixtures.sh` regenerates them on macOS.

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
it. The audit mutated each guard in turn and checked that a test went red. Two
guards turned out to have no test that could catch them, because no fixture
reached them:

- the "keep the newest xid" rule in the object map. Every container this
  reader has met has one mapping per object, so the tie-break never ran. It is
  now a separate function with its own tests;
- the variable-size branch of `entry`, which the filesystem tree needs and the
  object map never uses. It is now tested against a real filesystem-tree node
  from the image.

Three tests also turned out not to test what their names said: one asserted
that a bad block size was refused but the checksum fired first; one was named
for a short block and used a full one; one claimed the usage text was printed
and never observed it. Those are fixed, and `wrong_block_size.raw` exists so
the block-size check can be reached at all.

## Reference

The format comes from Apple's *Apple File System Reference*, which describes
the container, the checkpoints and the encryption design but stops short of
publishing every object layout. The layouts here were transcribed from the two
independent readers that exist - `apfs-fuse` (GPL-2.0) and the Linux kernel's
`apfs` module - and cross-checked against bytes macOS wrote. No code from
either is used; what was taken is the struct layout, which is a fact about the
format rather than an implementation.

License: Apache-2.0.