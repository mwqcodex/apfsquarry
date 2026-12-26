// An APFS volume: its superblock, its own object map, and the filesystem
// tree that holds the directory and file records.
//
// A volume is what the Finder shows as a disk. Its superblock (`APSB`) names
// the volume's own object map and its filesystem tree, and both of those are
// virtual objects resolved through *that* map, not the container's. There are
// two maps in an image and they are not interchangeable: a container's map
// answers questions about volume superblocks, a volume's map answers
// questions about everything inside the volume. A reader that resolves a
// file's inode through the container map gets a block number that is
// plausible and wrong.
//
// The filesystem tree is one B-tree holding both directories and files, keyed
// by `(object id, record type, name)`. The record type is what distinguishes
// a directory entry from a file's own metadata, and the sort order is what
// makes a directory's children contiguous: a lookup by object id lands on the
// directory record, and the entries that follow it are its children.

///|
/// The `APSB` volume superblock, as far as a reader needs it.
#derive(Debug)
pub(all) struct Volume {
  container : Container
  oid : Int64
  name : String
  /// Case sensitivity and Unicode normalization are per-volume properties in
  /// APFS, and a reader that ignores them will miss files whose names differ
  /// only in case on a case-insensitive volume.
  case_insensitive : Bool
  /// Set when the volume's contents are encrypted. The container and the
  /// volume metadata are readable; the file data is not, without the key.
  encrypted : Bool
  /// Root directory's inode number. Filesystem-tree lookups start here.
  root_tree_oid : Int64
  extentref_tree_oid : Int64
  omap_oid : Int64
  /// Number of regular files - the count is a field the volume keeps, and
  /// comparing it against what a tree walk finds is a real consistency check.
  file_count : Int64
  dir_count : Int64
  block_size : Int64
  /// `apfs_formatted_by.id` - the program that created the volume, e.g.
  /// `newfs_apfs (2811.160.7.0.4)`. It is the closest thing an APFS image
  /// carries to a version number: the format has no single version field,
  /// only feature bits and the name of the tool that last laid the volume
  /// out. Kept so a caller can print it rather than guess.
  formatted_by : String
  /// `apfs_incompatible_features` - the flags that say the reader must
  /// understand a feature to read the volume correctly. Unknown bits are
  /// refused rather than ignored: a flag this reader does not know is the
  /// format saying "the layout changed".
  incompatible_features : UInt64
}

///|
/// The `APSB` magic as a little-endian 32-bit value.
const APSB_MAGIC : UInt32 = 0x42535041

///|
/// `APFS_VOL_ROLE_*` bits live in the volume's incompatible features; the
/// first bit of interest here is the encryption flag in `apfs_fs_flags`.
const APFS_FS_UNENCRYPTED : UInt64 = 0x0000_0001UL

///|
/// The volume incompatible-feature bits this reader understands.
///
/// Each one changes what a writer may do, not the layout of the structures
/// this reader walks:
///
///   - `CASE_INSENSITIVE` (0x1): names compare without case
///   - `DATALESS_SNAPS` (0x2): snapshots that do not carry data
///   - `ENC_ROLLED` (0x4): a key-rolled encrypted volume (file data is
///     refused by `read_file` anyway)
///   - `NORMALIZATION_INSENSITIVE` (0x8): names are not normalised
///   - `INCOMPLETE_RESTORE` (0x10): an interrupted restore
///   - `SEALED_VOLUME` (0x20): signed system volume (the signature is not
///     verified; the trees read the same)
///   - `EXTENT_PREALLOC_FLAG` (0x80): an extent may run past end of file;
///     `read_file` clips at the `DSTREAM` size so it reads correctly
///
/// Bits 0x40 (called PFK or reserved depending on the source) and 0x100
/// (secondary filesystem root) are not accepted: their meaning is not
/// agreed between the two reference headers, and a reader that does not
/// know what a bit means cannot know whether the layout it reads is the one
/// the offsets were verified against.
const APFS_KNOWN_INCOMPAT : UInt64 = 0xBFUL

///|
/// `APFS_INCOMPAT_CASE_INSENSITIVE` in the volume's incompatible features.
///
/// `newfs_apfs` sets this for a volume formatted without `-s`; the default on
/// macOS is case-insensitive, so a reader that assumes case sensitivity will
/// look for `README.md` and miss `readme.md` that the volume considers the
/// same name.
const APFS_INCOMPAT_CASE_INSENSITIVE : UInt64 = 0x1

///|
/// Parses a volume superblock that has already been read and verified.
///
/// The field offsets are those of `apfs_superblock_t`. They matter more than
/// usual here: `apfs_volname` sits at byte 696, after a `btree_info_t`-sized
/// run of provenance records, so a parser that reads it right after the
/// counts gets two bytes out of a UUID and calls the volume `"\u{02}"`. The
/// skips below are written as explicit lengths with the field they skip
/// named, rather than as one offset, so that a wrong total is visible.
pub fn parse_volume(
  block : Block,
  container : Container,
) -> Volume raise DecodeError {
  let bytes = block.bytes
  // Fields are read by absolute offset rather than by walking a cursor.
  // `apfs_superblock_t` has a reserved eight-byte gap that the published
  // struct layout does not name, and a single wrong skip silently shifts
  // every field after it: the first version of this parser read the volume
  // name out of a UUID and reported 16 files as 0.
  let magic = read_u32_at(bytes, 32L, "apfs_magic")
  if magic != APSB_MAGIC {
    raise BadMagic(
      what="volume superblock",
      expected=mask_bytes(APSB_MAGIC),
      found=mask_bytes(magic),
    )
  }
  let incompat = read_u64_at(bytes, 56L, "apfs_incompatible_features")
  let unknown = incompat & (0xFFFF_FFFF_FFFF_FFFFUL ^ APFS_KNOWN_INCOMPAT)
  if unknown != 0UL {
    raise Unsupported(what="volume incompatible features 0x\{hex64(unknown)}")
  }
  // These three tree pointers sit eight bytes later in the published
  // `apfs_superblock_t` (120, 128, 136) than they do in the images this
  // reader was checked against (128, 136, 144). The published layout has
  // `apfs_root_tree_type`, `apfs_extentref_tree_type` and
  // `apfs_snap_meta_tree_type` as three consecutive `u32` between
  // `apfs_meta_crypto` and `apsb_omap_oid`, and this image agrees with that
  // for the types at 112..124 - what it does not do is pad before the first
  // oid. Reading at the published offsets yields `omap_oid = 85` where a
  // B-tree node's oid lives, and the object map is at 128.
  //
  // The offsets below are the ones the bytes support: 128 is a block whose
  // `OBJECT_TYPE_OMAP` and whose own `oid` equals its block number, 136 is
  // the oid the volume's object map answers with (1028), and that answer is
  // the filesystem tree.
  let omap_oid = read_u64_at(bytes, 128L, "apsb_omap_oid").reinterpret_as_int64()
  let root_tree_oid = read_u64_at(bytes, 136L, "apsb_root_tree_oid").reinterpret_as_int64()
  let extentref_tree_oid = read_u64_at(bytes, 144L, "apsb_extentref_tree_oid").reinterpret_as_int64()
  let num_files = read_u64_at(bytes, 176L, "apfs_num_files").reinterpret_as_int64()
  let num_directories = read_u64_at(bytes, 184L, "apfs_num_directories").reinterpret_as_int64()
  let fs_flags = read_u64_at(bytes, 264L, "apfs_fs_flags")
  let name_buf = FixedArray::make(256, b'\x00')
  let mut j = 0
  while j < 256 {
    let off = 704 + j
    if off >= bytes.length() {
      break
    }
    name_buf[j] = bytes[off]
    j = j + 1
  }
  // `apfs_formatted_by.id` is a 32-byte name at byte 272 of the volume
  // superblock, then a u64 timestamp and a u64 xid; only the name is kept.
  let by_buf = FixedArray::make(32, b'\x00')
  let mut b = 0
  while b < 32 {
    let off = 272 + b
    if off >= bytes.length() {
      break
    }
    by_buf[b] = bytes[off]
    b = b + 1
  }
  let mut by_end = 0
  while by_end < 32 {
    if by_buf[by_end] == b'\x00' {
      break
    }
    by_end = by_end + 1
  }
  let formatted_by = bytes_to_string(by_buf[:by_end])
  let mut name_end = 0
  while name_end < 256 {
    if name_buf[name_end] == b'\x00' {
      break
    }
    name_end = name_end + 1
  }
  let name = bytes_to_string(name_buf[:name_end])
  {
    container,
    oid: block.oid.reinterpret_as_int64(),
    name,
    case_insensitive: (incompat & APFS_INCOMPAT_CASE_INSENSITIVE) != 0UL,
    encrypted: (fs_flags & APFS_FS_UNENCRYPTED) == 0UL,
    root_tree_oid,
    extentref_tree_oid,
    omap_oid,
    file_count: num_files,
    dir_count: num_directories,
    block_size: container.block_size,
    formatted_by,
    incompatible_features: incompat,
  }
}

///|
/// Reads a little-endian 32-bit value at an absolute offset.
///
/// Absolute rather than cursor-relative so that a single wrong field offset
/// cannot shift everything after it. An APFS object a reader cares about is a
/// few hundred bytes into a 4 KiB block, and reading by offset keeps each
/// field's position reviewable against a hex dump.
fn read_u32_at(
  bytes : Bytes,
  offset : Int64,
  what : String,
) -> UInt32 raise DecodeError {
  let limit = bytes.length().to_int64()
  if offset < 0L || offset + 4L > limit {
    raise OutOfBounds(what~, offset~, size=4L, limit~)
  }
  let o = offset.to_int()
  let b0 = bytes[o].to_int().reinterpret_as_uint()
  let b1 = bytes[o + 1].to_int().reinterpret_as_uint()
  let b2 = bytes[o + 2].to_int().reinterpret_as_uint()
  let b3 = bytes[o + 3].to_int().reinterpret_as_uint()
  b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)
}

///|
/// Reads a little-endian 64-bit value at an absolute offset.
fn read_u64_at(
  bytes : Bytes,
  offset : Int64,
  what : String,
) -> UInt64 raise DecodeError {
  let lo = read_u32_at(bytes, offset, what).to_uint64()
  let hi = read_u32_at(bytes, offset + 4L, what).to_uint64()
  lo | (hi << 32)
}

///|
/// Copies a byte array to a string, treating it as UTF-8.
///
/// A volume name is UTF-8 on disk and is NUL-terminated within its fixed field.
/// This stops at the first NUL - taking the whole field would report `"Pop"`
/// followed by 253 NULs - and then decodes the rest the same way a file name is
/// decoded, through the one UTF-8 decoder in `fs.mbt`.
///
/// The volume name and the file names used to be decoded by two different
/// functions, and this one mapped every non-ASCII byte to a replacement
/// character: a volume called 备份卷 reported nine U+FFFD while a file in it
/// named the same way decoded correctly. Sharing the decoder is what keeps them
/// from drifting apart again.
pub fn bytes_to_string(bytes : ArrayView[Byte]) -> String {
  let mut end = 0
  while end < bytes.length() && bytes[end] != b'\x00' {
    end = end + 1
  }
  let buf : FixedArray[Byte] = FixedArray::make(end, b'\x00')
  let mut i = 0
  while i < end {
    buf[i] = bytes[i]
    i = i + 1
  }
  string_of_bytes(buf.unsafe_reinterpret_as_bytes())
}
