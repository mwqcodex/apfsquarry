// Reading Apple File System disk images.
//
// APFS is the filesystem macOS uses for the boot volume, every external drive
// it formats and every iOS device backup. Its on-disk structures were never
// published field by field: Apple's "Apple File System Reference" describes
// the container, the checkpoint mechanism and the encryption design, but the
// object layouts have to be read out of the reference implementation that
// Apple shipped as part of macOS and out of the two independent readers that
// exist, `apfs-fuse` and the Linux kernel's `apfs` module.
//
// That is why nothing in MoonBit read APFS before this. It is not that the
// format is undocumented; it is that the documentation stops at exactly the
// point where a reader has to start, and everything past that point is a
// struct layout you have to either transcribe correctly or fail on loudly.
//
// The layers here are separate for the same reason they are separate in
// lzfsescope: a bug in the checksum is not a bug in the B-tree, and a test
// that fails should say which layer it was in.

///|
/// Anything that can go wrong reading an APFS image.
///
/// The variants name *what* failed. An image is a file the caller did not
/// write, and "this is corrupt" is not actionable: the reader either did not
/// find the container, or found a block whose checksum says the bytes are not
/// what was written, or found a structure the format allows but this reader
/// does not implement. Those are three different fixes and a caller needs to
/// be able to tell them apart.
pub suberror DecodeError {
  /// The bytes at an expected offset are not the magic the format requires.
  BadMagic(
    what~ : String,
    expected~ : FixedArray[Byte],
    found~ : FixedArray[Byte],
  )
  /// A field claims more bytes than the image holds, or a block number is past
  /// the end of the container.
  OutOfBounds(what~ : String, offset~ : Int64, size~ : Int64, limit~ : Int64)
  /// A block's Fletcher-64 checksum does not verify.
  ///
  /// This is the one error an image reader must never swallow. Every object in
  /// an APFS container - the container superblock, each checkpoint map, every
  /// B-tree node - carries a checksum over its whole block. A reader that
  /// skips it will happily return file contents assembled from bytes that were
  /// being rewritten when the image was taken, and the caller has no way to
  /// know the difference.
  BadChecksum(block~ : Int64, stored~ : UInt64, computed~ : UInt64)
  /// The container or volume is internally inconsistent: a referenced object
  /// is not the type its referrer says it is, or a count does not match the
  /// data behind it.
  Corrupt(what~ : String, detail~ : String)
  /// A value the format defines but this reader does not implement.
  Unsupported(what~ : String)
  /// A field is outside the range the format allows.
  BadValue(field~ : String, value~ : Int64)
}

///|
/// Renders an error for a human.
pub fn DecodeError::to_string(self : DecodeError) -> String {
  match self {
    BadMagic(what~, expected~, found~) =>
      "\{what}: expected magic \{hex4(expected)} but found \{hex4(found)}"
    OutOfBounds(what~, offset~, size~, limit~) =>
      "\{what}: [\{offset}, \{offset} + \{size}) is outside the readable range ending at \{limit}"
    BadChecksum(block~, stored~, computed~) =>
      "block \{block}: Fletcher-64 checksum in the object header does not verify (header says 0x\{hex64(stored)}, body hashes to 0x\{hex64(computed)})"
    Corrupt(what~, detail~) => "\{what}: \{detail}"
    Unsupported(what~) => "unsupported: \{what}"
    BadValue(field~, value~) => "\{field}: value \{value} is out of range"
  }
}

///|
/// Formats four bytes as lower-case hex, no prefix.
///
/// Magics are compared as byte sequences rather than as integers so that a
/// message can show the four characters that were actually there. `NXSB` read
/// as a little-endian integer is `0x4253584e`, which tells a reader nothing
/// about what the file contains.
pub fn hex4(bytes : FixedArray[Byte]) -> String {
  let digits : Array[Char] = [
    '0', '1', '2', '3', '4', '5', '6', '7', '8', '9', 'a', 'b', 'c', 'd', 'e', 'f',
  ]
  let out = StringBuilder()
  let mut i = 0
  while i < bytes.length() {
    let b = bytes[i].to_int()
    out.write_char(digits[(b >> 4) & 0xF])
    out.write_char(digits[b & 0xF])
    i = i + 1
  }
  out.to_string()
}

///|
/// Formats a 64-bit value as lower-case hex, no prefix.
///
/// APFS checksums are unsigned 64-bit values whose top bit is set half the
/// time. Writing one as a signed `Int64` turns `0xce3de5bfb13c538a` into
/// `-3576275095105342582`, which is not a value anybody can compare against
/// what a hex dump of the image shows.
pub fn hex64(v : UInt64) -> String {
  let digits : Array[Char] = [
    '0', '1', '2', '3', '4', '5', '6', '7', '8', '9', 'a', 'b', 'c', 'd', 'e', 'f',
  ]
  let out = StringBuilder()
  let mut n = v
  if n == 0UL {
    out.write_char('0')
    return out.to_string()
  }
  let rev : Array[Char] = []
  while n > 0UL {
    rev.push(digits[(n % 16UL).to_int()])
    n = n / 16UL
  }
  let mut i = rev.length() - 1
  while i >= 0 {
    out.write_char(rev[i])
    i = i - 1
  }
  out.to_string()
}

///|
/// Reinterprets a little-endian 32-bit magic as four bytes, for messages.
///
/// The error type carries `FixedArray[Byte]` so that a message can show the
/// bytes that were actually there; the comparison itself happens on integers.
pub fn mask_bytes(v : UInt32) -> FixedArray[Byte] {
  let out : FixedArray[Byte] = FixedArray::make(4, b'\x00')
  let mut i = 0
  while i < 4 {
    out[i] = ((v >> (8 * i)) & 0xFFU).reinterpret_as_int().to_byte()
    i = i + 1
  }
  out
}

///|
/// Finds the APFS container inside an image and returns its byte offset.
///
/// An APFS image comes in two shapes that a reader has to handle without
/// being told which it has. A whole-disk image - what `hdiutil create`
/// writes, what macOS puts on an external drive, what an iOS backup
/// container is - starts with a GPT whose partition table points at the APFS
/// partition, so the container superblock is some blocks into the file. A bare
/// container image has the superblock at byte 32, right after the object
/// header.
///
/// Scanning for `NXSB` rather than parsing the GPT is deliberate: a GPT is a
/// second format with its own CRC-32 and its own backup copy, and the magic is
/// unambiguous. The cost is that a partition whose contents happen to contain
/// `NXSB` at the right alignment and pass a Fletcher-64 check would be
/// mistaken for the container - a collision a reader is not going to meet by
/// accident, and one the checksum makes expensive to forge.
pub fn find_container(image : Bytes) -> Int64 raise DecodeError {
  let len = image.length()
  if len < 4096 {
    raise OutOfBounds(what="image", offset=0L, size=4096L, limit=len.to_int64())
  }
  // Scan 4 KiB boundaries for a container superblock. A GPT puts the
  // partition start on a 512-byte boundary that is also a 4096-byte boundary
  // for every disk macOS formats, and a bare container image is found at
  // offset zero by the same loop.
  let block : Int64 = 4096L
  let mut off : Int64 = 0L
  let limit = len.to_int64()
  while off + block <= limit {
    let b = image[off.to_int():(off + block).to_int()]
    if b[32] == b'N' && b[33] == b'X' && b[34] == b'S' && b[35] == b'B' {
      if block_verifies(b.to_owned(), off) {
        return off
      }
    }
    off = off + block
  }
  raise BadMagic(
    what="image: no APFS container superblock found",
    expected=mask_bytes(0x4253584E),
    found=[b'?', b'?', b'?', b'?'],
  )
}

///|
/// Whether a candidate block's checksum verifies.
///
/// A magic alone is four bytes and a corrupt or coincidental `NXSB` is not
/// worth much; the Fletcher-64 check is what makes the scan safe. A block
/// that fails it is simply not a container, which is why this returns a
/// `Bool` rather than propagating: inside a search, a rejection is not an
/// error.
fn block_verifies(block : Bytes, origin : Int64) -> Bool {
  let r = verify_block_at(block, origin) catch { _ => return false }
  let _ = r
  true
}
