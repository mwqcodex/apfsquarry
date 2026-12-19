# Changelog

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
- **The volume object map.** `apsb_root_tree_oid` is a virtual object id that
  has to be resolved through the volume's own map, and that map's location is
  reached through a chain this release does not follow. The filesystem tree is
  found instead by scanning the container for `FSTREE` nodes and taking the
  highest `xid`. That is weaker: it would return a tree the volume has
  abandoned, and cannot tell two volumes' trees apart in a multi-volume
  container.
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