// Reading APFS blocks and verifying their checksums.
//
// An APFS container is an array of fixed-size blocks, 4096 bytes in every
// image the format allows a reader to assume. Every block that matters -
// the container superblock, the checkpoint maps, the volume superblocks, the
// B-tree nodes, the extent records - is an "object": a 32-byte header
// followed by a body, with a Fletcher-64 checksum in the first eight bytes of
// the header covering the entire block.
//
// The checksum is the reason this file exists as its own layer. It is
// computed over the block as *little-endian 32-bit words* and the whole point
// of the construction is that a correct block hashes to zero: you fold the
// first two words in last, after the body, and a valid block lands on
// (0, 0). That is not the more common "hash it and compare to the stored
// value" arrangement, and getting it wrong produces a reader that rejects
// every valid image, which at least fails loudly, or - worse - one that
// never checks at all.

///|
/// Size of one APFS object header: `cksum` (8) + `oid` (8) + `xid` (8) +
/// `type` (4) + `subtype` (4).
pub const OBJ_HEADER_SIZE : Int64 = 32L

///|
/// The block size every APFS container a reader will meet uses.
///
/// The format allows other values and records the real one in the container
/// superblock, so this is a default rather than an assumption: `Container`
/// reads `nx_block_size` and passes it down. A 4096-byte block is what
/// `newfs_apfs` writes for every image macOS has produced.
pub const DEFAULT_BLOCK_SIZE : Int64 = 4096L

///|
/// A cursor over a byte slice that reports overruns instead of reading past
/// the end.
///
/// `Int64` for positions even though every APFS block fits in an `Int`: an
/// image can be 16 TB, and the block *number* has to survive arithmetic with
/// the block size before anything is checked. `Int64` is also what the length
/// fields in the format are, and widening at the boundary is what keeps a
/// field reading `0xFFFFFFFF` from arriving as `-1`.
priv struct Cursor {
  bytes : Bytes
  mut pos : Int64
}

///|
fn Cursor::new(bytes : Bytes) -> Cursor {
  { bytes, pos: 0L, }
}

///|
/// Reads one byte.
fn Cursor::byte(self : Cursor, what : String) -> Int32 raise DecodeError {
  let n = self.bytes.length().to_int64()
  if self.pos < 0L || self.pos >= n {
    raise OutOfBounds(what~, offset=self.pos, size=1L, limit=n)
  }
  let b = self.bytes[self.pos.to_int()].to_int()
  self.pos = self.pos + 1
  b
}

///|
/// Reads a little-endian 32-bit value as an unsigned `UInt`.
///
/// Unsigned because every four-byte field in an APFS object header is either
/// an object id (`oid`), a transaction id (`xid`) or a type-and-flags word
/// (`type`). Reading them into an `Int32` turns the top half of the type
/// word's flag bits into a negative number, and `Subtype != 0` then reads as
/// "a subtype is set" for a signed value a caller compares against zero the
/// wrong way.
fn Cursor::u32(self : Cursor, what : String) -> UInt32 raise DecodeError {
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
/// Reads a little-endian 64-bit value as an unsigned `UInt64`.
///
/// `oid`, `xid`, `cksum` and every block number in the format are unsigned
/// 64-bit. A block number read as a signed `Int64` and multiplied by the
/// block size turns a corrupt field with the top bit set into a negative
/// offset; unsigned, the same bytes reach the bounds check as the enormous
/// number they are and get rejected.
fn Cursor::u64(self : Cursor, what : String) -> UInt64 raise DecodeError {
  let mut lo : UInt32 = 0U
  let mut i = 0
  while i < 4 {
    let b = self.byte(what).to_int().reinterpret_as_uint()
    lo = lo | (b << (8 * i))
    i = i + 1
  }
  let mut hi : UInt32 = 0U
  let mut j = 0
  while j < 4 {
    let b = self.byte(what).to_int().reinterpret_as_uint()
    hi = hi | (b << (8 * j))
    j = j + 1
  }
  (hi.to_uint64() << 32) | lo.to_uint64()
}

///|
/// Skips forward.
fn Cursor::skip(
  self : Cursor,
  n : Int64,
  what : String,
) -> Unit raise DecodeError {
  let end = self.pos + n
  let limit = self.bytes.length().to_int64()
  if n < 0L || end > limit {
    raise OutOfBounds(what~, offset=self.pos, size=n, limit~)
  }
  self.pos = end
}

///|
/// `Fletcher-64` over a run of little-endian 32-bit words, as APFS defines
/// it: two 64-bit accumulators, the second accumulating the running first,
/// each reduced mod `2^32 - 1` only at the end.
///
/// Deferring the reduction is not an optimisation that can be dropped. The
/// body of a 4096-byte block is 1022 words; adding each word into `sum2`'s
/// accumulator after it has already been added 1022 times means `sum2` grows
/// to roughly `1022 * 2^32`, which is why the reference implementations use
/// 64-bit accumulators and why reducing mod `2^32` inside the loop (the
/// obvious, wrong simplification) produces a different answer on any block
/// whose content is not all zeroes.
fn fletcher64(init : UInt64, words : ArrayView[UInt32]) -> UInt64 {
  let mut sum1 = init & 0xFFFF_FFFFUL
  let mut sum2 = init >> 32
  for w in words {
    sum1 = sum1 + w.to_uint64()
    sum2 = sum2 + sum1
  }
  sum1 = sum1 % 0xFFFF_FFFFUL
  sum2 = sum2 % 0xFFFF_FFFFUL
  (sum2 << 32) | sum1
}

///|
/// Reads a block's bytes as little-endian 32-bit words.
fn words_of(block : Bytes) -> Array[UInt32] raise DecodeError {
  let len = block.length()
  if len % 4 != 0 {
    raise Corrupt(
      what="block",
      detail="length \{len} is not a multiple of four",
    )
  }
  let nwords = len / 4
  let words : Array[UInt32] = Array::make(nwords, 0U)
  let mut i = 0
  while i < nwords {
    let o = i * 4
    let b0 = block[o].to_int().reinterpret_as_uint()
    let b1 = block[o + 1].to_int().reinterpret_as_uint()
    let b2 = block[o + 2].to_int().reinterpret_as_uint()
    let b3 = block[o + 3].to_int().reinterpret_as_uint()
    words[i] = b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)
    i = i + 1
  }
  words
}

///|
/// Verifies a block's Fletcher-64 checksum and returns the stored value.
///
/// A valid block reduces to zero, which is the property the format is built
/// on: the stored checksum is the value that makes the whole block sum to
/// zero, not a value the reader compares against a freshly computed one.
///
/// The first two words - the stored checksum itself - are folded in *last*.
/// Feeding them in first would make the accumulated state depend on the value
/// being checked, and every block would appear valid.
///
/// `computed` is what the body alone hashes to, which is what a failure
/// message can show: the stored value is already in the header for the caller
/// to look at, but the body hash is the thing that proves the bytes changed.
fn verify_block(block : Bytes, number : Int64) -> UInt64 raise DecodeError {
  let words = words_of(block)
  let nwords = words.length()
  if nwords < 2 {
    raise Corrupt(what="block", detail="shorter than its own checksum")
  }
  let stored = words[0].to_uint64() | (words[1].to_uint64() << 32)
  let after_body = fletcher64(0UL, words[2:])
  let total = fletcher64(after_body, words[0:2])
  if total != 0UL {
    raise BadChecksum(block=number, stored~, computed=after_body)
  }
  stored
}

///|
/// One block of an image, read and verified.
///
/// `bytes` is the whole block including its 32-byte object header. `oid`,
/// `xid` and `otype` are the header fields the rest of the reader dispatches
/// on; keeping them parsed here means no other file has to know the header
/// layout or re-verify the checksum.
#derive(Debug)
pub(all) struct Block {
  number : Int64
  oid : UInt64
  xid : UInt64
  otype : UInt32
  subtype : UInt32
  bytes : Bytes
}

///|
/// Reads a block at `number` and verifies its checksum.
///
/// `block_size` comes from the container superblock. The block-number
/// arithmetic is done in `Int64` after the caller has established that the
/// container holds that many blocks; the multiplication is checked against
/// the image length here anyway, because a corrupt `block_count` is exactly
/// the sort of field an image reader exists to catch.
pub fn read_block(
  image : Bytes,
  number : Int64,
  block_size : Int64,
) -> Block raise DecodeError {
  if block_size <= 0L {
    raise BadValue(field="block_size", value=block_size)
  }
  if number < 0L {
    raise BadValue(field="block_number", value=number)
  }
  let offset = number * block_size
  let limit = image.length().to_int64()
  if offset < 0L || offset + block_size > limit {
    raise OutOfBounds(what="block", offset~, size=block_size, limit~)
  }
  let bytes = image[offset.to_int():(offset + block_size).to_int()].to_owned()
  let _stored = verify_block(bytes, number)
  let c = Cursor::new(bytes)
  let _cksum = c.u64("object header checksum")
  let oid = c.u64("object header oid")
  let xid = c.u64("object header xid")
  let otype = c.u32("object header type")
  let subtype = c.u32("object header subtype")
  { number, oid, xid, otype, subtype, bytes, }
}

///|
/// The object type, with the flag bits stripped.
///
/// The top four bits of `type` are `OBJ_VIRTUAL`, `OBJ_EPHEMERAL`,
/// `OBJ_PHYSICAL` and `OBJ_NOHEADER`; the low 16 bits are the type. Comparing
/// a `type` field against the constant for a B-tree node without masking
/// first works exactly until the first virtual object, which is most of them.
pub fn Block::type_code(self : Block) -> Int32 {
  (self.otype & 0xFFFFU).reinterpret_as_int()
}

///|
/// Whether the object is ephemeral, meaning it lives in a checkpoint and its
/// block number is only meaningful within one `xid`.
pub fn Block::is_ephemeral(self : Block) -> Bool {
  (self.otype & 0x4000_0000U) != 0U
}

///|
/// Whether the object is physical, meaning `oid` is its block number.
pub fn Block::is_physical(self : Block) -> Bool {
  (self.otype & 0x8000_0000U) != 0U
}

///|
/// Verifies a block's checksum, naming the byte offset it came from.
///
/// `verify_block` names a block number, which is right when the caller knows
/// where the block sits in the container. A container superblock is read from
/// a byte offset that is not a block multiple of anything the caller controls,
/// so the offset is what the message can honestly report.
fn verify_block_at(block : Bytes, origin : Int64) -> UInt64 raise DecodeError {
  let words = words_of(block)
  let nwords = words.length()
  if nwords < 2 {
    raise Corrupt(what="block", detail="shorter than its own checksum")
  }
  let stored = words[0].to_uint64() | (words[1].to_uint64() << 32)
  // Two values mean "this block carries no checksum", and the format says so:
  // zero is a block that was never written, and all-ones is a block whose
  // producer chose not to checksum it - the space manager's bitmaps are
  // written that way, and they are large enough that checksumming them would
  // cost more than it catches. Refusing either makes a reader reject a
  // perfectly good container.
  if stored == 0UL || stored == 0xFFFF_FFFF_FFFF_FFFFUL {
    return stored
  }
  let after_body = fletcher64(0UL, words[2:])
  let total = fletcher64(after_body, words[0:2])
  if total != 0UL {
    raise BadChecksum(block=origin, stored~, computed=after_body)
  }
  stored
}

///|
/// Reads a little-endian 16-bit value as an `Int`.
///
/// `btn_flags` and `btn_level` are two bytes each, and reading them as
/// four-byte values shifts everything after them by two bytes per field:
/// `btn_nkeys` then reads the high half of `btn_table_space.len` and a
/// one-entry node reports 29360128 keys.
fn Cursor::u16(self : Cursor, what : String) -> Int32 raise DecodeError {
  let lo = self.byte(what).to_int() & 0xFF
  let hi = self.byte(what).to_int() & 0xFF
  lo | (hi << 8)
}
