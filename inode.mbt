// Reading a file's bytes, which means three record types the directory
// listing does not need.
//
//   3  inode       mode, owner, timestamps, and the xfields that carry the size
//   8  file extent where one run of the file's bytes lives
//   4  xattr       extended attributes, and the symlink target on a symlink
//
// The size is not a fixed field of `j_inode_val_t`. It lives in an xfield -
// type 8, `DSTREAM` - which means a reader that stops at the fixed 92 bytes
// gets a mode and no size. That is the difference between listing a file and
// reading it.
//
// A file's data is a list of `(logical offset, length, physical block)` runs,
// not necessarily one. A fragmented file has several, and a file with a hole
// has a missing range; both are ordinary.

///|
/// `APFS_TYPE_INODE`: the record type carrying a file's own metadata.
const RECORD_TYPE_INODE : UInt64 = 3UL

///|
/// `APFS_TYPE_XATTR`: the record type for extended attributes.
const RECORD_TYPE_XATTR : UInt64 = 4UL

///|
/// `APFS_TYPE_FILE_EXTENT`: the record type saying where bytes live.
const RECORD_TYPE_FILE_EXTENT : UInt64 = 8UL

///|
/// `INO_EXT_TYPE_NAME`: the xfield holding the inode's own name.
///
/// Every inode carries its name again here, independently of the directory
/// record pointing at it. On a hard-linked file the two disagree in number,
/// which is why the directory record stays the authority for a listing.
const INO_EXT_TYPE_NAME : Int32 = 4

///|
/// `INO_EXT_TYPE_DSTREAM`: the xfield holding the file's size.
///
/// The fixed part of `j_inode_val_t` ends at byte 92 and names no size at all,
/// so this is the only place a regular file's length appears.
const INO_EXT_TYPE_DSTREAM : Int32 = 8

///|
/// `J_INODE_VAL_T_SIZE`: the fixed part of an inode record.
const INODE_FIXED_SIZE : Int32 = 92

///|
/// `FILE_EXTENT_LEN_MASK`: the low 56 bits of `j_file_extent_val_t.len_and_flags`
/// are the run's length; the top eight are flags.
const EXTENT_LEN_MASK : UInt64 = 0x00FF_FFFF_FFFF_FFFFUL

///|
/// `S_IFMT`: the mask that isolates the file type bits of a mode.
const S_IFMT : Int32 = 0o170000

///|
/// The symlink target's xattr name on disk.
const SYMLINK_XATTR : String = "com.apple.fs.symlink"

///|
/// One run of a file's bytes.
///
/// `logical` is the offset within the file, `length` is how many bytes this run
/// covers, and `block` is where the container holds them. A reader assembling a
/// file sorts by `logical` and copies each run to its place; a gap between runs
/// is a hole and reads as zeroes.
#derive(Debug)
pub(all) struct Extent {
  logical : UInt64
  length : Int64
  block : Int64
}

///|
/// A file's metadata, as far as reading its bytes needs it.
#derive(Debug)
pub(all) struct Inode {
  /// The inode number. 2 is the volume's root directory.
  id : Int64
  /// The parent's inode number, from the fixed part of the record.
  parent : Int64
  /// `mode` as `st_mode` carries it: file type in the top four bits,
  /// permissions in the low twelve. `0o100644` is a regular file readable by
  /// all and writable by its owner.
  mode : Int32
  /// The size in bytes, summed from the `DSTREAM` xfield. Zero for a
  /// directory, whose entries are not byte-addressed.
  size : Int64
  /// The inode's own name, from `INO_EXT_TYPE_NAME`.
  name : String
  /// Where the bytes live, in tree order. Empty for a directory, an empty
  /// file, or a symlink - a symlink's target is an xattr, not a data stream.
  extents : Array[Extent]
}

///|
/// Whether this inode is a directory.
///
/// `S_IFDIR` is `0o040000`. Testing the mode rather than a directory record's
/// four-bit type matters for an inode reached by number with no record in hand
/// - the root directory is one.
pub fn Inode::is_directory(self : Inode) -> Bool {
  (self.mode & S_IFMT) == 0o040000
}

///|
/// Whether this inode is a regular file.
pub fn Inode::is_file(self : Inode) -> Bool {
  (self.mode & S_IFMT) == 0o100000
}

///|
/// Whether this inode is a symbolic link.
pub fn Inode::is_symlink(self : Inode) -> Bool {
  (self.mode & S_IFMT) == 0o120000
}

///|
/// The permission bits, with the file type masked off.
pub fn Inode::permissions(self : Inode) -> Int32 {
  self.mode & 0o7777
}

///|
/// Drops the trailing NUL bytes a stored name carries.
///
/// APFS stores names as a length-counted run that includes the terminator, so
/// the length is one more than the name. Both the inode xfield and the xattr
/// name have this shape; trimming here keeps a caller from comparing
/// `"big.bin\u{0}"` against `"big.bin"` and concluding the name is wrong.
fn trim_trailing_nuls(b : Bytes) -> Bytes {
  let mut n = b.length()
  while n > 0 && b[n - 1] == b'\x00' {
    n = n - 1
  }
  b[0:n].to_owned()
}

///|
/// Reads one little-endian `u16` out of a byte array, zero past the end.
///
/// Zero rather than an error because every caller is walking a structure whose
/// length it has already checked against the record; a short read here means
/// the structure is truncated and the walk stops on its own.
fn u16_at(b : Bytes, off : Int32) -> Int32 {
  if off < 0 || off + 1 >= b.length() {
    return 0
  }
  (b[off].to_int() & 0xFF) | ((b[off + 1].to_int() & 0xFF) << 8)
}

///|
/// Returns the payload of one xfield, or `None` if the record does not have it.
///
/// The blob starts at byte 92 with `(count, used)` as two `u16`, then `count`
/// four-byte headers **as one block**, then the payloads, each padded up to a
/// multiple of eight bytes.
///
/// Headers-first is worth stating because the other reading - header, payload,
/// header, payload - still parses and yields a name that looks almost right:
/// the first four bytes of each payload get swallowed as the next header. The
/// cross-check is `used`, which counts header bytes plus aligned payload bytes
/// and comes out exact only for the headers-first layout. On the fixture, inode
/// 22 has `used = 48` for headers of 8 and payloads of 8 and 40.
fn xfield(bytes : Bytes, want : Int32) -> Bytes? {
  let len = bytes.length()
  if len <= INODE_FIXED_SIZE {
    return None
  }
  let count = u16_at(bytes, INODE_FIXED_SIZE)
  let headers_end = INODE_FIXED_SIZE + 4 + 4 * count
  if count <= 0 || headers_end > len {
    return None
  }
  let mut data_at = headers_end
  let mut i = 0
  while i < count {
    let h = INODE_FIXED_SIZE + 4 + 4 * i
    let kind = bytes[h].to_int()
    let size = u16_at(bytes, h + 2)
    if size < 0 || data_at + size > len {
      return None
    }
    if kind == want {
      return Some(bytes[data_at:data_at + size].to_owned())
    }
    // Payloads are eight-byte aligned, so a size that is not already a
    // multiple moves on past its own padding.
    data_at = data_at + (size + 7) / 8 * 8
    i = i + 1
  }
  None
}

///|
/// Decodes an inode record's value: the fixed fields, the `DSTREAM` size and
/// the inode's own name.
///
/// Shared by `inode` (which raises on a malformed record it is looking for)
/// and `inodes` (which skips one it is not).
fn decode_inode_record(id : Int64, vb : Bytes) -> Inode raise DecodeError {
  if vb.length() < INODE_FIXED_SIZE {
    raise Corrupt(
      what="inode record",
      detail="inode \{id} has a \{vb.length()}-byte value, shorter than its \{INODE_FIXED_SIZE}-byte fixed part",
    )
  }
  let parent = u64_le(vb, 0).reinterpret_as_int64()
  let mode = u16_at(vb, 80)
  let mut size : Int64 = 0L
  let dstream = xfield(vb, INO_EXT_TYPE_DSTREAM)
  match dstream {
    Some(d) => size = u64_le(d, 0).reinterpret_as_int64()
    None => ()
  }
  let mut name = ""
  let own_name = xfield(vb, INO_EXT_TYPE_NAME)
  match own_name {
    // The stored name carries a trailing NUL, which the size counts.
    Some(n) => name = string_of_bytes(trim_trailing_nuls(n))
    None => ()
  }
  { id, parent, mode, size, name, extents: [], }
}

///|
/// Decodes a file-extent record into the run it describes.
fn decode_extent_record(
  id : Int64,
  kb : Bytes,
  vb : Bytes,
) -> Extent raise DecodeError {
  if vb.length() < 16 {
    raise Corrupt(
      what="file extent record",
      detail="inode \{id} has a \{vb.length()}-byte extent, shorter than 16",
    )
  }
  let len_and_flags = u64_le(vb, 0)
  {
    // `j_file_extent_key_t` is the key word then the logical offset.
    logical: u64_le(kb, 8),
    length: (len_and_flags & EXTENT_LEN_MASK).reinterpret_as_int64(),
    block: u64_le(vb, 8).reinterpret_as_int64(),
  }
}

///|
/// Reads the inode with the given number.
///
/// This scans the tree from the root, because the tree is ordered by
/// `(parent inode, record type, name)` and an inode record is keyed by the
/// inode itself: no ordering makes "find inode 22" a lookup. A malformed
/// record for `id` is an error - the caller asked for that inode.
///
/// A caller that wants many inodes should use `inodes()`, which makes the same
/// walk once and builds a table. `--list --long` on the 2400-file fixture
/// took 16 seconds through one call per entry and takes under half a second
/// through the table: it was one whole-tree scan per row.
///
/// Extents and the inode record are separate records with the same object id,
/// so one pass collects both. They have to be paired: an extent list without
/// the size cannot say where the file ends, and a size without extents cannot
/// say where the bytes are.
pub fn FileSystem::inode(
  self : FileSystem,
  id : Int64,
) -> Inode raise DecodeError {
  let mut saw_inode = false
  let mut parent : Int64 = 0L
  let mut mode : Int32 = 0
  let mut size : Int64 = 0L
  let mut name = ""
  let extents : Array[Extent] = []
  // The walk may descend through interior nodes, so a volume too large for one
  // leaf reads exactly like one that fits: `walk` follows the children through
  // the volume's own object map.
  let _ = self.walk(self.root_block, fn(
    kb : Bytes,
    vb : Bytes,
  ) -> Bool raise DecodeError {
    if kb.length() < 8 {
      return false
    }
    let word = u64_le(kb, 0)
    if (word & OBJ_ID_MASK).reinterpret_as_int64() != id {
      return false
    }
    let record_type = word >> OBJ_TYPE_SHIFT
    if record_type == RECORD_TYPE_INODE {
      let ino = decode_inode_record(id, vb)
      parent = ino.parent
      mode = ino.mode
      size = ino.size
      name = ino.name
      saw_inode = true
    } else if record_type == RECORD_TYPE_FILE_EXTENT {
      extents.push(decode_extent_record(id, kb, vb))
    }
    false
  })
  if !saw_inode {
    raise Corrupt(what="inode", detail="no inode record for \{id}")
  }
  { id, parent, mode, size, name, extents, }
}

///|
/// `decode_inode_record`, returning `None` instead of raising.
///
/// For the table builder, which skips a malformed record so the rest of the
/// listing still shows up.
fn try_decode_inode_record(id : Int64, vb : Bytes) -> Inode? {
  let r = decode_inode_record(id, vb) catch { _ => return None }
  Some(r)
}

///|
/// `decode_extent_record`, returning `None` instead of raising.
fn try_decode_extent_record(id : Int64, kb : Bytes, vb : Bytes) -> Extent? {
  let r = decode_extent_record(id, kb, vb) catch { _ => return None }
  Some(r)
}

///|
/// Every inode in the volume, keyed by its number, from one walk of the tree.
///
/// The same records `inode` reads, collected in a single pass: an inode record
/// gives the metadata and a file-extent record with the same object id gives
/// a run of the data. Both are needed to read a file, and both come out of the
/// one walk. Records whose type is neither - directory records (9) and xattrs
/// (4) - are skipped: they are not inodes.
///
/// A malformed inode or extent record is skipped rather than raised. This is
/// the table a listing builds to show many inodes at once, and one damaged
/// record among thousands should not hide the rest: the entry appears as
/// `<unreadable>` in the listing. `inode(id)` is the call that raises on a bad
/// record, because there the caller asked for that specific inode.
pub fn FileSystem::inodes(
  self : FileSystem,
) -> Map[Int64, Inode] raise DecodeError {
  let table : Map[Int64, Inode] = Map([])
  // Extent records can sit before or after the inode record they belong to
  // depending on the tree order (a record type is part of the sort key), so
  // they are collected separately and attached in a second step. An extent
  // whose inode record never shows up is not an inode and does not enter the
  // table.
  let runs : Map[Int64, Array[Extent]] = Map([])
  // `walk` raises on the tree errors it always does (a corrupt node, a cycle,
  // a child the map cannot resolve). Those fail this call like they fail
  // `entries`; what is skipped below is only a record whose own value is
  // malformed.
  let _ = self.walk(self.root_block, fn(kb : Bytes, vb : Bytes) -> Bool {
    if kb.length() < 8 {
      return false
    }
    let word = u64_le(kb, 0)
    let id = (word & OBJ_ID_MASK).reinterpret_as_int64()
    let record_type = word >> OBJ_TYPE_SHIFT
    if record_type == RECORD_TYPE_INODE {
      match try_decode_inode_record(id, vb) {
        Some(ino) => table.set(id, ino)
        None => ()
      }
    } else if record_type == RECORD_TYPE_FILE_EXTENT {
      match try_decode_extent_record(id, kb, vb) {
        Some(ext) =>
          match runs.get(id) {
            Some(list) => list.push(ext)
            None => runs.set(id, [ext])
          }
        None => ()
      }
    }
    false
  })
  for id, list in runs {
    match table.get(id) {
      Some(ino) => table.set(id, { ..ino, extents: list, })
      None => ()
    }
  }
  table
}

///|
/// Reads a file's bytes.
///
/// The extent list is written in logical order by the tree, so the runs can be
/// copied back to back; a hole - a gap between one run's end and the next run's
/// start - is filled with zeroes, which is what the format means by a hole and
/// what reading the file on macOS gives.
///
/// The result is `size` bytes, taken from the `DSTREAM` xfield and not from the
/// sum of the extents: the last run of a file is padded out to a block
/// boundary, so the extent total is the space the file occupies and the
/// `DSTREAM` size is the space the file *is*.
pub fn FileSystem::read_file(
  self : FileSystem,
  id : Int64,
) -> Bytes raise DecodeError {
  // An encrypted volume's file data is ciphertext. The volume superblock and
  // the directory records are readable, so a listing works, but handing the
  // bytes back as if they were the file's content would be a wrong answer
  // that looks like a right one: the reader has no keybag, and says so.
  if self.volume.encrypted {
    raise Unsupported(what="file data in an encrypted volume")
  }
  let ino = self.inode(id)
  if ino.size < 0L {
    raise BadValue(field="inode size", value=ino.size)
  }
  let block_size = self.volume.block_size
  if block_size <= 0L {
    raise BadValue(field="block_size", value=block_size)
  }
  let total = ino.size.to_int()
  let out : FixedArray[Byte] = FixedArray::make(total, b'\x00')
  for e in ino.extents {
    let start = e.logical.to_int()
    if start >= total {
      continue
    }
    let want = e.length
    let limit = if start.to_int64() + want > total.to_int64() {
      total.to_int64() - start.to_int64()
    } else {
      want
    }
    if limit <= 0L {
      continue
    }
    // A run can span blocks, so it is walked a block at a time. These are data
    // blocks, not objects: they carry no header and no checksum, which is why
    // this uses `raw_block` rather than `block`. Running a data block through
    // `block` fails on a checksum the block never had.
    //
    // Every step is a whole block, so the offset inside the block being read is
    // always zero: `done` counts from the start of the run and the run starts
    // at the start of its first block. There is no partial first block to
    // handle, which is why this is a plain block walk rather than slice
    // arithmetic with a modulo in it.
    let mut done : Int64 = 0L
    while done < limit {
      let b = e.block + done / block_size
      let take = if block_size > limit - done {
        limit - done
      } else {
        block_size
      }
      let bytes = self.container.raw_block(b)
      if take > bytes.length().to_int64() {
        raise OutOfBounds(
          what="file extent",
          offset=take,
          size=take,
          limit=bytes.length().to_int64(),
        )
      }
      let mut k = 0
      while k < take.to_int() {
        out[start + done.to_int() + k] = bytes[k]
        k = k + 1
      }
      done = done + take
    }
  }
  out.unsafe_reinterpret_as_bytes()
}

///|
/// Reads a symbolic link's target.
///
/// A symlink stores its target as the `com.apple.fs.symlink` xattr rather than
/// as a data stream, so `read_file` on one returns nothing. The stored bytes
/// carry a trailing NUL, which `readlink(2)` does not return and neither does
/// this.
pub fn FileSystem::readlink(
  self : FileSystem,
  id : Int64,
) -> String raise DecodeError {
  let mut found : String? = None
  let _ = self.walk(self.root_block, fn(
    kb : Bytes,
    vb : Bytes,
  ) -> Bool raise DecodeError {
    if kb.length() < 10 {
      return false
    }
    let word = u64_le(kb, 0)
    if word >> OBJ_TYPE_SHIFT != RECORD_TYPE_XATTR ||
      (word & OBJ_ID_MASK).reinterpret_as_int64() != id {
      return false
    }
    let name_len = u16_at(kb, 8)
    if 10 + name_len > kb.length() {
      return false
    }
    let xname = string_of_bytes(
      trim_trailing_nuls(kb[10:10 + name_len].to_owned()),
    )
    if xname != SYMLINK_XATTR {
      return false
    }
    if vb.length() < 4 {
      raise Corrupt(
        what="xattr record",
        detail="symlink target is \{vb.length()} bytes, shorter than its header",
      )
    }
    let dlen = u16_at(vb, 2)
    if 4 + dlen > vb.length() {
      raise Corrupt(
        what="xattr record",
        detail="symlink target says \{dlen} bytes but the record holds \{vb.length() - 4}",
      )
    }
    // The stored value is NUL-terminated.
    found = Some(string_of_bytes(trim_trailing_nuls(vb[4:4 + dlen].to_owned())))
    true
  })
  match found {
    Some(t) => t
    None =>
      raise Corrupt(
        what="symlink",
        detail="no \{SYMLINK_XATTR} xattr for inode \{id}",
      )
  }
}
