# Working notes for this repository

Notes for whoever picks this up next, human or otherwise. The README says what
the library does; this says where the format bit back.

## The three bugs the fixtures found

All three were invisible to anything but real bytes, and all three are
recorded here because they are the shape of mistake this format invites.

**B-tree node fields are two bytes each.** `btn_flags` and `btn_level` are
`u16`. Reading them as `u32` shifts `btn_nkeys` by four bytes, so it reads the
high half of `btn_table_space.len` and reports 29,360,128 keys for a node with
one entry. Check every field width against `DiskStruct.h` before reading it;
APFS mixes `u16`, `u32` and `u64` inside the same header.

**The table of contents is two runs, not one.** A fixed-size node stores
`kvoff_t` = (key offset `u16`, value offset `u16`), so a 4-byte slot holds two
fields. The key offsets are the first half of the table space and the value
offsets start halfway through. Reading a slot as one little-endian `u32`
combines them: a key at 0 and a value at 16 becomes 1,048,576, which indexes a
megabyte past the start of a 4 KiB block.

**Values are read backward, and the root stops early.** A value's offset is
measured *backward* from the end of the value area, and a root node's value
area ends 40 bytes before the block does because `btree_info_t` lives there.
Both have to hold at once.

## Volume superblock offsets

Read fields by absolute offset (`read_u64_at(bytes, 264L, ...)`), not by
walking a cursor. `apfs_superblock_t` has a reserved gap that the reference
struct does not name: `apfs_fs_flags` is at 264 on disk, and `apfs_volname` at
704, neither of which is where the published field sizes put them. One wrong
skip silently shifts every field after it - the first version of this parser
read the volume name out of a UUID.

These offsets were pinned by dumping the region and finding `newfs_apfs` at
272 and the volume name at 704:

```
256  last modification time
264  apfs_fs_flags                  (1 = APFS_FS_UNENCRYPTED)
272  apfs_formatted_by             ("newfs_apfs (2811.160.7.0.4)")
704  apfs_volname
```

## The checksum sums to zero

`Fletcher64(words[2..])` then `Fletcher64(words[0..2], state)` must equal
`(0, 0)`. Not "compare against the stored value" - fold the stored value in
last and require zero. Both `0x0000000000000000` and `0xFFFFFFFFFFFFFFFF` in
the checksum field mean "no checksum": an unwritten block and a block whose
producer skipped it (the space manager's bitmaps). Rejecting either makes the
reader refuse a good container.

## Fixtures

`internal/fixtures/*.raw` are checked in and were produced by macOS. Regenerate
with `scripts/make_fixtures.sh` on a Mac. They cannot be reproduced
byte-for-byte - every superblock carries a UUID and a transaction id - so
`--check` compares the volume description instead of the bytes.

`fresh.raw` is a whole-disk image (GPT, container at byte 20480) and
`populated.raw` is a bare container (container at byte 0). Both shapes occur in
the wild and both are tested; a reader that only handles one works on its
author's machine only.

## The audit, and what it found

The tests were written after the reader, which is backwards. An audit mutated
each guard and checked a test went red. Four guards had no test that could
reach them:

- **`pick_newer`, the object-map tie-break.** Every container here has one
  mapping per object, so a rule about choosing between several never ran. It
  is now a pure function with direct tests.
- **`entry`'s variable-size branch.** The object map is fixed-size; the
  filesystem tree is not. Block 122 of `populated.raw` is a real variable-size
  node with 36 entries and is what the test uses.
- **the ten-bit name-length mask.** Every name macOS wrote here is under 32
  bytes, so a five-bit mask gives the same answer on every fixture. Reaching
  it needs a name of 33 bytes or more, which is built from key bytes in
  `unit_wbtest.mbt` rather than hunted for in an image.
- **the `nx_fs_oid` loop bound.** Every real container has its volume in slot
  0, so `slot < 99` and `slot < 100` read the same thing. The test moves the
  only volume to slot 99 in memory.

Three tests also did not test what they were named for:

- "a block size that disagrees with the superblock": passed the real image at
  the wrong size, and the *checksum* failed first. Rewriting `nx_block_size`
  and recomputing the block's checksum is what reaches the block-size check.
- "a block that verifies but is too short for its header": the block was 4096
  bytes. Split into two tests, one for the all-ones checksum and one for a
  block with no room for its own checksum.
- "usage is printed when no path is given": nothing observed any printing.
  Renamed to what it checks.

Lessons that generalise: a mutation that survives may be an *equivalent*
rewrite rather than a gap - check the mutation before believing it. Two here
were (`half = tlen` reads past the table into zeroes, which happens to find
the same offset). And when several refusal tests all assert `Err(_)`, they
cannot tell a right refusal from a wrong one.

## The value-offset bug, and why it hid

`voff` is measured backward from the end of the value area to the **start** of
the value; the value extends forward from there. It is *not* the distance to
the end, so subtracting `vlen` as well lands one record late.

That wrong version shipped and passed every test, because the tests only
checked key bytes and key lengths. The neighbouring record decodes as a struct
with plausible numbers in every field: `paddr` came out as 68719476752 instead
of 131, `file_id` as 8386114176404160524 instead of 3. Nothing was out of
range, so nothing raised.

The lesson is not "check the value too" - it is that a test asserting a
*length* cannot catch a positioning error, because a record read one byte off
is still the same length. Assert a field whose value is independently known:
`file_id == 3` is `PRIV_DIR_INO_NUM`, `paddr == 131` is the block that holds
the tree.

## The volume object map, and the offsets it cost

`apsb_root_tree_oid` is a virtual id resolved through the **volume's** map,
which is not the container's. The chain is
`apsb_omap_oid` -> `omap_phys_t.om_tree_oid` -> query the map for
`apsb_root_tree_oid` -> physical block. `apsb_omap_oid` is physical because an
object map cannot be found by a lookup inside itself.

Getting this right meant moving three offsets. The published
`apfs_superblock_t` puts `apsb_omap_oid`, `apsb_root_tree_oid` and
`apsb_extentref_tree_oid` at 120, 128 and 136; the images this reader was
checked against hold them at **128, 136 and 144**. Reading 120 yields the
`omap_phys_t` header word of a *different* object, which is a plausible block
number, so nothing fails - it just resolves to the wrong thing. The offsets
here are the ones the bytes support, and the comment in `volume.mbt` says so
rather than claiming agreement with the reference.

The `FileSystem` type keeps both numbers: `root_oid` is what the superblock
names, `root_block` is what the map answered. Error messages quote the oid
because that is the field an operator can find on disk.

A child pointer inside an interior node is another virtual id and is resolved
through the same map. `FileSystem::walk` is the one implementation of that rule;
`entries`, `inode` and `readlink` all go through it, because three copies of the
descent rule would be three places to get it wrong.

A volume needs a second level sooner than expected: the 16 MB fixture's tree is
a single leaf, while a 24 MB volume with 120 files made during development had
a level-1 root with 13 children, and the committed 4 MB `deepmap.raw` (2400
files) has a three-level tree. Refusing interior nodes made the reader work on
small images and nothing else, which is not a boundary anyone would accept.

The descent has a depth limit. A crafted image whose child points back at an
ancestor recursed until it segfaulted - for a tool whose purpose is reading
damaged images, crashing is the worst available answer. `MAX_TREE_DEPTH` turns
it into a diagnosis. Found by building the corrupted image, not by reading the
code.

## File data is not metadata

Two things cost time here and both look correct when wrong:

- the size is not in the inode's fixed part. `j_inode_val_t` is 92 bytes and
  names no length; that lives in an xfield of type `DSTREAM`. The extent list
  is not a substitute: the last run is padded to a block boundary, so a
  100000-byte file has a 102400-byte extent and reading the extents gives the
  wrong length;
- xfields are a count, then all the headers, then all the payloads, each padded
  to eight bytes. Reading them interleaved also parses and produces a name with
  its first four bytes eaten.

And file *data* blocks are not objects. They have no header and no Fletcher-64,
so `Container::block` rejects them on a checksum they never had - which surfaces
as a block number in the billions rather than as a missing checksum.

## Toolchain habits

- `moon fmt` and `moon check --deny-warn` must both be clean. The CI runs
  `moon fmt --check` and fails on any warning.
- `moon test --target wasm-gc` as well as native. `Int` is 32 bits on wasm and
  64 on native, which is why every offset here is `Int64`.
- `derive(Debug)` on the public types is used by tests through
  `@debug.inspect`; `Show` impls were removed because nothing used them.

## What is deliberately missing

Each of these is reported as `Unsupported` rather than half-implemented, and
the distinction matters: a reader that guesses returns wrong answers that look
like right ones.

- encrypted volume data (the keybag machinery): `read_file` refuses with
  `Unsupported`; the metadata and a listing still work
- compressed file data (`com.apple.decmpfs`) - the bytes are not the file's
  bytes and the decompressor is not here; `read_file` returns what the extents
  hold (usually nothing) rather than decompressing
- snapshot traversal
- any writing at all

Object maps with interior nodes *were* on this list and no longer are: the
map search descends them. A 4 MB volume with 2400 files made by macOS has a
volume map at level 1 (root block 270, children 274 and 271); the committed
`deepmap.raw` is that image. See "The object map with interior nodes" below.
## The mutation sweep, as of 0.4.2

Every guard in the reader and the CLI was mutated in place and the suite was
run to see whether any test went red. Three survivors remain, each checked by
hand and each an *equivalent* rewrite rather than a missing test:

- **`headers_end > len` in `xfield`.** Dropping it still returns `None` for
  every input: the per-entry `data_at + size > len` check catches the same
  corrupt record one loop step later. Same answer, same error.
- **`v = v / 8` -> `v >> 3` in `octal`.** Identical for every non-negative
  value, and `mode` is never negative.
- **the `cat` sentinel `-1` -> `0`.** It only moves the default when
  `--extract` is absent, and `--extract` always sets it; no test exercises the
  default because there is no behaviour behind it.

The CLI's failure paths are also covered as of 0.4.3: the exit code is the
thing a script reads, so three places that printed an error and returned 0 -
a volume whose tree will not read, a truncated image, an unknown option - now
have tests that fail when the fix is reverted. See CHANGELOG 0.4.3.

Two previously listed items were wrong and are fixed:

- `number >= self.block_count` in **`Container::block`** is *not* a survivor -
  three tests kill it. The copy that survived was the one in **`raw_block`**,
  which no test reached; `unit_wbtest.mbt`'s "raw_block refuses a block number
  past nx_block_count too" now does;
- `4 + dlen > vb.length()` in `readlink` is killed by the symlink-overrun test
  when the whole guard is deleted. Only nudging the comparison by one
  (`+ 1`) survives, and that is because the fixture's 4000 is far past any
  adjacent boundary - not because the test is weak.

Two more guards came out of this audit as genuine gaps and now have tests:

- **the depth limit** `MAX_TREE_DEPTH` (16). The cycle test only asserted that
  the message contained "ancestor", which reads the same at any depth: it
  stayed green with the limit raised to 1000. It now asserts the message says
  `descended 17 levels`;
- **the name-length mask** `DREC_NAME_LEN_MASK` (0x3FF). The longest name in
  the test was 49 bytes, which only tells a 5-bit mask apart; a 6-bit mask
  (0x3F, 63 max) decoded it whole. The test now uses a 200-byte name. An
  8-bit mask (0xFF, 255 max) is equivalent for every name APFS allows, since
  the format caps names at 255 bytes.

The lesson: **a mutation that survives because the program is still correct
has not found a bug.** Treating every survivor as a gap produces tests that
assert tautologies. But "it survived" is a claim about *which line* was
mutated as much as about the test, and a sweep that edits by substring can hit
the wrong one of two identical guards.

## The object map with interior nodes

MacOS switches a volume's object map from a single leaf to a root with two
children somewhere around two thousand inodes. It was listed as unsupported
until a 2300-file image showed what that costs: the volume superblock parsed,
the listing printed its counts, and then `search_map` saw `level == 1` and
stopped - a volume with 2300 names reported as unreadable.

The descent is the ordinary B-tree rule, and two details are easy to get
wrong:

- an interior entry's key is still `omap_key_t` (oid, xid) and its value is a
  single `oid_t`. The child to follow is the **last** entry whose key is not
  greater than the target: the entries are lower bounds of their children's
  ranges, so the first key of a leaf is >= its entry in the parent. In the
  2400-file image the root holds `(1028, 4) -> 274` and `(1140, 3) -> 271`;
  oid 1028 and everything up to 1139 goes left;
- a child's value is a physical block number, and the block's own `oid`
  must equal it. The descent checks that rather than trusting the entry: the
  cheapest wrong image is an entry naming block 0, which parses as a node
  and fails far from the cause.

The depth is bounded the same way the filesystem tree's is (`MAX_MAP_DEPTH`),
because an entry naming its own block is one edited u64 away and a reader
that recurses forever on a crafted image is worse than one that refuses it.
