// APFS B-trees.
//
// Every index an APFS container keeps - the container object map, each
// volume's object map, the filesystem tree that holds all the directories and
// files, the extent tree, the snapshot metadata tree - is a B-tree with the
// same node layout. Getting one node parser right therefore unlocks all of
// them, and getting it wrong makes every one of them silently empty.
//
// The layout is the part of APFS that is hardest to get right from the
// documentation alone, because three of its properties are counter-intuitive
// and all three have to hold at once:
//
//   * The node header is variable length. `btn_data` begins immediately after
//     the fixed fields, but the fixed fields end at offset 56, not at the 32
//     an object header would suggest, and the table of contents sits at
//     `btn_data + btn_table_space.off`.
//   * Keys grow forward from the end of the table of contents; values grow
//     *backward* from the end of the block. A value's offset is a distance
//     from the block end, not from the start.
//   * The root node reserves the last 40 bytes of the block for a
//     `btree_info_t`, so values stop there rather than at the block end.
//
// A reader that gets the last two wrong still parses: it reads plausible
// bytes out of the middle of the block and returns records that look like
// records. That is why the tests for this file use a real image rather than
// bytes assembled by the same assumptions.

///|
/// `BTNODE_ROOT`: the node is the root of its tree, and carries a
/// `btree_info_t` in the last 40 bytes of the block.
pub const BTNODE_ROOT : Int32 = 0x0001

///|
/// `BTNODE_LEAF`: the node holds values rather than child pointers.
pub const BTNODE_LEAF : Int32 = 0x0002

///|
/// `BTNODE_FIXED_KV_SIZE`: every entry's key and value has the tree's fixed
/// size, so the table of contents holds only offsets and no lengths.
pub const BTNODE_FIXED_KV_SIZE : Int32 = 0x0004

///|
/// Size of the `btree_info_t` a root node stores at the end of its block.
pub const BTREE_INFO_SIZE : Int64 = 40L

///|
/// Offset of `btn_data`, the byte after the fixed part of
/// `btree_node_phys_t`.
///
/// `obj_phys_t` (32) + `btn_flags` (2) + `btn_level` (2) + `btn_nkeys` (4) +
/// four `nloc_t` (4 each). The count matters: `nloc_t` is `off` (u16) +
/// `len` (u16) = 4 bytes, and there are four of them - table space, free
/// space, key free list, value free list. Treating the free lists as one
/// eight-byte field, or forgetting the value free list, puts the table of
/// contents four bytes off and every key reads as garbage.
pub const BTREE_NODE_HEADER_SIZE : Int64 = 56L

///|
/// The parsed form of one B-tree node.
pub(all) struct BTreeNode {
  block : Block
  flags : Int32
  level : Int32
  nkeys : Int32
  toc_offset : Int64
  keys_start : Int64
  vals_start : Int64
  fixed_kv : Bool
  /// For a fixed-size tree, the key and value lengths every entry shares.
  /// They live in the root node's `btree_info_t`, not in the table of
  /// contents, so a leaf reached without its root cannot decode entries at
  /// all - which is why a tree walk has to carry them down from the root.
  key_size : Int64
  val_size : Int64
}

///|
/// Reads a B-tree node out of a block.
///
/// The four region boundaries are computed once here rather than per entry,
/// because each of them depends on a field a malformed block can lie about
/// and the checks are cheaper to do once.
///
/// `vals_start` is the subtle one. A root node keeps a `btree_info_t` in the
/// last 40 bytes of its block, so its values end *before* the block does. A
/// non-root node's values run to the very end. Reading a root's values from
/// the block end picks up the tree info as if it were the last value, which
/// is a 40-byte value in a tree whose values are supposed to be 16 bytes.
pub fn parse_node(block : Block) -> BTreeNode raise DecodeError {
  let bytes = block.bytes
  let block_len = bytes.length().to_int64()
  if block_len < BTREE_NODE_HEADER_SIZE {
    raise Corrupt(
      what="btree node",
      detail="block is \{block_len} bytes, shorter than the 56-byte node header",
    )
  }
  let c = Cursor::new(bytes)
  let _cksum = c.u64("node object header checksum")
  let _oid = c.u64("node object header oid")
  let _xid = c.u64("node object header xid")
  let _otype = c.u32("node object header type")
  let _subtype = c.u32("node object header subtype")
  let flags = c.u16("btn_flags")
  let level = c.u16("btn_level")
  let nkeys = c.u32("btn_nkeys").reinterpret_as_int()
  let toc_off = c.u16("btn_table_space.off")
  let toc_len = c.u16("btn_table_space.len")
  if nkeys < 0 || nkeys > 1_000_000 {
    raise BadValue(field="btn_nkeys", value=nkeys.to_int64())
  }
  if toc_off < 0 || toc_len < 0 {
    raise BadValue(field="btn_table_space", value=toc_off.to_int64())
  }
  let toc_offset = BTREE_NODE_HEADER_SIZE + toc_off.to_int64()
  let keys_start = toc_offset + toc_len.to_int64()
  let fixed_kv = (flags & BTNODE_FIXED_KV_SIZE) != 0
  let is_root = (flags & BTNODE_ROOT) != 0
  let vals_start = if is_root { block_len - BTREE_INFO_SIZE } else { block_len }
  // A fixed-size tree keeps the sizes in the root's `btree_info_t`. Reading
  // them as zero and passing zero to `entry` then returns empty keys and
  // values for every entry of a perfectly good node.
  let mut key_size : Int64 = 0L
  let mut val_size : Int64 = 0L
  if is_root {
    let ic = Cursor::new(bytes)
    ic.skip(block_len - BTREE_INFO_SIZE, "btree_info_t")
    let _bt_flags = ic.u32("bt_flags")
    let _bt_node_size = ic.u32("bt_node_size")
    key_size = ic.u32("bt_key_size").reinterpret_as_int().to_int64()
    val_size = ic.u32("bt_val_size").reinterpret_as_int().to_int64()
  }
  if keys_start > vals_start {
    raise Corrupt(
      what="btree node",
      detail="key area starts at \{keys_start}, past the value area at \{vals_start}",
    )
  }
  // A fixed-size table of contents stores only the key offsets in the first
  // half of its space and only the value offsets in the second. A
  // variable-size one interleaves (key offset, key len, val offset, val len).
  let per_entry = if fixed_kv { 4L } else { 8L }
  let needed = per_entry * nkeys.to_int64()
  if needed > toc_len.to_int64() {
    raise Corrupt(
      what="btree node",
      detail="table of contents holds \{nkeys} entries but only \{toc_len} bytes",
    )
  }
  {
    block,
    flags,
    level,
    nkeys,
    toc_offset,
    keys_start,
    vals_start,
    fixed_kv,
    key_size,
    val_size,
  }
}

///|
/// Reads the key and value of one entry.
///
/// The value is read backward from `vals_start`, which is the property that
/// makes an APFS B-tree different from most. See the file header.
///
/// For a fixed-size tree the key and value lengths are not in the table of
/// contents; they are in `btree_info_t` and the caller supplies them from the
/// tree's own metadata. This function takes them as parameters for that
/// reason, and a node whose tree reported the wrong size will return a slice
/// of the wrong length rather than an error - which is why the sizes are
/// checked against the block bounds here.
pub fn BTreeNode::entry(
  self : BTreeNode,
  index : Int32,
  key_len_hint : Int64,
  val_len_hint : Int64,
) -> (BytesView, BytesView) raise DecodeError {
  if index < 0 || index >= self.nkeys {
    raise BadValue(field="btree entry index", value=index.to_int64())
  }
  let c = Cursor::new(self.block.bytes)
  c.skip(self.toc_offset, "table of contents")
  // The table of contents has two layouts and they are not variations of each
  // other:
  //
  //   fixed-size    `kvoff_t`  - two `u16`, the key offset then the value
  //                              offset, in one 4-byte slot per entry
  //   variable-size `kvloc_t`  - two `nloc_t`, each an offset and a length, in
  //                              one 8-byte slot per entry
  //
  // Both are *interleaved per entry*: slot `i` is at `toc + i * slot_size`,
  // and the value half is not a separate run further along. Reading the
  // variable form as two parallel arrays - key locations in the first half of
  // the table space, value locations in the second - finds plausible-looking
  // numbers because the table space is large and mostly unused, and returns
  // values of the wrong length. That is how a directory record came back as 8
  // bytes instead of the 18 `j_drec_val_t` actually is.
  let (koff, klen, voff, vlen) = if self.fixed_kv {
    // One 4-byte slot: key offset, then value offset. The lengths come from
    // the tree's `btree_info_t`, not from the slot.
    c.skip(4L * index.to_int64(), "key offset slot")
    let k_off = c.u16("key offset").to_int64()
    let v_off = c.u16("value offset").to_int64()
    (k_off, key_len_hint, v_off, val_len_hint)
  } else {
    // One 8-byte slot: key offset, key length, value offset, value length.
    c.skip(8L * index.to_int64(), "table of contents entry")
    let k_off = c.u16("key offset").to_int64()
    let k_len = c.u16("key length").to_int64()
    let v_off = c.u16("value offset").to_int64()
    let v_len = c.u16("value length").to_int64()
    (k_off, k_len, v_off, v_len)
  }
  if klen < 0L || vlen < 0L || koff < 0L || voff < 0L {
    raise BadValue(field="btree entry", value=index.to_int64())
  }
  let kstart = self.keys_start + koff
  let kend = kstart + klen
  // `voff` is measured backward from the end of the value area to the *start*
  // of the value, in both forms, and the value extends forward from there.
  // Verified against bytes in both: the container object map (fixed) has
  // `vo = 16` for a 16-byte `omap_val_t` that starts at 4040, and a
  // filesystem-tree node (variable) has `vo = 144` for an 18-byte
  // `j_drec_val_t` that starts at 3912 and holds file id 3.
  //
  // Subtracting the length too - the natural reading of "an offset and a
  // length" - lands one value late and reads a neighbour. The neighbour decodes
  // as a struct with plausible numbers in every field, which is why this went
  // unnoticed: `paddr` came out as 68719476752 instead of 131, and lookups
  // returned something rather than nothing.
  let vstart = self.vals_start - voff
  let vend = vstart + vlen
  let limit = self.block.bytes.length().to_int64()
  if kend > limit || vend > limit || kstart < 0L || vstart < 0L {
    raise OutOfBounds(what="btree entry", offset=kstart, size=klen, limit~)
  }
  let key = self.block.bytes[kstart.to_int():kend.to_int()]
  let val = self.block.bytes[vstart.to_int():vend.to_int()]
  (key, val)
}
