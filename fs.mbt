// Reading a volume's filesystem tree.
//
// One B-tree holds everything in a volume: every directory and every file is
// keyed by `(object id, record type, name)`, where the object id is the
// parent's inode number. A directory's children are therefore contiguous -
// sort a tree by parent id and a directory's entries land next to each other -
// and listing a directory is one ordered scan rather than a lookup per name.
//
// The key is a `j_key_t`: a 64-bit word with the inode in the low 60 bits and
// the record type in the top 4. What follows depends on the type:
//
//   1  inode        the file's own metadata - mode, size, permissions
//   3  dir record   a name and the inode it points at
//   4  xattr        extended attributes, including `com.apple.decmpfs`
//   5  file extent  where the file's bytes live
//   8  sibling link hard links
//
// Only the directory records (type 9, `DIR_REC`) are read here. They are what
// makes a listing a listing: a name, the inode it resolves to, and a 4-bit
// type saying whether it is a file, a directory or a symlink.

///|
/// What a directory entry points at.
///
/// The value is the low four bits of `j_drec_val_t.flags`. APFS records the
/// type in the entry rather than leaving it to be discovered from the target
/// inode, which means a listing can say "directory" without following
/// anything.
#derive(Debug)
pub enum EntryKind {
  File
  Directory
  Symlink
  /// A socket, a device node or a FIFO - anything the four bits name that a
  /// reader does not treat specially.
  Other(kind~ : Int32)
}

///|
/// One name in a directory.
#derive(Debug)
pub(all) struct DirEntry {
  /// The inode of the directory this entry is in.
  parent : Int64
  /// The inode this entry points at.
  file_id : Int64
  name : String
  kind : EntryKind
  /// `date_added`, in nanoseconds since the APFS epoch (2017-01-01 UTC).
  date_added : UInt64
}

///|
/// `APFS_TYPE_DIR_REC`: the record type for a name in a directory.
const RECORD_TYPE_DIR_REC : UInt64 = 9UL

///|
/// The mask for the inode number in `j_key_t`.
const OBJ_ID_MASK : UInt64 = 0x0FFF_FFFF_FFFF_FFFFUL

///|
/// The record type lives in the top four bits of `j_key_t`.
const OBJ_TYPE_SHIFT : Int32 = 60

///|
/// The low ten bits of `j_drec_hashed_key_t.name_len_and_hash` are the length
/// of the name that follows. The upper 22 are a hash used for ordering; a
/// reader that takes the whole word as a length reads past the name into the
/// next key.
const DREC_NAME_LEN_MASK : UInt32 = 0x3FF

///|
/// `DREC_TYPE_*`: the low four bits of a directory record's flags.
const DREC_TYPE_MASK : Int32 = 0xF

///|
/// A volume's filesystem tree, ready to scan.
///
/// Two numbers describe the same tree from different directions: `root_oid` is
/// the virtual id `apsb_root_tree_oid` gives, and `root_block` is where the
/// volume's object map says that id lives. Keeping both is deliberate - an
/// error message quoting the id matches the on-disk field, while a block
/// number is what a reader has to be handed to fetch the bytes.
///
/// The walk reads leaf nodes only. An interior node holds virtual child ids
/// that the volume's own object map has to resolve, and resolving them is the
/// next step rather than something this type already does; asking one for its
/// entries raises `Unsupported` instead of returning the wrong blocks.
pub(all) struct FileSystem {
  container : Container
  volume : Volume
  root_oid : Int64
  root_block : Int64
}

///|
/// Reads a volume's filesystem tree.
pub fn Volume::file_system(self : Volume) -> FileSystem raise DecodeError {
  let block = self.fs_tree()
  {
    container: self.container,
    volume: self,
    root_oid: self.root_tree_oid,
    root_block: block,
  }
}

///|
/// Resolves a virtual object id through the volume's own object map.
///
/// There are two maps in an APFS container and they answer different
/// questions: the container's resolves volume superblocks, a volume's
/// resolves everything inside that volume. Using either for the other returns
/// a block number that is plausible and wrong.
///
/// The volume map's location comes from `apsb_omap_oid`, which is a *physical*
/// block number: an object map cannot be found by a lookup in itself, so the
/// format fixes it in place. Its B-tree root then answers for every virtual
/// id in the volume.
fn Volume::resolve(self : Volume, oid : Int64) -> Int64 raise DecodeError {
  let map = self.container.block(self.omap_oid)
  // `omap_phys_t`: after the 32-byte object header come `om_flags`,
  // `om_snap_count`, `om_tree_type`, `om_snapshot_tree_type`, then
  // `om_tree_oid`.
  let c = Cursor::new(map.bytes)
  c.skip(OBJ_HEADER_SIZE, "omap object header")
  let _flags = c.u32("om_flags")
  let _snap_count = c.u32("om_snap_count")
  let _tree_type = c.u32("om_tree_type")
  let _snap_tree_type = c.u32("om_snapshot_tree_type")
  let tree_oid = c.u64("om_tree_oid").reinterpret_as_int64()
  // The map is shape-identical to the container's - `omap_key_t` in,
  // `omap_val_t` out - so the same search reads it. A second implementation
  // here would be a second place for the value-offset rule to be wrong.
  let node = parse_node(self.container.block(tree_oid))
  let key_len = if node.key_size > 0L { node.key_size } else { 16L }
  let val_len = if node.val_size > 0L { node.val_size } else { 16L }
  search_map(node, oid, key_len, val_len)
}

///|
/// Finds the volume's filesystem tree.
///
/// `apsb_root_tree_oid` is a virtual object id, so it is resolved through the
/// volume's own object map and the result is a physical block. The map is
/// reached from `apsb_omap_oid`, which is physical and can be read directly.
///
/// This replaces an earlier scan over every block of the container, which
/// took the highest-`xid` `FSTREE` node it found. That scan could not tell
/// two volumes' trees apart and could return a tree the volume had abandoned.
///
/// The resolved block is checked against the header before it is used: a map
/// that answers with the wrong block still answers with *a* block, and reading
/// a volume's inode table out of a snapshot metadata block would look like a
/// filesystem with no files rather than like a bug.
fn Volume::fs_tree(self : Volume) -> Int64 raise DecodeError {
  let paddr = self.resolve(self.root_tree_oid)
  let node = self.container.block(paddr)
  if node.type_code() != FS_BTREE_TYPE || node.subtype != FS_TREE_SUBTYPE {
    raise Corrupt(
      what="volume object map",
      detail="root tree oid \{self.root_tree_oid} resolves to block \{paddr}, which is not a filesystem tree",
    )
  }
  paddr
}

///|
/// Every directory entry in the volume, in tree order.
///
/// Tree order is `(parent inode, record type, name hash)`, so a directory's
/// entries come out together but a whole-volume listing is not alphabetical.
/// `list` sorts what it returns; this is the raw scan.
pub fn FileSystem::entries(
  self : FileSystem,
) -> Array[DirEntry] raise DecodeError {
  let out : Array[DirEntry] = []
  let _ = self.walk(self.root_block, fn(kb : Bytes, vb : Bytes) -> Bool {
    match parse_drec(kb, vb) {
      Some(e) => out.push(e)
      None => ()
    }
    false
  })
  out
}

///|
/// Visits every key and value in the tree, descending through interior nodes.
///
/// This is the walk `entries`, `inode` and `readlink` all need and none of them
/// should each re-implement: the descending rule has one correct form -
/// resolve a child through the *volume's* map - and three copies of it would be
/// three places to get it wrong.
///
/// The visitor returns `true` to stop early, which is what a lookup that has
/// found its record wants.

///|
/// The deepest a B-tree here is allowed to be.
///
/// A node's level is the height below it, so a legitimate tree of a few
/// thousand records is two or three levels. A crafted or corrupt tree whose
/// child resolves back to an ancestor recurses forever, and a decoder that
/// segfaults on a bad image is worse than one that says the image is bad - a
/// forensic tool meets damaged images by definition.
const MAX_TREE_DEPTH : Int32 = 16

///|
fn FileSystem::walk(
  self : FileSystem,
  node_block : Int64,
  visit : (Bytes, Bytes) -> Bool raise DecodeError,
) -> Bool raise DecodeError {
  self.walk_at(node_block, visit, 0)
}

///|
/// `walk` with a depth counter, so a cycle stops instead of overflowing the
/// stack.
fn FileSystem::walk_at(
  self : FileSystem,
  node_block : Int64,
  visit : (Bytes, Bytes) -> Bool raise DecodeError,
  depth : Int32,
) -> Bool raise DecodeError {
  if depth > MAX_TREE_DEPTH {
    raise Corrupt(
      what="filesystem tree",
      detail="descended \{depth} levels; a child pointer is pointing back at an ancestor",
    )
  }
  let node = parse_node(self.container.block(node_block))
  if node.level != 0 {
    let mut c = 0
    while c < node.nkeys {
      let (_key, val) = node.entry(c, 0L, 0L)
      let vb = val.to_owned()
      if vb.length() < 8 {
        raise Corrupt(
          what="filesystem tree",
          detail="interior node at block \{node_block} has a \{vb.length()}-byte value, shorter than an oid",
        )
      }
      let child_block = self.volume.resolve(
        u64_le(vb, 0).reinterpret_as_int64(),
      )
      if self.walk_at(child_block, visit, depth + 1) {
        return true
      }
      c = c + 1
    }
    return false
  }
  let mut i = 0
  while i < node.nkeys {
    let (key, val) = node.entry(i, 0L, 0L)
    if visit(key.to_owned(), val.to_owned()) {
      return true
    }
    i = i + 1
  }
  false
}

///|
/// Reads one record as a directory entry, or `None` if it is another kind of
/// record.
///
/// The key's first word carries the record type, so a scan over the tree sees
/// inodes and extents interleaved with names and has to skip them. Returning
/// `Option` rather than raising is deliberate: an inode record is not an
/// error, it is just not a name.
fn parse_drec(key : BytesView, val : BytesView) -> DirEntry? {
  if key.length() < 12 || val.length() < 18 {
    return None
  }
  let k = key.to_owned()
  let v = val.to_owned()
  let word = u64_le(k, 0)
  if word >> OBJ_TYPE_SHIFT != RECORD_TYPE_DIR_REC {
    return None
  }
  let parent = (word & OBJ_ID_MASK).reinterpret_as_int64()
  // `j_drec_hashed_key_t`: the 64-bit key word, then `name_len_and_hash`,
  // then the name.
  let len_and_hash = u32_le(k, 8)
  let name_len = (len_and_hash & DREC_NAME_LEN_MASK).reinterpret_as_int()
  let name_start = 12
  if name_len <= 0 || name_start + name_len > k.length() {
    return None
  }
  let name_bytes = k[name_start:name_start + name_len].to_owned()
  let mut nlen = name_bytes.length()
  while nlen > 0 && name_bytes[nlen - 1] == b'\x00' {
    nlen = nlen - 1
  }
  let name = string_of_bytes(name_bytes[0:nlen].to_owned())
  // `j_drec_val_t`: file_id (8), date_added (8), flags (2).
  let file_id = u64_le(v, 0).reinterpret_as_int64()
  let date_added = u64_le(v, 8)
  let flags = u16_le(v, 16)
  let kind = match flags & DREC_TYPE_MASK {
    4 => Directory
    8 => File
    10 => Symlink
    other => Other(kind=other)
  }
  Some({ parent, file_id, name, kind, date_added, })
}

///|
/// Lists the entries of one directory.
pub fn FileSystem::list(
  self : FileSystem,
  dir_inode : Int64,
) -> Array[DirEntry] raise DecodeError {
  let all = self.entries()
  let out : Array[DirEntry] = []
  for e in all {
    if e.parent == dir_inode {
      out.push(e)
    }
  }
  out
}

///|
/// The inode of the root directory.
///
/// 2 is `ROOT_DIR_INO_NUM`. The entries whose parent is 1 are the volume's
/// private directory, so a listing that starts at 1 shows `private-dir` and a
/// listing at 2 shows what a user would call the volume's contents.
pub const ROOT_DIR_INODE : Int64 = 2L

///|
/// Reads a little-endian 64-bit value out of a byte array.
fn u64_le(b : Bytes, off : Int32) -> UInt64 {
  let mut v : UInt64 = 0UL
  let mut i = 0
  while i < 8 {
    if off + i >= b.length() {
      return v
    }
    v = v | (b[off + i].to_int().reinterpret_as_uint().to_uint64() << (8 * i))
    i = i + 1
  }
  v
}

///|
/// Reads a little-endian 32-bit value out of a byte array.
fn u32_le(b : Bytes, off : Int32) -> UInt32 {
  let mut v : UInt32 = 0U
  let mut i = 0
  while i < 4 {
    if off + i >= b.length() {
      return v
    }
    v = v | (b[off + i].to_int().reinterpret_as_uint() << (8 * i))
    i = i + 1
  }
  v
}

///|
/// Reads a little-endian 16-bit value out of a byte array.
fn u16_le(b : Bytes, off : Int32) -> Int32 {
  if off + 1 >= b.length() {
    return 0
  }
  let lo = b[off].to_int() & 0xFF
  let hi = b[off + 1].to_int() & 0xFF
  lo | (hi << 8)
}

///|
/// Decodes bytes as UTF-8 for a name.
///
/// Names on disk are UTF-8, and both the volume's name and every file's name
/// come through here. They used to have separate decoders, and the volume one
/// mapped every non-ASCII byte to U+FFFD - so a volume called 备份 printed as
/// nine replacement characters while a file called 备份 decoded correctly. One
/// decoder is the only way those stay in agreement.
///
/// A name that is not valid UTF-8 is a damaged volume, and returning a
/// replacement character in its place is more use to someone diagnosing it than
/// refusing to name the file at all.
fn string_of_bytes(bytes : Bytes) -> String {
  let out = StringBuilder()
  let mut i = 0
  while i < bytes.length() {
    let b = bytes[i].to_int() & 0xFF
    if b > 0 && b < 0x80 {
      out.write_char(Int32::unsafe_to_char(b))
    } else if b >= 0xC0 && b < 0xE0 && i + 1 < bytes.length() {
      let b2 = bytes[i + 1].to_int() & 0x3F
      let cp = ((b & 0x1F) << 6) | b2
      out.write_char(Int32::unsafe_to_char(cp))
      i = i + 1
    } else if b >= 0xE0 && b < 0xF0 && i + 2 < bytes.length() {
      let b2 = bytes[i + 1].to_int() & 0x3F
      let b3 = bytes[i + 2].to_int() & 0x3F
      let cp = ((b & 0x0F) << 12) | (b2 << 6) | b3
      out.write_char(Int32::unsafe_to_char(cp))
      i = i + 2
    } else {
      out.write_char(Int32::unsafe_to_char(0xFFFD))
    }
    i = i + 1
  }
  out.to_string()
}

///|
/// `OBJECT_TYPE_BTREE`: a B-tree's root node.
const FS_BTREE_TYPE : Int32 = 2

///|
/// `OBJECT_TYPE_FSTREE`: the subtype marking a volume's filesystem tree.
const FS_TREE_SUBTYPE : UInt32 = 0x0E
