# Changelog

## 0.5.2

A final pass over the CLI and the fixtures.

### Removed

- the opt-in `multilevel.raw` test and `scripts/make_fixtures.sh --big`. Its
  image was never committed, so the test only ever skipped, and the committed
  `deepmap.raw` covers a three-level tree since 0.5.0. A test that always
  skips says less than no test. The suite is 100 tests, all of which run.

### Fixed

- the usage text (``--help``) did not mention `-h`, `--help` or `--long`,
  and spelled the extract argument two ways (`--extract=INODE:PATH` in the
  synopsis, `--extract=N:P` in the list). Both now say the same thing;
- the manual macOS CI leg ran native and wasm-gc but not js, while the
  README says all three backends are run. It now runs js too.

### Docs

The README and the application document were checked against the code
line by line: the "five more variants" paragraph became the eighteen
derived-image tests that actually exist, and the version statement no
longer puts a date on version 1 that the repository cannot back up.

## 0.5.1

One performance fix found by checking the 0.5.0 fixtures, and a guard it
turned out nobody was testing.

### Fixed

- **`--list --long` on a large volume.** `print_tree` asked `fs.inode(id)`
  once per entry, and `inode(id)` walks the whole filesystem tree; 2400
  entries meant 2400 whole-tree scans, 16 seconds on `deepmap.raw`. The new
  `FileSystem::inodes()` makes one walk and returns a `Map[Int64, Inode]`,
  and `--list --long` reads from it: 0.4 seconds, output unchanged. It is
  built only when `--long` is given.
- a malformed inode or extent record is skipped by `inodes()` so a listing
  shows that entry as `<unreadable>` and keeps the rest; `inode(id)` still
  raises for the id it was asked about, and for that id only, as before.

### Tests

101, up from 98. The table is compared field for field with `inode()` for
every inode on `populated.raw`, and a 40-byte inode record is shown to be
skipped by the table while still refused by `inode(20)`. The mutation sweep
that came with this change found `inode()`'s "no inode record for {id}"
raise had no test - deleting it left the suite green - so it now has one.

## 0.5.0

Review feedback addressed: object maps with interior nodes are read instead of
refused, and the compatibility target is stated rather than implied.

### Fixed

- **object maps with interior nodes.** `search_map` raised `Unsupported` when
  the map's root was not a leaf. macOS switches a volume's map to a root with
  two children somewhere around two thousand inodes, so a 2300-file volume
  listed as an error. The search now descends: it follows the last entry whose
  key is not greater than the oid (interior entries are lower bounds of their
  children), reads the child's `oid_t`, checks the block it names has that
  oid, and continues. Depth is bounded (`MAX_MAP_DEPTH`) so a crafted
  self-referential map is a diagnosis rather than a stack overflow. The new
  committed fixture `deepmap.raw` (4 MB, 2400 files, made by `hdiutil` on
  macOS 26.6) has a level-1 volume map and a level-2 filesystem tree; its
  2400 files list in full;
- **encrypted volume data.** `read_file` on a volume whose `apfs_fs_flags`
  lacks `APFS_FS_UNENCRYPTED` returns `Unsupported` instead of handing back
  ciphertext as if it were file content. Listings on encrypted volumes still
  work.

### Added

- **the compatibility target, in code.** `read_container_at` refuses a
  version 1 container, any unknown `nx_incompatible_features` bit, and Fusion
  containers (the second tier is a separate device). `parse_volume` refuses
  any unknown `apfs_incompatible_features` bit. The known sets are named in
  the README's new "Version and compatibility target" section, alongside what
  is read and what is not;
- **`Volume.formatted_by`** (`apfs_formatted_by.id`, e.g.
  `newfs_apfs (2811.160.7.0.4)`) and **`Volume.incompatible_features`**, so a
  caller can see what wrote a volume and what it declares. `--list` prints
  both.

### Tests

98, up from 88: the multi-level map (full listing, child-oid check, cycle
depth limit), encrypted `read_file`, `formatted_by` and the incompat bits,
version 1 and Fusion refusals, and the narrowed volume incompat set. Each new
guard was mutated back out and a test went red.

### Fixtures

`deepmap.raw` (4 MB) is made by `scripts/make_fixtures.sh` alongside the other
two, and `--check` verifies it still describes the same volume.

## 0.4.3

Three failure paths that printed an error and exited 0. All three are the same
shape: a listing, a volume, or a whole command that produced nothing, with a
status a script reads as success.

### Fixed

- a truncated image listed as success. `run` caught a volume-read failure and
  skipped that volume, which is right when a container holds several volumes and
  one is damaged - but with one volume it meant the only volume failed and the
  command returned 0 over an empty listing. Now, when every volume asked for
  fails to read, the command exits 1. A whole image still exits 0;
- `--list` on a volume whose `apsb_root_tree_oid` is not in the volume's object
  map printed the tree lookup's error and returned 0. `print_tree` now raises,
  so the exit code follows the message;
- an unknown option such as `--bogus` printed the error and the usage and exited
  0. `--help` and no arguments still exit 0, but a rejected command line exits 1.

### Tests

88, up from 86. The two new ones are in `cmd/main/main.mbt`, each verified to
fail when its fix is reverted: a 300000-byte prefix of `fresh.raw` must raise
"no volume could be read", and a copy of `populated.raw` with the volume
superblock's `apsb_root_tree_oid` overwritten (and its checksum refixed, so the
block parses and only the tree lookup fails) must fail the listing.

### CI

The Linux job now runs `moon test --target js` as well, so all three backends
the README lists are run in CI rather than two of them.

### Docs

README ties `Filesystem::inode` to the name the code uses, `FileSystem::inode`,
and a stale `--cat` comment became `--extract`.

## 0.4.2

Three guards a mutation sweep had been leaving alive, and a correction to what
the sweep was said to have found.

### Tests

86, up from 85. Re-running the sweep line by line instead of by substring
turned up three guards whose tests could not fail:

- the `block_count` bound in `Container::raw_block` had no test at all. The
  same bound in `Container::block` is covered by three tests, and a sweep that
  edited by substring had been reporting the wrong one of the two as a
  survivor. `raw_block` now gets its own test;
- the tree-depth limit could be raised from 16 to 1000 without a test noticing,
  because the cycle test only asserted the message contained "ancestor". It
  now asserts the depth in the message;
- the name-length mask: the longest test name was 49 bytes, so a six-bit mask
  (63 max) decoded it whole. The test now uses a 200-byte name. An eight-bit
  mask is equivalent for every name the format allows.

### Docs

AGENTS.md's mutation section is rewritten from the results of this sweep. Two
of its five entries were wrong: `4 + dlen` is killed when the guard is deleted
(it is only nudging the comparison by one that survives), and `block_count` in
`block` is killed - the survivor is in `raw_block`.

## 0.4.1

A badge that reflects the code again, and a README a reviewer can verify.

### Fixed

- the CI badge went red whenever GitHub cancelled a queued macOS runner, even
  though every step that ran had passed. `continue-on-error` covers a failed
  job, not a cancelled one, and a downstream gate job does not help either: the
  run-level conclusion is computed from every job, so a cancelled macOS job
  still makes the whole run `failure`. macOS now runs only on
  `workflow_dispatch`; a push run is decided by the required Linux job.

### Docs

- README has a CI badge and a MoonCakes link again, so the state of the
  repository is visible from the first line;
- the `--list --long` example in the README showed the command with no output
  beneath it, which reads as if the command printed nothing. It now carries the
  real output, pasted from a run and diffed against one.

## 0.4.0

A volume name bug, a listing that says something, and failures that fail.

### Fixed

- a volume name that is not ASCII decoded to replacement characters. The volume
  had its own UTF-8 decoder while file names had a real one, so a volume called
  备份卷 printed as nine U+FFFD while a file named the same way decoded
  correctly. There is one decoder now; the two cannot drift apart again;
- `--extract` printed a failure and exited 0. A caller scripting an extraction
  reads the exit code, not the log, so a refused directory, a missing inode and
  an unwritable path all looked like success.

### Added

- `--list --long`, which adds each entry's mode, size and extent count. The
  modes match `ls -l` on a live volume, sticky bit included.

### Tests

85, up from 68. The ones that were added are mostly guards that no image could
reach: an xfield count that runs past its record, a symlink target that claims
more bytes than the record holds, a block number past `nx_block_count` when the
image still has room, and a zero block outside the container that would
otherwise parse as an empty node.

Two more were weakened assertions that could not fail: `read_volume`'s error
was checked for being non-empty rather than for naming the field, and the
truncated-image test accepted any error rather than the one the length bound
produces.

## 0.3.1

Exit codes and a range check, found by asking what a script sees.

### Fixed

- `--vol=N` outside the container skipped every volume, printed nothing and
  exited 0. With `--extract` that produced no file and no message, which reads
  as success. It is now refused with the volume count;
- any failure exited 0. A command that prints an error and returns success is
  the shape that leaves a CI job green when the tool did nothing; failures now
  exit 1.

### Tests

Three tests were strengthened after re-reading their own names:

- "a file split into two runs" built only one run - it moved an extent's
  logical offset and left the list a single entry. It now retags a second
  extent record as the same inode, so two runs is what the body arranges, and it
  compares the result against the source blocks rather than asserting lengths;
- `permissions()` was masked with `0o7777` but every test inode had no
  setuid/setgid/sticky bit, so `0o777` passed too. Those cases are built now;
- `--vol` had no test and the range check was inside a function that writes to
  stdout and exits, so it could not have one. The check is extracted and the
  test asserts the message.

## 0.3.0

File contents, and the tree sizes real volumes have.

### Added

- `FileSystem::read_file(inode)` returns a file's bytes;
- `FileSystem::inode(inode)` returns the mode, size, name and extent list;
- `FileSystem::readlink(inode)` returns a symlink's target;
- descending into a multi-level filesystem tree. A volume with more records
  than one leaf holds has an interior root, and every child is a virtual id
  resolved through the volume's object map. A 24 MB volume with 120 files has
  a level-1 root with 13 children and now reads; before this it was refused as
  unsupported, which meant the reader worked on small images and nothing else;
- `--extract=INODE:PATH` on the command line;
- a depth limit on the descent. A crafted image whose child points back at an
  ancestor recursed until it segfaulted; for a tool whose job is reading
  damaged images, that is the worst possible answer, and it is now a diagnosis.

### Notes

Two things about APFS file data that are not obvious and cost time:

- a file's size is not in `j_inode_val_t`. The fixed part is 92 bytes and names
  no size; the length lives in an xfield of type `DSTREAM`. A reader that stops
  at the fixed part gets a mode and no length, and the extent list is not a
  substitute - its last run is padded out to a block boundary, so `big.bin` is
  100000 bytes inside a 102400-byte extent;
- an inode's xfields are a count, then all the headers, then all the payloads,
  each padded to eight bytes. Reading header/payload interleaved also parses
  and yields a name whose first four bytes have been swallowed as a header.

File *data* blocks are not objects: they carry no 32-byte header and no
Fletcher-64 checksum. Reading one through the block reader fails a checksum the
block never had, which is why `Container::raw_block` exists.

## 0.2.0

The filesystem tree is now reached the way the format says to reach it, and
five checks that had no input now have one.

### Added

- the volume's own object map: `apsb_omap_oid` -> `omap_phys_t.om_tree_oid` ->
  the map answers for `apsb_root_tree_oid` -> a physical block, which is then
  checked to be an `OBJECT_TYPE_BTREE` with subtype `OBJECT_TYPE_FSTREE`
  before it is read. This replaces the scan over the container that took the
  highest-`xid` `FSTREE` node, which returned the newest tree in the
  *container* rather than the one belonging to the volume being read;
- `FileSystem` carries both `root_oid` (the virtual id the superblock names)
  and `root_block` (what the map answered), so an error can quote the field an
  operator can find on disk;
- tests for the UTF-8 decoder's 2-byte, 3-byte and invalid-input paths, the
  resolved-block type check, and the `nx_fs_oid` boundary at slot 99 of 100.
  Each needs an image macOS would never write, so each is derived in memory
  from `populated.raw` by changing a few bytes and recomputing that block's
  checksum, rather than committed as another 16 MB file.

### Changed

- the three tree pointers in the volume superblock are read at 128, 136 and
  144, which is where these images hold them, not the 120, 128 and 136 the
  published field sizes add up to. The comment in `volume.mbt` records the
  disagreement rather than claiming it does not exist;
- both object maps are searched by one function. They hold the same key and
  value types, and a second copy would be a second place for the value-offset
  rule to be wrong.

### Fixed

- a directory record's name-length mask is ten bits. A five-bit mask is right
  for every name under 32 bytes, which is every name macOS wrote in these
  fixtures, so nothing failed and long names were silently truncated.

## 0.1.0

First release. Reads APFS containers, volumes and directory entries from a
disk image in pure MoonBit, on native and wasm-gc, with no macOS and no
mount.

### What it reads

- the container superblock (`NXSB`), block size and count, checkpoint areas,
  and the container's object map;
- object headers and their Fletcher-64 checksums, including the two "no
  checksum" values (`0` and all-ones) that a reader must accept;
- B-tree nodes in both table-of-contents forms, `kvoff_t` (fixed-size keys)
  and `kvloc_t` (variable-size keys);
- volume superblocks (`APSB`): name, file and directory counts, encryption and
  case-sensitivity flags;
- every directory entry in a volume's filesystem tree - parent inode, name,
  target inode, and whether it is a file, a directory or a symlink;
- images in either shape: a bare container, or a whole-disk image with a GPT
  in front. The container is located by scanning for a superblock that passes
  its checksum.

### What it does not read

Stated here because a reader that does not say where it stops is one whose
wrong answers look like right ones.

- **Encrypted volume contents.** The metadata is readable and the volume is
  reported as encrypted; the data is not readable and the keybag machinery is
  not implemented.
- **File contents.** Directory entries are read; the bytes behind a file are
  not. The extent records are in the same tree and are not decoded yet.
- **Multi-level filesystem trees.** The volume's object map is followed, but a
  child pointer inside an interior node is another virtual id and is reported
  as unsupported rather than resolved. Every volume here has a single-leaf
  tree.
- **Object maps with interior nodes**, **snapshot traversal**, and **writing**.

### Notes for anyone reading this later

Three bugs found while building this are recorded in `AGENTS.md` rather than
here, because what matters about them is *how they hid*, not that they were
fixed:

- the B-tree node header is 56 bytes and its fields are a mix of `u16`,
  `u32` and `u64` - reading `btn_flags` as four bytes shifted every field
  after it;
- a B-tree value's offset is measured backward to the **start** of the value,
  not to its end. The wrong version read the neighbouring record, which
  decodes as a struct with plausible numbers in every field, and every test
  passed because they asserted key bytes and key *lengths* - which a
  positioning error leaves intact;
- `apfs_volname` sits at byte 704 of the volume superblock, not at the 696 the
  published field sizes add up to.