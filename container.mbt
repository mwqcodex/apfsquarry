// The APFS container: its superblock, its object map, and the volumes
// inside it.
//
// A container is the thing macOS calls an "APFS Container" in Disk Utility.
// It holds one or more volumes, which share the container's free space. The
// two are separate address spaces and that separation is the source of most
// of the confusion in reading an image:
//
//   * Physical block numbers are offsets into the image. The container
//     superblock, the checkpoint descriptor area and the object map's own
//     B-tree nodes live at physical blocks.
//   * Virtual object ids are not block numbers. Every volume superblock, and
//     everything a volume's B-trees reference, is a virtual id that has to be
//     looked up in an object map to find its physical block.
//
// Skipping the object map is the mistake that makes a reader return "the
// image has no volumes": `nx_fs_oid[0]` reads as 1026 in a fresh image, and
// block 1026 is somewhere in the middle of nothing. The volume superblock is
// at whatever physical block the map says 1026 lives at - 90 in the image the
// tests use.

///|
/// The `NXSB` container superblock, as far as a reader needs it.
///
/// Only the fields that lead somewhere else are kept. `nx_features`,
/// `nx_counters` and the rest describe the container's state; they matter to
/// `fsck` and to the space manager, not to reading a file out of it.
#derive(Debug)
pub(all) struct Container {
  image : Bytes
  /// The block the container starts at, in blocks relative to the image.
  /// A whole-disk image usually has a GPT in front, so this is not zero.
  base_block : Int64
  block_size : Int64
  block_count : Int64
  uuid : FixedArray[Byte]
  next_xid : UInt64
  xp_desc_base : Int64
  xp_data_base : Int64
  xp_desc_blocks : Int32
  xp_data_blocks : Int32
  xp_desc_index : Int32
  xp_desc_len : Int32
  omap_oid : Int64
  /// Virtual object ids of the volumes in this container. Zero entries are
  /// unused slots: `nx_max_file_systems` is the array's capacity, not a
  /// count, and a fresh single-volume container has one entry followed by
  /// 99 zeroes.
  fs_oids : Array[Int64]
}

///|
/// The `NXSB` magic.

///|
/// `NXSB` as a little-endian 32-bit value: `N` is the low byte.
const NXSB_MAGIC : UInt32 = 0x4253584E

///|
/// The `APSB` magic that introduces a volume superblock.

///|
/// Size of the `nx_superblock_t` fields a reader parses, from the magic
/// through `nx_fs_oid`.

///|
/// Number of volume slots in the on-disk array.
const NX_MAX_FILE_SYSTEMS : Int32 = 100

///|
/// Reads a four-byte magic as a little-endian 32-bit value.
///
/// The comparison is done as an integer rather than across byte arrays: a
/// `FixedArray` is not a constant type in MoonBit, so a magic written as an
/// array would have to be built on every call.
fn Cursor::magic32(self : Cursor, what : String) -> UInt32 raise DecodeError {
  let mut v : UInt32 = 0U
  let mut i = 0
  while i < 4 {
    let b = self.byte(what).to_int().reinterpret_as_uint()
    v = v | (b << (8 * i))
    i = i + 1
  }
  v
}

///|
/// Reads the container superblock at `base_block`.
///
/// `base_block` is where the container begins *in blocks of `block_size`*.
/// A bare APFS image has it at block 0; a whole-disk image with a GPT has the
/// container starting at a byte offset that is not a multiple of the block
/// size in the general case, so this takes a byte offset instead of a block
/// number. See `read_container_at`.
pub fn read_container_at(
  image : Bytes,
  byte_offset : Int64,
  block_size : Int64,
) -> Container raise DecodeError {
  if block_size <= 0L {
    raise BadValue(field="block_size", value=block_size)
  }
  let limit = image.length().to_int64()
  if byte_offset < 0L || byte_offset + block_size > limit {
    raise OutOfBounds(
      what="container superblock",
      offset=byte_offset,
      size=block_size,
      limit~,
    )
  }
  let bytes = image[byte_offset.to_int():(byte_offset + block_size).to_int()].to_owned()
  let block = read_block_from(bytes, 0L, block_size, byte_offset)
  let c = Cursor::new(bytes)
  c.skip(OBJ_HEADER_SIZE, "object header")
  let magic = c.magic32("nx_magic")
  if magic != NXSB_MAGIC {
    raise BadMagic(
      what="container superblock",
      expected=mask_bytes(NXSB_MAGIC),
      found=mask_bytes(magic),
    )
  }
  let disk_block_size = c.u32("nx_block_size").reinterpret_as_int().to_int64()
  if disk_block_size != block_size {
    raise Corrupt(
      what="container superblock",
      detail="superblock says block size \{disk_block_size}, reader was told \{block_size}",
    )
  }
  let block_count = c.u64("nx_block_count").reinterpret_as_int64()
  let _features = c.u64("nx_features")
  let _ro_compat = c.u64("nx_readonly_compatible_features")
  let incompat = c.u64("nx_incompatible_features")
  // `nx_incompatible_features` is the container's version statement: the
  // format has no numeric version field, only these bits. Bit 0 is
  // `VERSION1` (the 2017 layout), bit 1 is `VERSION2` (everything macOS has
  // written since), bit 8 is `FUSION`. This reader is verified against
  // Version 2 only. A Version 1 container or an unknown bit means a layout
  // the offsets here were not checked against, so refuse rather than guess.
  if (incompat & 0x1UL) != 0UL {
    raise Unsupported(
      what="APFS version 1 container (this reader is verified against version 2)",
    )
  }
  let container_unknown = incompat &
    (0xFFFF_FFFF_FFFF_FFFFUL ^ (0x2UL | 0x100UL))
  if container_unknown != 0UL {
    raise Unsupported(
      what="container incompatible features 0x\{hex64(container_unknown)}",
    )
  }
  // A Fusion container spans two drives: this image is only the first tier,
  // and the second is a separate file. Reading the first tier alone returns
  // a container with pieces missing rather than an error, so say so instead.
  if (incompat & 0x100UL) != 0UL {
    raise Unsupported(
      what="Fusion container (the second tier is a separate device and is not read)",
    )
  }
  let uuid = FixedArray::make(16, b'\x00')
  let mut i = 0
  while i < 16 {
    uuid[i] = c.byte("nx_uuid").to_int().to_byte()
    i = i + 1
  }
  let _next_oid = c.u64("nx_next_oid")
  let next_xid = c.u64("nx_next_xid")
  let xp_desc_blocks = c.u32("nx_xp_desc_blocks").reinterpret_as_int()
  let xp_data_blocks = c.u32("nx_xp_data_blocks").reinterpret_as_int()
  let xp_desc_base = c.u64("nx_xp_desc_base").reinterpret_as_int64()
  let xp_data_base = c.u64("nx_xp_data_base").reinterpret_as_int64()
  let _xp_desc_next = c.u32("nx_xp_desc_next")
  let _xp_data_next = c.u32("nx_xp_data_next")
  let xp_desc_index = c.u32("nx_xp_desc_index").reinterpret_as_int()
  let xp_desc_len = c.u32("nx_xp_desc_len").reinterpret_as_int()
  let _xp_data_index = c.u32("nx_xp_data_index")
  let _xp_data_len = c.u32("nx_xp_data_len")
  let _spaceman_oid = c.u64("nx_spaceman_oid")
  let omap_oid = c.u64("nx_omap_oid").reinterpret_as_int64()
  let _reaper_oid = c.u64("nx_reaper_oid")
  let _test_type = c.u32("nx_test_type")
  let _max_fs = c.u32("nx_max_file_systems")
  let fs_oids : Array[Int64] = []
  let mut slot = 0
  while slot < NX_MAX_FILE_SYSTEMS {
    let oid = c.u64("nx_fs_oid").reinterpret_as_int64()
    if oid != 0L {
      fs_oids.push(oid)
    }
    slot = slot + 1
  }
  let _ = block
  {
    image,
    base_block: byte_offset / block_size,
    block_size,
    block_count,
    uuid,
    next_xid,
    xp_desc_base,
    xp_data_base,
    xp_desc_blocks,
    xp_data_blocks,
    xp_desc_index,
    xp_desc_len,
    omap_oid,
    fs_oids,
  }
}

///|
/// Reads a block whose bytes are already in hand.
///
/// `read_block` takes the whole image and a block number; `read_container_at`
/// already sliced the container's first block out, so it needs a variant that
/// verifies and parses bytes it was given. `origin` is the byte offset those
/// bytes came from, so a checksum failure can name a position in the image
/// rather than in a slice.
fn read_block_from(
  bytes : Bytes,
  number : Int64,
  _block_size : Int64,
  origin : Int64,
) -> Block raise DecodeError {
  let _stored = verify_block_at(bytes, origin)
  let c = Cursor::new(bytes)
  let _cksum = c.u64("object header checksum")
  let oid = c.u64("object header oid")
  let xid = c.u64("object header xid")
  let otype = c.u32("object header type")
  let subtype = c.u32("object header subtype")
  { number, oid, xid, otype, subtype, bytes, }
}

///|
/// Reads a block's bytes without interpreting it as an object.
///
/// Not every block is an object. Metadata blocks carry a 32-byte object header
/// and a Fletcher-64 checksum; file *data* blocks carry neither - they are just
/// bytes - so running one through `block` fails its checksum and reads its
/// first four bytes as a checksum. On the fixture, `a.txt` starts at block 95
/// with `alpha\n`, which `block` rejects as a bad checksum and would otherwise
/// report as a 4-megabyte block number.
pub fn Container::raw_block(
  self : Container,
  number : Int64,
) -> Bytes raise DecodeError {
  if number < 0L || number >= self.block_count {
    raise BadValue(field="block_number", value=number)
  }
  let offset = self.base_block * self.block_size + number * self.block_size
  let limit = self.image.length().to_int64()
  if offset < 0L || offset + self.block_size > limit {
    raise OutOfBounds(what="block", offset~, size=self.block_size, limit~)
  }
  self.image[offset.to_int():(offset + self.block_size).to_int()].to_owned()
}

///|
/// Reads a block of the container at block number `number`.
pub fn Container::block(
  self : Container,
  number : Int64,
) -> Block raise DecodeError {
  if number < 0L || number >= self.block_count {
    raise BadValue(field="block_number", value=number)
  }
  let offset = self.base_block * self.block_size + number * self.block_size
  let limit = self.image.length().to_int64()
  if offset < 0L || offset + self.block_size > limit {
    raise OutOfBounds(what="block", offset~, size=self.block_size, limit~)
  }
  let bytes = self.image[offset.to_int():(offset + self.block_size).to_int()].to_owned()
  let _stored = verify_block_at(bytes, offset)
  let c = Cursor::new(bytes)
  let _cksum = c.u64("object header checksum")
  let oid = c.u64("object header oid")
  let xid = c.u64("object header xid")
  let otype = c.u32("object header type")
  let subtype = c.u32("object header subtype")
  { number, oid, xid, otype, subtype, bytes, }
}

///|
/// The container's object map, parsed from its `omap_phys_t`.
///
/// `om_tree_oid` is a *physical* block number even though it is an `oid`:
/// the map of virtual objects cannot itself be found by a virtual lookup, so
/// the format fixes it in place.
pub(all) struct ObjectMap {
  flags : Int32
  snapshot_count : Int32
  tree_oid : Int64
  snapshot_tree_oid : Int64
}

///|
/// Reads the container's object map.
pub fn Container::object_map(self : Container) -> ObjectMap raise DecodeError {
  let block = self.block(self.omap_oid)
  let c = Cursor::new(block.bytes)
  c.skip(OBJ_HEADER_SIZE, "omap object header")
  let flags = c.u32("om_flags").reinterpret_as_int()
  let snapshot_count = c.u32("om_snap_count").reinterpret_as_int()
  let _tree_type = c.u32("om_tree_type")
  let _snap_tree_type = c.u32("om_snapshot_tree_type")
  let tree_oid = c.u64("om_tree_oid").reinterpret_as_int64()
  let snapshot_tree_oid = c.u64("om_snapshot_tree_oid").reinterpret_as_int64()
  { flags, snapshot_count, tree_oid, snapshot_tree_oid, }
}

///|
/// Resolves a virtual object id to a physical block through the container's
/// object map, and reads that block.
///
/// This is the lookup that makes APFS readable at all. The map is a B-tree
/// keyed by `(oid, xid)`, and a lookup for an object that has been rewritten
/// returns the version with the highest `xid` that is not after the one being
/// read - which is what a filesystem counter does.
pub fn Container::read_virtual(
  self : Container,
  oid : Int64,
) -> Block raise DecodeError {
  let paddr = self.virtual_to_physical(oid)
  self.block(paddr)
}

///|
/// Resolves a virtual object id to a physical block number.
pub fn Container::virtual_to_physical(
  self : Container,
  oid : Int64,
) -> Int64 raise DecodeError {
  if oid <= 0L {
    raise BadValue(field="virtual oid", value=oid)
  }
  let omap = self.object_map()
  let node = parse_node(self.block(omap.tree_oid))
  // The object map's keys are `omap_key_t` = 16 bytes and its values are
  // `omap_val_t` = 16 bytes on every APFS version that has shipped. The node
  // itself carries the sizes from its `btree_info_t` when the tree is
  // fixed-size, so those are preferred when present.
  let key_len = if node.key_size > 0L { node.key_size } else { 16L }
  let val_len = if node.val_size > 0L { node.val_size } else { 16L }
  search_map(self, node, oid, key_len, val_len)
}

///|
/// The deepest an object map is allowed to be.
///
/// Like the filesystem tree, an object map is a B-tree some crafted image can
/// make point at itself. Descending stops at this depth with a diagnosis
/// instead of recursing until the stack runs out.
const MAX_MAP_DEPTH : Int32 = 16

///|
/// Searches an object map for `oid`, returning the physical block.
///
/// The tree is walked from the root down: a node with `level > 0` is an
/// interior node whose entries are `omap_key_t` keys and single `oid_t`
/// children, not mappings. The child to follow is the last entry whose key is
/// not greater than the target - the entries are the lower bounds of their
/// children's key ranges, so the answer is in the child whose successor's key
/// is above the target. Because the lookup here wants the newest version of
/// an object (there is no transaction id context, see the leaf scan below),
/// the target sorts as `(oid, UInt64 max)`.
///
/// Children of an object map are physical blocks: the map's own B-tree carries
/// `OBJ_PHYSICAL`, and a child's `oid` equals its block number, which the
/// descent checks rather than trusting. A virtual child would need the map
/// again to resolve, which is the one thing a map cannot do for itself.
///
/// Descending matters in practice: macOS moves the volume's object map to a
/// two-level tree at roughly two thousand inodes (2300 files was enough), and
/// a reader that stopped at the root called such a volume unreadable. The
/// committed `deepmap.raw` fixture is exactly that shape.
///
/// The same search serves both maps in a container: they hold the same key and
/// value types, and the only difference is which tree is handed in.
fn search_map(
  container : Container,
  root : BTreeNode,
  oid : Int64,
  key_len : Int64,
  val_len : Int64,
) -> Int64 raise DecodeError {
  let mut node = root
  let mut depth = 0
  while node.level != 0 {
    if depth > MAX_MAP_DEPTH {
      raise Corrupt(
        what="object map",
        detail="descended \{depth} levels; a child pointer is pointing back at an ancestor",
      )
    }
    let mut pick = -1
    let mut i = 0
    while i < node.nkeys {
      let (key, _val) = node.entry(i, key_len, 8L)
      if key.length() < 16 {
        raise Corrupt(
          what="object map key",
          detail="entry \{i} has a \{key.length()}-byte key, expected 16",
        )
      }
      let kc = Cursor::new(key.to_owned())
      let koid = kc.u64("omap_key.oid").reinterpret_as_int64()
      // The target is (oid, +inf): every entry with a smaller or equal oid is
      // eligible, and the last of them is the child whose range covers `oid`.
      if koid <= oid {
        pick = i
      }
      i = i + 1
    }
    if pick < 0 {
      raise Corrupt(
        what="object map",
        detail="no mapping for virtual object \{oid}",
      )
    }
    let (_key, val) = node.entry(pick, key_len, 8L)
    if val.length() < 8 {
      raise Corrupt(
        what="object map value",
        detail="interior entry \{pick} has a \{val.length()}-byte value, shorter than an oid",
      )
    }
    let vc = Cursor::new(val.to_owned())
    let child_oid = vc.u64("omap_val.child_oid").reinterpret_as_int64()
    let child_block = container.block(child_oid)
    if child_block.oid.reinterpret_as_int64() != child_oid {
      raise Corrupt(
        what="object map",
        detail="interior entry \{pick} names child \{child_oid}, but block \{child_oid} is object \{child_block.oid}",
      )
    }
    node = parse_node(child_block)
    depth = depth + 1
  }
  let mut i = 0
  let mut best_paddr : Int64 = -1L
  let mut best_xid : UInt64 = 0UL
  while i < node.nkeys {
    let (key, val) = node.entry(i, key_len, val_len)
    if key.length() < 16 {
      raise Corrupt(
        what="object map key",
        detail="entry \{i} has a \{key.length()}-byte key, expected 16",
      )
    }
    let kc = Cursor::new(key.to_owned())
    let koid = kc.u64("omap_key.oid").reinterpret_as_int64()
    let kxid = kc.u64("omap_key.xid")
    if koid == oid {
      if val.length() < 16 {
        raise Corrupt(
          what="object map value",
          detail="entry \{i} has a \{val.length()}-byte value, expected 16",
        )
      }
      let vc = Cursor::new(val.to_owned())
      let _flags = vc.u32("omap_val.flags")
      let _size = vc.u32("omap_val.size")
      let paddr = vc.u64("omap_val.paddr").reinterpret_as_int64()
      // An object that has been rewritten appears more than once, once per
      // transaction that touched it. The winner is the highest `xid`, which
      // is the version a filesystem counter would see.
      if pick_newer(best_paddr, best_xid, paddr, kxid) {
        best_paddr = paddr
        best_xid = kxid
      }
    }
    i = i + 1
  }
  if best_paddr == -1L {
    raise Corrupt(
      what="object map",
      detail="no mapping for virtual object \{oid}",
    )
  }
  best_paddr
}

///|
/// Reads the volume superblock for the `index`th volume of the container.
pub fn Container::volume(
  self : Container,
  index : Int32,
) -> Volume raise DecodeError {
  if index < 0 || index >= self.fs_oids.length() {
    raise BadValue(field="volume index", value=index.to_int64())
  }
  let oid = self.fs_oids[index]
  let block = self.read_virtual(oid)
  parse_volume(block, self)
}

///|
/// Whether a newly found object-map entry supersedes the best one so far.
///
/// Pulled out of `search_map` because the rule cannot be exercised through an
/// image: every container this reader has met has one entry per object, so
/// the tie-break never runs. A rule that no input can reach is a rule nobody
/// has checked, so it is tested directly.
///
/// An entry with `paddr` zero is a hole - the object was deleted in that
/// transaction - and a later mapping must not let the zero win.
fn pick_newer(
  best_paddr : Int64,
  best_xid : UInt64,
  paddr : Int64,
  xid : UInt64,
) -> Bool {
  if paddr == 0L {
    return false
  }
  if best_paddr == -1L {
    return true
  }
  xid > best_xid
}
