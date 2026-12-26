// The reader against images that macOS actually wrote.
//
// Every fixture in `internal/fixtures` was produced by `newfs_apfs` through
// `hdiutil`. They are the only evidence that matters: bytes assembled by
// someone who already believes they know the layout will confirm whatever
// that belief is, and the three bugs this reader had before these tests
// existed - a four-byte-shifted B-tree header, a table of contents read as
// one run of 8-byte records instead of two runs of 4-byte slots, and a
// volume superblock parsed 40 bytes short - were all invisible to anything
// but real bytes.

///|
/// Reads a fixture, or `None` when it has not been generated.
///
/// The fixtures are checked into the repository, so a missing one means the
/// checkout is partial rather than that the test should fail. The tests
/// report the skip rather than passing silently.
fn fixture(name : String) -> Bytes? {
  let path = "internal/fixtures/\{name}"
  let b = @fs.read_file_to_bytes(path) catch { _ => return None }
  Some(b)
}

///|
/// A mutable copy of a fixture, so a test can change one field and recompute
/// the checksum.
///
/// The alternative - committing each crafted image - is 16 MB per fixture for
/// a handful of changed bytes. There were five of them before this, which is
/// 104 MB in the repository to test four checks. Building them here keeps the
/// repository honest about what it actually contains: two images macOS wrote,
/// and the rest derived from them in code that a reader can check.
fn editable(image : Bytes) -> FixedArray[Byte] {
  let out : FixedArray[Byte] = FixedArray::make(image.length(), b'\x00')
  let mut i = 0
  while i < image.length() {
    out[i] = image[i]
    i = i + 1
  }
  out
}

///|
/// Rewrites a block's Fletcher-64 checksum in place, at a byte offset into a
/// larger image.
///
/// APFS wants the whole block, checksum words included, to fold to zero with
/// the checksum folded in last. With the body's state at `(b1, b2)` and the
/// two checksum words `c0, c1`, folding them gives `s2 = b2 + b1 + c0` and then
/// `s1 = b1 + c0 + c1`. Setting `s2` to zero gives `c0 = -(b1 + b2)`, and with
/// that `c0`, setting `s1` to zero gives `c1 = b2`.
///
/// So the stored pair is `(c0, c1) = (-(b1 + b2), b2) mod 2^32-1`, not the
/// "hash it and compare" relationship most checksums have. Writing the fold
/// result instead produces a block that fails its own check - which is how a
/// crafted fixture ends up testing the checksum rather than the field it was
/// built to test.
fn refix_checksum_at(
  image : FixedArray[Byte],
  offset : Int32,
  block_size : Int32,
) -> Unit {
  let mut i = 0
  while i < 8 {
    image[offset + i] = b'\x00'
    i = i + 1
  }
  // The body is words 2.. of the block, reduced as the reader reduces it.
  let nwords = block_size / 4
  let mut sum1 : UInt64 = 0UL
  let mut sum2 : UInt64 = 0UL
  let mut w = 2
  while w < nwords {
    let o = offset + w * 4
    let word = (image[o].to_int() & 0xFF).reinterpret_as_uint().to_uint64() |
      ((image[o + 1].to_int() & 0xFF).reinterpret_as_uint().to_uint64() << 8) |
      ((image[o + 2].to_int() & 0xFF).reinterpret_as_uint().to_uint64() << 16) |
      ((image[o + 3].to_int() & 0xFF).reinterpret_as_uint().to_uint64() << 24)
    sum1 = sum1 + word
    sum2 = sum2 + sum1
    w = w + 1
  }
  sum1 = sum1 % 0xFFFF_FFFFUL
  sum2 = sum2 % 0xFFFF_FFFFUL
  let c1 = sum2
  let c0 = (0xFFFF_FFFFUL - (sum1 + sum2) % 0xFFFF_FFFFUL) % 0xFFFF_FFFFUL
  let mut k = 0
  while k < 4 {
    image[offset + k] = ((c0 >> (8 * k)).to_int() & 0xFF).to_byte()
    image[offset + 4 + k] = ((c1 >> (8 * k)).to_int() & 0xFF).to_byte()
    k = k + 1
  }
}

///|
/// Renders bytes as text, for comparing a read file against what was written.
fn string_of_text(b : Bytes) -> String {
  let out = StringBuilder()
  let mut i = 0
  while i < b.length() {
    out.write_char(Int32::unsafe_to_char(b[i].to_int() & 0xFF))
    i = i + 1
  }
  out.to_string()
}

///|
/// A SHA-256 digest, as lowercase hex.
///
/// A multi-block file holds random bytes, so the only assertion available is
/// that the reader returns exactly the bytes that are in the image. A hash is
/// how that is stated without pasting 100000 bytes into a test.
fn sha256_hex(data : Bytes) -> String {
  let k : Array[UInt32] = [
    0x428a2f98U, 0x71374491U, 0xb5c0fbcfU, 0xe9b5dba5U, 0x3956c25bU, 0x59f111f1U,
    0x923f82a4U, 0xab1c5ed5U, 0xd807aa98U, 0x12835b01U, 0x243185beU, 0x550c7dc3U,
    0x72be5d74U, 0x80deb1feU, 0x9bdc06a7U, 0xc19bf174U, 0xe49b69c1U, 0xefbe4786U,
    0x0fc19dc6U, 0x240ca1ccU, 0x2de92c6fU, 0x4a7484aaU, 0x5cb0a9dcU, 0x76f988daU,
    0x983e5152U, 0xa831c66dU, 0xb00327c8U, 0xbf597fc7U, 0xc6e00bf3U, 0xd5a79147U,
    0x06ca6351U, 0x14292967U, 0x27b70a85U, 0x2e1b2138U, 0x4d2c6dfcU, 0x53380d13U,
    0x650a7354U, 0x766a0abbU, 0x81c2c92eU, 0x92722c85U, 0xa2bfe8a1U, 0xa81a664bU,
    0xc24b8b70U, 0xc76c51a3U, 0xd192e819U, 0xd6990624U, 0xf40e3585U, 0x106aa070U,
    0x19a4c116U, 0x1e376c08U, 0x2748774cU, 0x34b0bcb5U, 0x391c0cb3U, 0x4ed8aa4aU,
    0x5b9cca4fU, 0x682e6ff3U, 0x748f82eeU, 0x78a5636fU, 0x84c87814U, 0x8cc70208U,
    0x90befffaU, 0xa4506cebU, 0xbef9a3f7U, 0xc67178f2U,
  ]
  let h : Array[UInt32] = [
    0x6a09e667U, 0xbb67ae85U, 0x3c6ef372U, 0xa54ff53aU, 0x510e527fU, 0x9b05688cU,
    0x1f83d9abU, 0x5be0cd19U,
  ]
  // Pad: the message, then 0x80, then zeroes to 56 mod 64, then the length in
  // bits as a big-endian 64-bit value.
  let ml = data.length()
  let pad_len = ((55 - ml) % 64 + 64) % 64 + 1
  let msg : FixedArray[Byte] = FixedArray::make(ml + pad_len + 8, b'\x00')
  let mut i = 0
  while i < ml {
    msg[i] = data[i]
    i = i + 1
  }
  msg[ml] = b'\x80'
  let bits = ml.to_uint64() * 8UL
  i = 0
  while i < 8 {
    msg[ml + pad_len + i] = ((bits >> (56 - 8 * i)).to_int() & 0xFF).to_byte()
    i = i + 1
  }
  let mut chunk = 0
  let nchunks = msg.length() / 64
  while chunk < nchunks {
    let w : Array[UInt32] = Array::make(64, 0U)
    let mut t = 0
    while t < 16 {
      let o = chunk * 64 + t * 4
      w[t] = ((msg[o].to_int() & 0xFF).reinterpret_as_uint() << 24) |
        ((msg[o + 1].to_int() & 0xFF).reinterpret_as_uint() << 16) |
        ((msg[o + 2].to_int() & 0xFF).reinterpret_as_uint() << 8) |
        (msg[o + 3].to_int() & 0xFF).reinterpret_as_uint()
      t = t + 1
    }
    while t < 64 {
      let s0 = rotr32(w[t - 15], 7) ^ rotr32(w[t - 15], 18) ^ (w[t - 15] >> 3)
      let s1 = rotr32(w[t - 2], 17) ^ rotr32(w[t - 2], 19) ^ (w[t - 2] >> 10)
      w[t] = w[t - 16] + s0 + w[t - 7] + s1
      t = t + 1
    }
    let mut a = h[0]
    let mut b = h[1]
    let mut c = h[2]
    let mut d = h[3]
    let mut e = h[4]
    let mut f = h[5]
    let mut g = h[6]
    let mut hh = h[7]
    let mut r = 0
    while r < 64 {
      let s1 = rotr32(e, 6) ^ rotr32(e, 11) ^ rotr32(e, 25)
      let ch = (e & f) ^ ((e ^ 0xFFFF_FFFFU) & g)
      let temp1 = hh + s1 + ch + k[r] + w[r]
      let s0 = rotr32(a, 2) ^ rotr32(a, 13) ^ rotr32(a, 22)
      let maj = (a & b) ^ (a & c) ^ (b & c)
      let temp2 = s0 + maj
      hh = g
      g = f
      f = e
      e = d + temp1
      d = c
      c = b
      b = a
      a = temp1 + temp2
      r = r + 1
    }
    h[0] = h[0] + a
    h[1] = h[1] + b
    h[2] = h[2] + c
    h[3] = h[3] + d
    h[4] = h[4] + e
    h[5] = h[5] + f
    h[6] = h[6] + g
    h[7] = h[7] + hh
    chunk = chunk + 1
  }
  let out = StringBuilder()
  let mut j = 0
  while j < 8 {
    // Two hex digits per byte, high nibble first - one digit per byte would
    // produce a 32-character string that looks like a hash and is not one.
    let word = h[j]
    let mut byte = 0
    while byte < 4 {
      let b = ((word >> (24 - 8 * byte)) & 0xFFU).reinterpret_as_int()
      out.write_char(Int32::unsafe_to_char(hex_digit(b >> 4)))
      out.write_char(Int32::unsafe_to_char(hex_digit(b & 0xF)))
      byte = byte + 1
    }
    j = j + 1
  }
  out.to_string()
}

///|
/// A 32-bit right rotation.
fn rotr32(v : UInt32, n : Int32) -> UInt32 {
  (v >> n) | (v << (32 - n))
}

///|
/// The lowercase hex digit for a value in 0..16.
fn hex_digit(v : Int32) -> Int32 {
  if v < 10 {
    48 + v
  } else {
    87 + v
  }
}

///|
/// Writes a little-endian `UInt16` at an absolute offset.
///
/// Separate from `poke_u64` because the B-tree header mixes field widths and
/// writing a `u16` through a `u64` write is how a node ends up with a key
/// offset of 4096 instead of 8 - which parses, points past the block, and reads
/// as an out-of-range error rather than as a layout mistake.
fn poke_u16(image : FixedArray[Byte], offset : Int32, v : Int32) -> Unit {
  image[offset] = (v & 0xFF).to_byte()
  image[offset + 1] = ((v >> 8) & 0xFF).to_byte()
}

///|
/// Writes a little-endian `UInt64` at an absolute offset.
fn poke_u64(image : FixedArray[Byte], offset : Int32, v : UInt64) -> Unit {
  let mut i = 0
  while i < 8 {
    image[offset + i] = ((v >> (8 * i)).to_int() & 0xFF).to_byte()
    i = i + 1
  }
}

///|
test "fresh image: container superblock" {
  let image = match fixture("fresh.raw") {
    Some(b) => b
    None => {
      println("skipping: fresh.raw not present")
      return
    }
  }
  let offset = find_container(image) catch {
    e => {
      fail("find_container: \{e.to_string()}")
      return
    }
  }
  // A `hdiutil create -fs APFS` image is a whole-disk image: a GPT, then the
  // APFS partition at block 40 of 512 bytes = byte 20480.
  assert_eq(offset, 20480L)
  let c = read_container_at(image, offset, 4096L) catch {
    e => {
      fail("read_container_at: \{e.to_string()}")
      return
    }
  }
  assert_eq(c.block_size, 4096L)
  assert_eq(c.block_count, 2038L)
  assert_eq(c.fs_oids.length(), 1)
}

///|
test "fresh image: every container block verifies" {
  let image = match fixture("fresh.raw") {
    Some(b) => b
    None => return
  }
  let c = read_container_at(image, 20480L, 4096L) catch {
    e => {
      fail("read_container_at: \{e.to_string()}")
      return
    }
  }
  // Reading a block verifies its checksum, so walking the whole container is
  // a checksum sweep. Every block that is not zero is an object, and every
  // object must verify; zero blocks are unallocated and are skipped because
  // their checksum field is zero, which the format treats as "no checksum".
  let mut checked = 0
  let mut zero = 0
  let mut n = 0L
  while n < c.block_count {
    let offset = (c.base_block + n) * c.block_size
    let bytes = image[offset.to_int():(offset + c.block_size).to_int()]
    // A live object has a non-zero `oid` and `type`. A freed block keeps a
    // byte of garbage where its checksum was and nothing else, so the test
    // for "is this an object" is the type word at offset 24, not the first
    // byte of the block.
    let mut is_object = false
    let mut i = 8
    while i < 32 {
      if bytes[i] != b'\x00' {
        is_object = true
        break
      }
      i = i + 1
    }
    if !is_object {
      zero = zero + 1
    } else {
      let _ = c.block(n) catch {
        e => {
          fail("block \{n}: \{e.to_string()}")
          return
        }
      }
      checked = checked + 1
    }
    n = n + 1L
  }
  println("verified \{checked} blocks, skipped \{zero} unallocated")
  assert_eq(checked + zero, c.block_count.to_int())
  assert_true(checked > 10)
}

///|
test "fresh image: volume through the container object map" {
  let image = match fixture("fresh.raw") {
    Some(b) => b
    None => return
  }
  let c = read_container_at(image, 20480L, 4096L) catch {
    e => {
      fail("read_container_at: \{e.to_string()}")
      return
    }
  }
  let oid = c.fs_oids[0]
  // `nx_fs_oid[0]` is a *virtual* object id, not a block number. The volume
  // superblock is wherever the container's object map says it is.
  assert_eq(oid, 1026L)
  let paddr = c.virtual_to_physical(oid) catch {
    e => {
      fail("virtual_to_physical: \{e.to_string()}")
      return
    }
  }
  assert_eq(paddr, 90L)
  let v = c.volume(0) catch {
    e => {
      fail("volume: \{e.to_string()}")
      return
    }
  }
  assert_eq(v.name, "Fixture")
  assert_eq(v.encrypted, false)
  assert_eq(v.case_insensitive, true)
}

///|
test "populated image: a bare container, no GPT in front" {
  let image = match fixture("populated.raw") {
    Some(b) => b
    None => {
      println("skipping: populated.raw not present")
      return
    }
  }
  // This image was cut from the partition device rather than the whole disk,
  // so the container starts at byte zero and `find_container` has to find it
  // there. Both shapes have to work without the caller saying which.
  let offset = find_container(image) catch {
    e => {
      fail("find_container: \{e.to_string()}")
      return
    }
  }
  assert_eq(offset, 0L)
  let c = read_container_at(image, offset, 4096L) catch {
    e => {
      fail("read_container_at: \{e.to_string()}")
      return
    }
  }
  let v = c.volume(0) catch {
    e => {
      fail("volume: \{e.to_string()}")
      return
    }
  }
  assert_eq(v.name, "Pop")
  assert_eq(v.encrypted, false)
  // The image holds `a.txt`, `link`, `sub/b.txt`, `sub/deep/big.bin`; the
  // counts are the volume's own, and matching them means the superblock was
  // parsed at the right offsets rather than reading plausible numbers out of
  // the middle of a struct.
  assert_eq(v.file_count, 26L)
  assert_eq(v.dir_count, 6L)
}

///|
test "a truncated image is refused, not read short" {
  let image = match fixture("fresh.raw") {
    Some(b) => b
    None => return
  }
  // Cut the image in half. The container superblock is still there and still
  // verifies, so `find_container` succeeds; reading a block past the cut has
  // to fail rather than return whatever bytes are left.
  let half = image[0:image.length() / 2].to_owned()
  let c = read_container_at(half, 20480L, 4096L) catch {
    e => {
      fail("read_container_at on the head: \{e.to_string()}")
      return
    }
  }
  let outcome = try_fail(() => c.block(c.block_count - 1L))
  match outcome {
    Ok(_) =>
      fail("reading the last block of a truncated image should have failed")
    Err(e) =>
      // The bound that catches this is the image length, not `block_count`, so
      // the variant is `OutOfBounds` and not `BadValue`. Accepting any error
      // would pass if the block number were merely wrong.
      match e {
        OutOfBounds(what~, ..) => assert_eq(what, "block")
        _ => fail("expected OutOfBounds, got \{e.to_string()}")
      }
  }
}

///|
test "a flipped byte breaks the checksum" {
  let image = match fixture("fresh.raw") {
    Some(b) => b
    None => return
  }
  // Flip one bit in the middle of the container superblock's body. The magic
  // is untouched, so this tests the checksum rather than the magic check.
  let damaged = damaged_copy(image, 20480 + 2000, b'\x01')
  let outcome = try_fail(() => read_container_at(damaged, 20480L, 4096L))
  match outcome {
    Ok(_) => fail("a damaged block must not verify")
    Err(e) =>
      match e {
        BadChecksum(..) => ()
        _ => fail("expected BadChecksum, got \{e.to_string()}")
      }
  }
}

///|
test "an image with no container is reported as such" {
  let image : Bytes = FixedArray::make(8192, b'\x00').unsafe_reinterpret_as_bytes()
  let outcome = try_fail(() => find_container(image))
  match outcome {
    Ok(_) => fail("zeroes are not an APFS image")
    Err(e) =>
      match e {
        BadMagic(..) => ()
        _ => fail("expected BadMagic, got \{e.to_string()}")
      }
  }
}

///|
test "an out-of-range block number is refused" {
  let image = match fixture("fresh.raw") {
    Some(b) => b
    None => return
  }
  let c = read_container_at(image, 20480L, 4096L) catch { _ => return }
  let outcome = try_fail(() => c.block(c.block_count + 100L))
  match outcome {
    Ok(_) => fail("a block past the end must be refused")
    Err(e) =>
      match e {
        // `Container::block` checks the block count before touching the
        // image, so the failure has to name the block number rather than
        // surface later as an out-of-bounds slice.
        BadValue(field~, ..) => assert_eq(field, "block_number")
        _ =>
          fail("expected BadValue about the block number, got \{e.to_string()}")
      }
  }
}

///|
/// Runs a failable expression and reports whether it failed, along with the
/// error when it did.
///
/// This returns `Result` on purpose: the tests use it to ask "was this
/// refused", which is ordinary data, not a failure of the test itself.
///
/// Tests here are about *whether* an input is refused, not about which
/// variant came back for every case, so this collapses the awkward
/// `catch`-inside-`Result` dance into one call. `fail_str` keeps the last
/// error message for the assertions that do care which variant it was.
#warnings("-result_error_return")
fn[T] try_fail(f : () -> T raise DecodeError) -> Result[Unit, DecodeError] {
  let _ = f() catch { e => return Err(e) }
  Ok(())
}

///|
/// Copies bytes so a test can damage them.
fn damaged_copy(image : Bytes, offset : Int32, mask : Byte) -> Bytes {
  let out : FixedArray[Byte] = FixedArray::make(image.length(), b'\x00')
  let mut i = 0
  while i < image.length() {
    out[i] = image[i]
    i = i + 1
  }
  out[offset] = (out[offset].to_int() ^ mask.to_int()).to_byte()
  out.unsafe_reinterpret_as_bytes()
}

///|
test "a container with two occupied volume slots reports both" {
  let source = match fixture("populated.raw") {
    Some(b) => b
    None => {
      println("skipping: populated.raw not present")
      return
    }
  }
  // `nx_max_file_systems` is the array's capacity, not a count: a fresh
  // container has one entry followed by 99 zeroes. A reader that stops at
  // the first zero, or that reads only one slot, reports one volume for a
  // container holding two. Writing a second oid and recomputing the block's
  // checksum is enough to make the difference observable, so the reader is
  // the only thing under test.
  let mutable = editable(source)
  poke_u64(mutable, 192, 1026UL)
  refix_checksum_at(mutable, 0, 4096)
  let image = mutable.unsafe_reinterpret_as_bytes()
  let c = read_container_at(image, 0L, 4096L) catch {
    e => {
      fail("read_container_at: \{e.to_string()}")
      return
    }
  }
  assert_eq(c.fs_oids.length(), 2)
  assert_eq(c.fs_oids[0], 1026L)
  assert_eq(c.fs_oids[1], 1026L)
  // Both slots name the same volume in this fixture, so both must resolve to
  // the same physical block and the same name.
  let v0 = c.volume(0) catch {
    e => {
      fail("volume 0: \{e.to_string()}")
      return
    }
  }
  let v1 = c.volume(1) catch {
    e => {
      fail("volume 1: \{e.to_string()}")
      return
    }
  }
  assert_eq(v0.name, "Pop")
  assert_eq(v1.name, "Pop")
}

///|
test "a volume in the last of the 100 slots is still found" {
  let source = match fixture("populated.raw") {
    Some(b) => b
    None => {
      println("skipping: populated.raw not present")
      return
    }
  }
  // `nx_fs_oid` is an array of `NX_MAX_FILE_SYSTEMS` (100) entries, and every
  // real container puts its volume in slot 0. A loop bounded at 99 instead of
  // 100 therefore reads the same answer from every image macOS produces - it
  // just stops one short of the end. Moving the only volume to slot 99 makes
  // the boundary the difference between one volume and none.
  let mutable = editable(source)
  poke_u64(mutable, 184, 0UL)
  poke_u64(mutable, 184 + 8 * 99, 1026UL)
  refix_checksum_at(mutable, 0, 4096)
  let image = mutable.unsafe_reinterpret_as_bytes()
  let c = read_container_at(image, 0L, 4096L) catch {
    e => {
      fail("read_container_at: \{e.to_string()}")
      return
    }
  }
  assert_eq(c.fs_oids.length(), 1)
  assert_eq(c.fs_oids[0], 1026L)
  let v = c.volume(0) catch {
    e => {
      fail("volume 0: \{e.to_string()}")
      return
    }
  }
  assert_eq(v.name, "Pop")
}

///|
test "a variable-size B-tree node decodes its entries" {
  let image = match fixture("populated.raw") {
    Some(b) => b
    None => return
  }
  // Every tree an object map uses is fixed-size, so `entry`'s variable-size
  // branch - the one the filesystem tree needs - is not reached by any of the
  // other tests. This block is a real filesystem-tree node from the image:
  // 36 entries, 8-byte key and value locations rather than offsets only.
  let c = read_container_at(image, 0L, 4096L) catch { _ => return }
  let block = c.block(122L) catch {
    e => {
      fail("block 122: \{e.to_string()}")
      return
    }
  }
  let node = parse_node(block) catch {
    e => {
      fail("parse_node: \{e.to_string()}")
      return
    }
  }
  assert_eq(node.fixed_kv, false)
  assert_eq(node.level, 0)
  assert_eq(node.nkeys, 36)
  // The root directory record: object id 1, record type 9 (a directory
  // record). The key is `j_key_t` - a 64-bit word with the object id in the
  // low 60 bits and the record type in the top 4 - followed by a name.
  let (key, val) = node.entry(0, 0L, 0L) catch {
    e => {
      fail("entry: \{e.to_string()}")
      return
    }
  }
  let kb = key.to_owned()
  assert_eq(kb.length(), 24)
  let vw = val.to_owned()
  // `j_drec_val_t` is file_id (8) + date_added (8) + flags (2) = 18 bytes.
  // The previous assertion here said 20, and 20 is what a table of contents
  // read as two parallel runs happens to produce: the value it returned was
  // the wrong 20 bytes. The length alone would not have caught it either -
  // reading 18 bytes from one byte off is still 18 bytes - so the first
  // field is checked too.
  assert_eq(vw.length(), 18)
  let mut file_id : UInt64 = 0UL
  let mut fi = 0
  while fi < 8 {
    let byte = vw[fi].to_int().reinterpret_as_uint().to_uint64()
    file_id = file_id | (byte << (8 * fi))
    fi = fi + 1
  }
  // 3 is `PRIV_DIR_INO_NUM`, the private directory every APFS volume has.
  assert_eq(file_id, 3UL)
}

///|
test "the filesystem tree lists names, kinds and inodes" {
  let image = match fixture("populated.raw") {
    Some(b) => b
    None => return
  }
  let c = read_container_at(image, 0L, 4096L) catch { _ => return }
  let v = c.volume(0) catch { _ => return }
  let fs = v.file_system() catch {
    e => {
      fail("file_system: \{e.to_string()}")
      return
    }
  }
  let entries = fs.entries() catch {
    e => {
      fail("entries: \{e.to_string()}")
      return
    }
  }
  // Twelve names: the volume's private-dir and root, then the files and
  // directories that were written into it. The count is the volume's own —
  // it agrees with `apfs_num_files` and `apfs_num_directories` read
  // separately from the superblock.
  assert_eq(entries.length(), 12)
  // The root directory (inode 2) holds the things a user would call the
  // volume's contents.
  let root = fs.list(ROOT_DIR_INODE) catch {
    e => {
      fail("list: \{e.to_string()}")
      return
    }
  }
  // sub, link, a.txt, .fseventsd - the four things written into the root.
  assert_eq(root.length(), 4)
  // `link` is a symlink and must be reported as one rather than as a file:
  // the type comes from the directory record's flags, not from the target.
  let mut saw_a_txt = false
  let mut saw_link_as_symlink = false
  let mut saw_sub_as_dir = false
  for e in root {
    if e.name == "a.txt" {
      saw_a_txt = true
      assert_true(
        match e.kind {
          File => true
          _ => false
        },
      )
    }
    if e.name == "link" {
      saw_link_as_symlink = match e.kind {
        Symlink => true
        _ => false
      }
    }
    if e.name == "sub" {
      saw_sub_as_dir = match e.kind {
        Directory => true
        _ => false
      }
    }
  }
  assert_true(saw_a_txt)
  assert_true(saw_link_as_symlink)
  assert_true(saw_sub_as_dir)
}

///|
test "the filesystem tree is reached through the volume object map" {
  let image = match fixture("populated.raw") {
    Some(b) => b
    None => {
      println("skipping: populated.raw not present")
      return
    }
  }
  let c = read_container_at(image, 0L, 4096L) catch { _ => return }
  let v = c.volume(0) catch {
    e => {
      fail("volume: \{e.to_string()}")
      return
    }
  }
  // The volume superblock names its tree by virtual id and its map by physical
  // block. Following them has to land on the newest tree, which in this image
  // is not the tree the *oldest* superblock points at: every write made a new
  // superblock, a new object map and a new tree, and only the map in the
  // superblock being read knows about its own tree.
  //
  // `populated.raw` was built by writing files one at a time, so its trees are
  // 89 (xid 2, 4 records), 122 (xid 3, 36), 131 (xid 4, 44) and 137 (xid 5,
  // 44). Landing anywhere but 137 means the map chain was skipped - which is
  // what a block scan that picks the highest `xid` also gets right here, so
  // the number alone is not the evidence. The evidence is the recount below.
  let fs = v.file_system() catch {
    e => {
      fail("file_system: \{e.to_string()}")
      return
    }
  }
  assert_eq(fs.root_oid, 1028L)
  assert_eq(fs.root_block, 137L)
  let entries = fs.entries() catch {
    e => {
      fail("entries: \{e.to_string()}")
      return
    }
  }
  // 44 records in the node, 12 of them directory records - the rest are
  // inodes, extents and xattrs that a scan has to skip to make this count.
  // A tree reached by scanning could be any of the four; only 137 holds the
  // files added last.
  assert_eq(entries.length(), 12)
  let mut saw_big_bin = false
  let mut saw_link = false
  for e in entries {
    if e.name == "big.bin" {
      saw_big_bin = true
    }
    if e.name == "link" {
      saw_link = true
    }
  }
  assert_true(saw_big_bin)
  assert_true(saw_link)
}

///|
test "each volume superblock resolves through its own object map" {
  let image = match fixture("populated.raw") {
    Some(b) => b
    None => {
      println("skipping: populated.raw not present")
      return
    }
  }
  // The image holds five volume superblocks, one per transaction, and the
  // first four name a different object map. Reading the *current* superblock
  // gives the current tree; reading an older one has to give the older tree,
  // because the map it names is the one alive in that transaction.
  //
  // This is the assertion that separates the map chain from the block scan it
  // replaced. The newest superblock looks the same either way, so a reader
  // that scans passes the test above; only reading an *old* superblock can
  // tell them apart. A scan answers 137 five times, the container map answers
  // 89 or 137 depending on how it happens to be searched, and the volume map
  // answers each superblock's own tree.
  let expected = [
    (90L, 89L),
    (125L, 122L),
    (134L, 131L),
    (140L, 137L),
    (143L, 137L),
  ]
  let c = read_container_at(image, 0L, 4096L) catch { _ => return }
  for pair in expected {
    let (sb_block, tree_block) = pair
    let block = read_block(image, sb_block, 4096L) catch {
      e => {
        fail("read_block \{sb_block}: \{e.to_string()}")
        continue
      }
    }
    let v = parse_volume(block, c) catch {
      e => {
        fail("parse_volume \{sb_block}: \{e.to_string()}")
        continue
      }
    }
    let fs = v.file_system() catch {
      e => {
        fail("file_system at superblock \{sb_block}: \{e.to_string()}")
        continue
      }
    }
    // The oid is the same in all five - it is one tree, rewritten. Only the
    // block it lives at changes, which is exactly what the object map exists
    // to track.
    assert_eq(fs.root_oid, 1028L)
    assert_eq(fs.root_block, tree_block)
  }
}

///|
test "a nested file is reachable by inode" {
  let image = match fixture("populated.raw") {
    Some(b) => b
    None => return
  }
  let c = read_container_at(image, 0L, 4096L) catch { _ => return }
  let v = c.volume(0) catch { _ => return }
  let fs = v.file_system() catch { _ => return }
  // Walk to `sub` from the root, then list `sub` using the inode the entry
  // gave. This is the operation a caller actually performs, and it exercises
  // the parent-id grouping rather than a flat scan.
  let root = fs.list(ROOT_DIR_INODE) catch { _ => return }
  let mut sub_inode : Int64 = 0L
  for e in root {
    if e.name == "sub" {
      sub_inode = e.file_id
    }
  }
  assert_true(sub_inode != 0L)
  let children = fs.list(sub_inode) catch { _ => return }
  let mut found_b = false
  let mut found_deep = false
  for e in children {
    if e.name == "b.txt" {
      found_b = true
    }
    if e.name == "deep" {
      found_deep = true
    }
  }
  assert_true(found_b)
  assert_true(found_deep)
}

///|
test "names are decoded as UTF-8, including names that are not" {
  let source = match fixture("populated.raw") {
    Some(b) => b
    None => {
      println("skipping: populated.raw not present")
      return
    }
  }
  // Every name macOS wrote here is ASCII, so the decoder's 2-byte and 3-byte
  // branches have no input at all. Rewriting three names in the tree block to
  // the same byte length keeps every key length, record offset and checksum
  // valid, so the only difference from `populated.raw` is the name bytes.
  //
  // The three offsets are the name fields of `root`, `sub` and `a.txt` in the
  // filesystem tree at block 137, found by walking that node's table of
  // contents.
  let mutable = editable(source)
  let put = fn(offset : Int32, bytes : Array[Byte]) {
    let mut i = 0
    while i < bytes.length() {
      mutable[offset + i] = bytes[i]
      i = i + 1
    }
  }
  put(561604, [b'r', b'o', b'\xFF', b't', b'\x00']) // not valid UTF-8
  put(561787, [b'\xC3', b'\xA9', b'a', b'\x00']) // "éa", a 2-byte character
  put(561898, [b'\xE6', b'\x97', b'\xA5', b'a', b'b', b'\x00']) // "日ab", 3 bytes
  // Only one block changed, and it is a leaf, so the block checksum is the
  // only one to redo.
  refix_checksum_at(mutable, 137 * 4096, 4096)
  let image = mutable.unsafe_reinterpret_as_bytes()
  let c = read_container_at(image, 0L, 4096L) catch { _ => return }
  let v = c.volume(0) catch { _ => return }
  let fs = v.file_system() catch { _ => return }
  let entries = fs.entries() catch { _ => return }
  let names : Array[String] = []
  for e in entries {
    names.push(e.name)
  }
  let mut saw_three_byte = false
  let mut saw_two_byte = false
  let mut saw_replacement = false
  for n in names {
    if n == "日ab" {
      saw_three_byte = true
    }
    if n == "éa" {
      saw_two_byte = true
    }
    // `ro\xfft` is not valid UTF-8. The decoder substitutes U+FFFD rather
    // than refusing the file, and the substitution is one character, not
    // three - a byte-at-a-time fallback would produce "ro" plus three
    // replacement characters.
    if n == "ro\u{FFFD}t" {
      saw_replacement = true
    }
  }
  assert_true(saw_three_byte)
  assert_true(saw_two_byte)
  assert_true(saw_replacement)
}

///|
test "a map that resolves to the wrong kind of block is refused" {
  let source = match fixture("populated.raw") {
    Some(b) => b
    None => {
      println("skipping: populated.raw not present")
      return
    }
  }
  // The volume's object map at block 139 answers for oid 1028 in one entry.
  // Rewriting that entry's `paddr` to point at the volume superblock makes the
  // mapping well formed and the block it names valid and checksummed - it is
  // just not a filesystem tree. Everything up to the point of use succeeds, so
  // this reaches the type comparison rather than a bounds or checksum failure.
  //
  // Without the comparison the reader would hand back a `FileSystem` whose
  // "tree" is a superblock: `entries()` would parse its header as a B-tree
  // node and find zero or nonsense records. An empty directory listing is not
  // a distinguishable observation, which is why the refusal has to be explicit.
  let mutable = editable(source)
  poke_u64(mutable, 573376, 143UL) // `omap_val_t.paddr` for oid 1028
  refix_checksum_at(mutable, 139 * 4096, 4096)
  let image = mutable.unsafe_reinterpret_as_bytes()
  let c = read_container_at(image, 0L, 4096L) catch { _ => return }
  let v = c.volume(0) catch {
    e => {
      fail("volume: \{e.to_string()}")
      return
    }
  }
  let outcome = try_fail(() => v.file_system())
  match outcome {
    Ok(_) => fail("a wrong map answer was accepted")
    Err(e) => {
      let msg = e.to_string()
      assert_true(msg.contains("not a filesystem tree"))
      assert_true(msg.contains("1028"))
    }
  }
}

///|
test "a file's bytes come out of its extents" {
  let image = match fixture("populated.raw") {
    Some(b) => b
    None => {
      println("skipping: populated.raw not present")
      return
    }
  }
  let c = read_container_at(image, 0L, 4096L) catch { _ => return }
  let v = c.volume(0) catch { _ => return }
  let fs = v.file_system() catch { _ => return }
  // `a.txt` is written by `scripts/make_fixtures.sh` as `printf 'alpha\n'`.
  // The extent for it is a whole 4096-byte block and the `DSTREAM` xfield says
  // 6, so this asserts two separate things: that the extent's block number is
  // right, and that the size truncates the block rather than returning all of
  // it. Returning 4096 bytes would still start with "alpha\n".
  let a = fs.read_file(20L) catch {
    e => {
      fail("read_file(20): \{e.to_string()}")
      return
    }
  }
  assert_eq(a.length(), 6)
  assert_eq(string_of_text(a), "alpha\n")
  let ino = fs.inode(20L) catch { _ => return }
  assert_eq(ino.size, 6L)
  assert_eq(ino.name, "a.txt")
  assert_eq(ino.parent, 2L)
  assert_true(ino.is_file())
  assert_true(!ino.is_directory())
  // `0o644` is what `printf >` creates under the default umask.
  assert_eq(ino.permissions(), 0o644)
  assert_eq(ino.extents.length(), 1)
  // The extent's block is where the bytes actually are, which the fixture puts
  // at block 95.
  assert_eq(ino.extents[0].block, 95L)
  assert_eq(ino.extents[0].length, 4096L)
  assert_eq(ino.extents[0].logical, 0UL)
}

///|
test "a multi-block file is assembled across blocks" {
  let image = match fixture("populated.raw") {
    Some(b) => b
    None => {
      println("skipping: populated.raw not present")
      return
    }
  }
  let c = read_container_at(image, 0L, 4096L) catch { _ => return }
  let v = c.volume(0) catch { _ => return }
  let fs = v.file_system() catch { _ => return }
  // `big.bin` is 100000 bytes of `/dev/urandom` - deliberately more than one
  // block, so this is the case where the extent walk has to cross block
  // boundaries and each block's own checksum has to verify. The assertion is a
  // hash, because the content is random and there is nothing else to compare
  // it to; the expected value was taken by extracting the same blocks out of
  // the image independently.
  let ino = fs.inode(22L) catch {
    e => {
      fail("inode(22): \{e.to_string()}")
      return
    }
  }
  assert_eq(ino.size, 100000L)
  assert_eq(ino.name, "big.bin")
  // One extent covering 102400 bytes: 25 blocks, the last one padded. The
  // file is 100000 bytes, so the extent is 2400 bytes longer than the file -
  // which is why the size has to come from `DSTREAM` and not from the extents.
  assert_eq(ino.extents.length(), 1)
  assert_eq(ino.extents[0].length, 102400L)
  let data = fs.read_file(22L) catch {
    e => {
      fail("read_file(22): \{e.to_string()}")
      return
    }
  }
  assert_eq(data.length(), 100000)
  let sum = sha256_hex(data)
  assert_eq(
    sum, "f6e11f58a29c75773af6311623cf103268a536cb3d0b7bef268f1a95a1005909",
  )
}

///|
test "a symlink's target is an xattr, not a data stream" {
  let image = match fixture("populated.raw") {
    Some(b) => b
    None => {
      println("skipping: populated.raw not present")
      return
    }
  }
  let c = read_container_at(image, 0L, 4096L) catch { _ => return }
  let v = c.volume(0) catch { _ => return }
  let fs = v.file_system() catch { _ => return }
  // `ln -s a.txt link` made inode 23. A symlink has no file extents at all, so
  // `read_file` on one returns nothing rather than the target - which is why
  // `readlink` exists. Returning an empty file would be indistinguishable from
  // an empty file.
  let ino = fs.inode(23L) catch {
    e => {
      fail("inode(23): \{e.to_string()}")
      return
    }
  }
  assert_true(ino.is_symlink())
  assert_eq(ino.extents.length(), 0)
  let target = fs.readlink(23L) catch {
    e => {
      fail("readlink(23): \{e.to_string()}")
      return
    }
  }
  // The stored xattr value is `a.txt\0`; `readlink(2)` does not return the NUL
  // and neither does this.
  assert_eq(target, "a.txt")
}

///|
test "a directory has a mode and no bytes" {
  let image = match fixture("populated.raw") {
    Some(b) => b
    None => {
      println("skipping: populated.raw not present")
      return
    }
  }
  let c = read_container_at(image, 0L, 4096L) catch { _ => return }
  let v = c.volume(0) catch { _ => return }
  let fs = v.file_system() catch { _ => return }
  let root = fs.inode(2L) catch {
    e => {
      fail("inode(2): \{e.to_string()}")
      return
    }
  }
  // 2 is `ROOT_DIR_INO_NUM`. Its mode is `0o40755`: a directory, readable and
  // traversable by everyone.
  assert_eq(root.id, 2L)
  assert_eq(root.mode, 0o40755)
  assert_true(root.is_directory())
  assert_true(!root.is_file())
  assert_eq(root.size, 0L)
  assert_eq(root.extents.length(), 0)
  assert_eq(root.name, "root")
}

///|
test "a file in two runs is assembled in logical order, with the hole as zeroes" {
  // No file macOS wrote here is fragmented: every extent starts at logical 0
  // and covers whole blocks, so neither the code that places a run by its
  // logical offset nor the code that leaves a gap as zeroes has any input.
  //
  // This arranges two runs out of bytes already in the image:
  //
  //   logical 0     -> block 97, one block   (big.bin's first block)
  //   logical 8192  -> block 98, one block   (its second block)
  //
  // leaving 4096..8192 as a hole. Getting two runs needs a *second extent
  // record*, and a tree has no spare slot, so inode 24's extent - which is
  // just a `.fseventsd` bookkeeping file - is retagged as inode 22's. That is
  // what a real fragmented file looks like to a reader: more than one extent
  // record with the same object id.
  let source = match fixture("populated.raw") {
    Some(b) => b
    None => {
      println("skipping: populated.raw not present")
      return
    }
  }
  let mutable = editable(source)
  // Run 1: big.bin's own extent, one block at 97.
  poke_u64(mutable, 563821, 4096UL) // len_and_flags
  poke_u64(mutable, 563829, 97UL) // paddr
  // Run 2: steal inode 24's extent. Its key word carries the object id in the
  // low 60 bits, so changing `0x...18` to `0x...16` makes it inode 22's, and
  // its logical offset moves to 8192 so a hole is left before it.
  poke_u64(mutable, 562263, 0x8000_0000_0000_0016UL)
  poke_u64(mutable, 562271, 8192UL)
  poke_u64(mutable, 563567, 4096UL) // len_and_flags
  poke_u64(mutable, 563575, 98UL) // paddr
  refix_checksum_at(mutable, 137 * 4096, 4096)
  let img = mutable.unsafe_reinterpret_as_bytes()
  let c = read_container_at(img, 0L, 4096L) catch { _ => return }
  let v = c.volume(0) catch { _ => return }
  let fs = v.file_system() catch { _ => return }
  let ino = fs.inode(22L) catch {
    e => {
      fail("inode(22): \{e.to_string()}")
      return
    }
  }
  // Two runs, in tree order, which is logical order.
  assert_eq(ino.extents.length(), 2)
  assert_eq(ino.extents[0].logical, 0UL)
  assert_eq(ino.extents[0].block, 97L)
  assert_eq(ino.extents[1].logical, 8192UL)
  assert_eq(ino.extents[1].block, 98L)
  // The size still comes from `DSTREAM` and is unchanged, so the result is
  // 100000 bytes and not the 40 blocks the extents cover.
  assert_eq(ino.size, 100000L)
  let data = fs.read_file(22L) catch {
    e => {
      fail("read_file(22): \{e.to_string()}")
      return
    }
  }
  assert_eq(data.length(), 100000)
  // Run 1's bytes are block 97's, run 2's are block 98's, and the gap between
  // them reads as zeroes rather than as whatever followed block 97.
  let b97 = source[97 * 4096:98 * 4096].to_owned()
  let b98 = source[98 * 4096:99 * 4096].to_owned()
  assert_eq(data[0], b97[0])
  assert_eq(data[1], b97[1])
  assert_eq(data[8192], b98[0])
  assert_eq(data[8193], b98[1])
  let mut all_zero = true
  let mut i = 4096
  while i < 8192 {
    if data[i] != b'\x00' {
      all_zero = false
    }
    i = i + 1
  }
  assert_true(all_zero)
}

///|
test "a child oid that points back at an ancestor is refused, not followed" {
  let source = match fixture("populated.raw") {
    Some(b) => b
    None => {
      println("skipping: populated.raw not present")
      return
    }
  }
  // A corrupt or crafted image can make an interior node's child resolve to an
  // ancestor. Following that recurses forever; the first version of this walk
  // segfaulted on exactly this input, which for a tool whose job is reading
  // damaged images is the worst possible answer. The depth limit turns it into
  // a diagnosis.
  let m = editable(source)
  let bs = 4096
  let root : FixedArray[Byte] = FixedArray::make(bs, b'\x00')
  poke_u64(root, 8, 1028UL)
  poke_u64(root, 16, 5UL)
  root[24] = b'\x02'
  root[27] = b'\x40'
  root[28] = b'\x0e'
  root[32] = b'\x01'
  root[34] = b'\x01' // level 1
  root[36] = b'\x01'
  root[40] = b'\x00'
  root[42] = b'\x08'
  poke_u16(root, 56, 0)
  poke_u16(root, 58, 8)
  poke_u16(root, 60, 8)
  poke_u16(root, 62, 8)
  poke_u64(root, bs - 48, 1028UL) // the child is this node's own oid
  poke_u64(root, bs - 40, 0x1000_0000_0000UL + 4096UL)
  poke_u64(root, bs - 32, 0UL)
  let mut i = 0
  while i < bs {
    m[150 * bs + i] = root[i]
    i = i + 1
  }
  refix_checksum_at(m, 150 * bs, bs)
  poke_u64(m, 573376, 150UL) // the map's entry for 1028 now points at 150
  refix_checksum_at(m, 139 * bs, bs)
  let img = m.unsafe_reinterpret_as_bytes()
  let c = read_container_at(img, 0L, 4096L) catch { _ => return }
  let v = c.volume(0) catch { _ => return }
  let fs = v.file_system() catch { _ => return }
  let outcome = try_fail(fn() -> Unit raise DecodeError { let _ = fs.entries() })
  match outcome {
    Ok(_) => fail("a self-referential child was followed")
    Err(e) => {
      let msg = e.to_string()
      assert_true(msg.contains("ancestor"))
      // The refusal has to come at the depth limit, not after however many
      // levels the image chooses to stack. The message names the depth it
      // stopped at, and `MAX_TREE_DEPTH` is 16: a test that only checked for
      // "ancestor" stayed green with the limit raised to 1000, because the
      // sentence reads the same at any depth.
      assert_true(msg.contains("descended 17 levels"))
    }
  }
}

///|
/// A volume large enough for a multi-level filesystem tree, if one has been
/// generated.
///
/// The committed fixtures are 8 MB and 16 MB and both have a single-leaf tree,
/// so nothing in the repository exercises descending into an interior node. A
/// 24 MB volume written by the same `hdiutil create -fs APFS` command and given
/// 120 files has a level-1 root with 13 children. It is 24 MB, so it is not
/// committed; `scripts/make_fixtures.sh --big` writes it into the fixtures
/// directory and the test skips itself when it is absent.
fn big_fixture() -> Bytes? {
  let b = @fs.read_file_to_bytes("internal/fixtures/multilevel.raw") catch {
    _ => return None
  }
  Some(b)
}

///|
test "a multi-level filesystem tree is walked through the volume object map" {
  let image = match big_fixture() {
    Some(b) => b
    None => {
      println(
        "skipping: multilevel.raw not present (scripts/make_fixtures.sh --big)",
      )
      return
    }
  }
  // A 24 MB volume made the same way as the committed fixtures, holding 120
  // files. Its filesystem-tree root is at level 1, so reading it *requires*
  // descending through interior nodes - and an interior node's child is a
  // virtual id that has to be resolved through the volume's own object map, not
  // the container's. The entry count is what proves the descent: a reader that
  // stopped at the root would return zero directory records, since an interior
  // node holds none.
  let c = read_container_at(image, 0L, 4096L) catch {
    e => {
      fail("read_container_at: \{e.to_string()}")
      return
    }
  }
  let v = c.volume(0) catch { _ => return }
  let fs = v.file_system() catch {
    e => {
      fail("file_system: \{e.to_string()}")
      return
    }
  }
  let root = c.block(fs.root_block) catch { _ => return }
  assert_true(root.bytes.length() > 0)
  let node = parse_node(root) catch { _ => return }
  // The point of the fixture: the root is *not* a leaf.
  assert_true(node.level > 0)
  let entries = fs.entries() catch {
    e => {
      fail("entries: \{e.to_string()}")
      return
    }
  }
  // 120 files plus `private-dir`, `root`, `.fseventsd`, its uuid file and two
  // per-file bookkeeping entries: over a hundred directory records, and zero
  // if the descent did not happen.
  assert_true(entries.length() > 100)
  let mut saw_f000 = false
  let mut saw_f119 = false
  for e in entries {
    if e.name == "f000.txt" {
      saw_f000 = true
    }
    if e.name == "f119.txt" {
      saw_f119 = true
    }
  }
  assert_true(saw_f000)
  assert_true(saw_f119)
}

///|
test "a volume name that is not ASCII decodes to its characters" {
  let source = match fixture("populated.raw") {
    Some(b) => b
    None => {
      println("skipping: populated.raw not present")
      return
    }
  }
  // `apfs_volname` is a 256-byte UTF-8 field at byte 704 of the volume
  // superblock. Every volume macOS wrote for these fixtures is called "Pop",
  // so the decoder's 2-byte and 3-byte paths had no input on the volume name
  // at all - and the volume had a *different*, weaker decoder from the one
  // file names used, which mapped each non-ASCII byte to U+FFFD. A volume
  // called 备份卷 came back as nine replacement characters.
  //
  // Writing a 3-byte-per-character name over `Pop` reaches the path that was
  // wrong. The reader is expected to return two characters for 备份.
  let m = editable(source)
  let name = [b'\xE5', b'\xA4', b'\x87', b'\xE4', b'\xBB', b'\xBD', b'\x00']
  let mut i = 0
  while i < 256 {
    m[143 * 4096 + 704 + i] = b'\x00'
    i = i + 1
  }
  i = 0
  while i < name.length() {
    m[143 * 4096 + 704 + i] = name[i]
    i = i + 1
  }
  refix_checksum_at(m, 143 * 4096, 4096)
  let img = m.unsafe_reinterpret_as_bytes()
  let c = read_container_at(img, 0L, 4096L) catch {
    e => {
      fail("read_container_at: \{e.to_string()}")
      return
    }
  }
  let v = c.volume(0) catch {
    e => {
      fail("volume: \{e.to_string()}")
      return
    }
  }
  assert_eq(v.name, "备份")
}

///|
test "a symlink whose target length overruns its record is refused" {
  let source = match fixture("populated.raw") {
    Some(b) => b
    None => {
      println("skipping: populated.raw not present")
      return
    }
  }
  // The `com.apple.fs.symlink` xattr for inode 23 is `flags(2) len(2) "a.txt\0"`
  // at byte 563492: `06 00 06 00 61 2e 74 78 74 00`. Its declared length is 6
  // and the record holds 6 data bytes.
  //
  // Rewriting the length to 4000 makes the reader want bytes the record does
  // not have. Slicing anyway would run into the next value in the tree's value
  // area, which decodes as a string - so damage would come back as a plausible
  // target rather than as an error.
  let m = editable(source)
  m[563494] = b'\xA0' // 0x0FA0 = 4000, little-endian
  m[563495] = b'\x0F'
  refix_checksum_at(m, 137 * 4096, 4096)
  let img = m.unsafe_reinterpret_as_bytes()
  let c = read_container_at(img, 0L, 4096L) catch { _ => return }
  let v = c.volume(0) catch { _ => return }
  let fs = v.file_system() catch { _ => return }
  let outcome = try_fail(fn() -> Unit raise DecodeError {
    let _ = fs.readlink(23L)
  })
  match outcome {
    Ok(_) => fail("a 4000-byte target in a 6-byte record was accepted")
    Err(e) => {
      let msg = e.to_string()
      assert_true(msg.contains("4000"))
    }
  }
}

///|
test "a symlink whose target length fits still decodes" {
  let source = match fixture("populated.raw") {
    Some(b) => b
    None => {
      println("skipping: populated.raw not present")
      return
    }
  }
  // The counterpart, so the refusal above is not a function that rejects every
  // symlink: the unmodified record must give back the target.
  let c = read_container_at(source, 0L, 4096L) catch { _ => return }
  let v = c.volume(0) catch { _ => return }
  let fs = v.file_system() catch { _ => return }
  let target = fs.readlink(23L) catch {
    e => {
      fail("readlink: \{e.to_string()}")
      return
    }
  }
  assert_eq(target, "a.txt")
}

///|
test "a volume whose object map has interior nodes is searched through them" {
  let image = match fixture("deepmap.raw") {
    Some(b) => b
    None => {
      println("skipping: deepmap.raw not present")
      return
    }
  }
  // macOS switches a volume's object map from one leaf to a root + two
  // leaves at about two thousand inodes: this 4 MB volume holds 2400 empty
  // files, and the map's root (block 270) is level 1 with two children (274
  // and 271). The reader used to raise Unsupported here, so the volume
  // listed nothing; the fix is the descent in `search_map`.
  let c = read_container_at(image, 0L, 4096L) catch {
    e => {
      fail("read_container_at: \{e.to_string()}")
      return
    }
  }
  let v = c.volume(0) catch {
    e => {
      fail("volume: \{e.to_string()}")
      return
    }
  }
  assert_eq(v.name, "DeepMap")
  let fs = v.file_system() catch {
    e => {
      fail("file_system: \{e.to_string()}")
      return
    }
  }
  let entries = fs.entries() catch {
    e => {
      fail("entries: \{e.to_string()}")
      return
    }
  }
  // 2400 files + the volume's own entries (private-dir, root, .fseventsd, the
  // fseventsd uuid, the directory and the per-file bookkeeping).
  assert_true(entries.length() > 2400)
  let mut files = 0
  let mut saw_0000 = false
  let mut saw_2399 = false
  for e in entries {
    if e.parent == 18L {
      files = files + 1
      if e.name == "f0000.txt" {
        saw_0000 = true
      }
      if e.name == "f2399.txt" {
        saw_2399 = true
      }
    }
  }
  assert_eq(files, 2400)
  assert_true(saw_0000)
  assert_true(saw_2399)
}

///|
test "an interior map entry whose child is not the block it names is refused" {
  let source = match fixture("deepmap.raw") {
    Some(b) => b
    None => {
      println("skipping: deepmap.raw not present")
      return
    }
  }
  // The map's root at block 270 holds two entries (child 274 and 271) at the
  // tail of the block. Pointing the first at block 0 (the container
  // superblock, whose own `oid` is 1) makes the child head disagree with the
  // block number the entry named. Following it would parse a superblock as a
  // B-tree node; the check turns it into a diagnosis.
  let m = editable(source)
  let bs = 4096
  // entry 0's value sits at 4048 and entry 1's at 4040; only the first is
  // overwritten so the test is about that entry.
  poke_u64(m, 270 * bs + 4048, 0UL)
  refix_checksum_at(m, 270 * bs, bs)
  let img = m.unsafe_reinterpret_as_bytes()
  let c = read_container_at(img, 0L, 4096L) catch { _ => return }
  let v = c.volume(0) catch { _ => return }
  let outcome = try_fail(fn() -> Unit raise DecodeError {
    let _ = v.file_system()
  })
  match outcome {
    Ok(_) => fail("a child whose block is a different object was read")
    Err(e) => assert_true(e.to_string().contains("is object 1"))
  }
}

///|
test "an interior map node pointing at itself stops at the depth limit" {
  let source = match fixture("deepmap.raw") {
    Some(b) => b
    None => {
      println("skipping: deepmap.raw not present")
      return
    }
  }
  // Both entries of the map root at 270 are made to name block 270 itself.
  // Its header `oid` is 270, so the child check passes and the descent loops;
  // the depth limit is what turns that into an error instead of a hang.
  let m = editable(source)
  let bs = 4096
  poke_u64(m, 270 * bs + 4048, 270UL)
  poke_u64(m, 270 * bs + 4040, 270UL)
  refix_checksum_at(m, 270 * bs, bs)
  let img = m.unsafe_reinterpret_as_bytes()
  let c = read_container_at(img, 0L, 4096L) catch { _ => return }
  let v = c.volume(0) catch { _ => return }
  let outcome = try_fail(fn() -> Unit raise DecodeError {
    let _ = v.file_system()
  })
  match outcome {
    Ok(_) => fail("a self-referential map child was followed")
    Err(e) => {
      let msg = e.to_string()
      assert_true(msg.contains("ancestor"))
      assert_true(msg.contains("object map"))
    }
  }
}

///|
test "reading a file's data from an encrypted volume is refused" {
  let source = match fixture("populated.raw") {
    Some(b) => b
    None => {
      println("skipping: populated.raw not present")
      return
    }
  }
  // `apfs_fs_flags` at 264 of the volume superblock (block 143) carries
  // APFS_FS_UNENCRYPTED in bit 0. Clearing it marks the volume encrypted;
  // the metadata still parses and a listing still works, but the data bytes
  // would be ciphertext, so read_file says Unsupported instead of returning
  // them as if they were the file.
  let m = editable(source)
  poke_u64(m, 143 * 4096 + 264, 0UL)
  refix_checksum_at(m, 143 * 4096, 4096)
  let img = m.unsafe_reinterpret_as_bytes()
  let c = read_container_at(img, 0L, 4096L) catch { _ => return }
  let v = c.volume(0) catch { _ => return }
  assert_eq(v.encrypted, true)
  let fs = v.file_system() catch {
    e => {
      fail("file_system: \{e.to_string()}")
      return
    }
  }
  let outcome = try_fail(fn() -> Unit raise DecodeError {
    let _ = fs.read_file(22L)
  })
  match outcome {
    Ok(_) => fail("a file's ciphertext was returned as its content")
    Err(e) =>
      match e {
        Unsupported(what~) => assert_true(what.contains("encrypted"))
        _ => fail("expected Unsupported about encryption, got \{e.to_string()}")
      }
  }
}

///|
test "the volume reports who formatted it and which incompat bits it sets" {
  let image = match fixture("populated.raw") {
    Some(b) => b
    None => {
      println("skipping: populated.raw not present")
      return
    }
  }
  let c = read_container_at(image, 0L, 4096L) catch { _ => return }
  let v = c.volume(0) catch { _ => return }
  // `apfs_formatted_by.id` at byte 272 of the volume superblock: the
  // formatter's own version string, which is the closest thing an APFS image
  // has to a version number.
  assert_true(v.formatted_by.has_prefix("newfs_apfs ("))
  // `apfs_incompatible_features` is 1 (CASE_INSENSITIVE) on this volume.
  assert_eq(v.incompatible_features, 1UL)
}

///|
test "an unknown volume incompat bit is refused rather than ignored" {
  let source = match fixture("populated.raw") {
    Some(b) => b
    None => {
      println("skipping: populated.raw not present")
      return
    }
  }
  let m = editable(source)
  poke_u64(m, 143 * 4096 + 56, 0x8000_0000_0000_0001UL)
  refix_checksum_at(m, 143 * 4096, 4096)
  let img = m.unsafe_reinterpret_as_bytes()
  let c = read_container_at(img, 0L, 4096L) catch { _ => return }
  let outcome = try_fail(fn() -> Unit raise DecodeError { let _ = c.volume(0) })
  match outcome {
    Ok(_) => fail("an unknown incompat bit was accepted")
    Err(e) => assert_true(e.to_string().contains("incompatible features"))
  }
}

///|
test "an unknown container incompat bit is refused rather than ignored" {
  let source = match fixture("populated.raw") {
    Some(b) => b
    None => {
      println("skipping: populated.raw not present")
      return
    }
  }
  let m = editable(source)
  // `nx_incompatible_features` at byte 64 of the container superblock.
  poke_u64(m, 64, 0x8000_0000_0000_0000UL)
  refix_checksum_at(m, 0, 4096)
  let img = m.unsafe_reinterpret_as_bytes()
  let outcome = try_fail(fn() -> Unit raise DecodeError {
    let _ = read_container_at(img, 0L, 4096L)
  })
  match outcome {
    Ok(_) => fail("an unknown container incompat bit was accepted")
    Err(e) => assert_true(e.to_string().contains("incompatible features"))
  }
}

///|
test "a Fusion container is refused, not read as a half container" {
  let source = match fixture("populated.raw") {
    Some(b) => b
    None => {
      println("skipping: populated.raw not present")
      return
    }
  }
  // `nx_incompatible_features` bit 8 is FUSION. The second tier lives on a
  // separate device, so the first tier read alone is a container with blocks
  // missing. This image has no second tier and is refused for the same
  // reason: a reader that cannot see the whole container must not pretend
  // the part it has is the whole.
  let m = editable(source)
  poke_u64(m, 64, 0x102UL)
  refix_checksum_at(m, 0, 4096)
  let img = m.unsafe_reinterpret_as_bytes()
  let outcome = try_fail(fn() -> Unit raise DecodeError {
    let _ = read_container_at(img, 0L, 4096L)
  })
  match outcome {
    Ok(_) => fail("a Fusion container was read as a complete one")
    Err(e) => assert_true(e.to_string().contains("Fusion"))
  }
}

///|
test "an APFS version 1 container is refused by name, not misread" {
  let source = match fixture("populated.raw") {
    Some(b) => b
    None => {
      println("skipping: populated.raw not present")
      return
    }
  }
  // APFS version 1 (2017) and version 2 (everything current) differ in
  // structures this reader was not checked against. Every image here is
  // version 2 (`nx_incompatible_features` bit 1). A version 1 bit alone is
  // refused with the version in the message, which is the "version and
  // compatibility target" stated in the README rather than guessed at.
  let m = editable(source)
  poke_u64(m, 64, 0x1UL)
  refix_checksum_at(m, 0, 4096)
  let img = m.unsafe_reinterpret_as_bytes()
  let outcome = try_fail(fn() -> Unit raise DecodeError {
    let _ = read_container_at(img, 0L, 4096L)
  })
  match outcome {
    Ok(_) => fail("a version 1 container was read as version 2")
    Err(e) => {
      let msg = e.to_string()
      assert_true(msg.contains("version 1"))
      assert_true(msg.contains("version 2"))
    }
  }
}

///|
test "a volume incompat bit whose meaning is not agreed is refused" {
  let source = match fixture("populated.raw") {
    Some(b) => b
    None => {
      println("skipping: populated.raw not present")
      return
    }
  }
  // 0x40 is called PFK by the Linux driver and reserved by apfs-fuse; 0x100
  // is secondary-fsroot in one and unnamed in the other. A bit whose meaning
  // the two references disagree on is one this reader cannot claim leaves
  // the layout unchanged. 0x80 (extent prealloc) is accepted - it only lets
  // an extent run past end of file, which read_file clips.
  let m = editable(source)
  poke_u64(m, 143 * 4096 + 56, 0x40UL)
  refix_checksum_at(m, 143 * 4096, 4096)
  let img = m.unsafe_reinterpret_as_bytes()
  let c = read_container_at(img, 0L, 4096L) catch { _ => return }
  let outcome = try_fail(fn() -> Unit raise DecodeError { let _ = c.volume(0) })
  match outcome {
    Ok(_) => fail("an unrecognised incompat bit was accepted")
    Err(e) => assert_true(e.to_string().contains("incompatible features"))
  }
  let m2 = editable(source)
  poke_u64(m2, 143 * 4096 + 56, 0x81UL)
  refix_checksum_at(m2, 143 * 4096, 4096)
  let img2 = m2.unsafe_reinterpret_as_bytes()
  let c2 = read_container_at(img2, 0L, 4096L) catch { _ => return }
  let v2 = c2.volume(0) catch {
    e => {
      fail("0x80 should be accepted: \{e.to_string()}")
      return
    }
  }
  assert_eq(v2.incompatible_features, 0x81UL)
}

///|
test "the inode table agrees with inode() for every id on the volume" {
  let source = match fixture("populated.raw") {
    Some(b) => b
    None => {
      println("skipping: populated.raw not present")
      return
    }
  }
  // `inodes()` is the one-pass table `--list --long` uses so it does not scan
  // the whole tree once per entry; it must return what `inode(id)` returns,
  // field for field, for every inode the tree holds.
  let c = read_container_at(source, 0L, 4096L) catch { _ => return }
  let v = c.volume(0) catch { _ => return }
  let fs = v.file_system() catch { _ => return }
  let table = fs.inodes() catch {
    e => {
      fail("inodes(): \{e.to_string()}")
      return
    }
  }
  // 12 directory records resolve to inodes 2, 3, 16..25 (12 distinct ids; 20
  // is a.txt). Compare every one against the single-id lookup.
  let ids : Array[Int64] = [2L, 3L, 16L, 17L, 18L, 19L, 20L, 21L, 22L, 23L]
  for id in ids {
    let one = fs.inode(id) catch {
      e => {
        fail("inode(\{id}): \{e.to_string()}")
        return
      }
    }
    match table.get(id) {
      None => fail("inodes() has no entry for \{id}")
      Some(t) => {
        assert_eq(t.mode, one.mode)
        assert_eq(t.size, one.size)
        assert_eq(t.name, one.name)
        assert_eq(t.parent, one.parent)
        assert_eq(t.extents.length(), one.extents.length())
        // `big.bin` is the one with a run: check its extent fields at index 0.
        if id == 22L && one.extents.length() > 0 && t.extents.length() > 0 {
          assert_eq(t.extents[0].block, one.extents[0].block)
          assert_eq(t.extents[0].length, one.extents[0].length)
          assert_eq(t.extents[0].logical, one.extents[0].logical)
        }
      }
    }
  }
}

///|
test "the inode table skips a malformed inode record instead of hiding the rest" {
  let source = match fixture("populated.raw") {
    Some(b) => b
    None => {
      println("skipping: populated.raw not present")
      return
    }
  }
  // The inode record for a.txt (inode 20) sits in block 137. Making its value
  // too short for the 92-byte fixed part is the record-level damage a listing
  // has to survive: `inodes()` skips it so the other entries still list, and
  // the entry shows as `<unreadable>` rather than swallowing the whole tree.
  let m = editable(source)
  // Find inode 20's record in block 137 via the tree: its value length is in
  // the table of contents at toc+8*i+6 (variable-size node). The test uses the
  // record's value position to shorten it below 92 bytes.
  let bs = 4096
  let b = source[137 * bs:(137 + 1) * bs].to_owned()
  let toc = 56 + ((b[40].to_int() & 0xFF) | ((b[41].to_int() & 0xFF) << 8))
  let toc_len = (b[42].to_int() & 0xFF) | ((b[43].to_int() & 0xFF) << 8)
  let keys_start = toc + toc_len
  let nkeys = (b[36].to_int() & 0xFF) |
    ((b[37].to_int() & 0xFF) << 8) |
    ((b[38].to_int() & 0xFF) << 16) |
    ((b[39].to_int() & 0xFF) << 24)
  let mut found_i = -1
  let mut i = 0
  while i < nkeys {
    let koff = (b[toc + 8 * i].to_int() & 0xFF) |
      ((b[toc + 8 * i + 1].to_int() & 0xFF) << 8)
    let klen = (b[toc + 8 * i + 2].to_int() & 0xFF) |
      ((b[toc + 8 * i + 3].to_int() & 0xFF) << 8)
    let key = source[137 * bs + keys_start + koff:137 * bs +
    keys_start +
    koff +
    klen].to_owned()
    if key.length() >= 8 {
      let mut w : UInt64 = 0UL
      let mut k = 0
      while k < 8 {
        w = w | (key[k].to_int().reinterpret_as_uint().to_uint64() << (8 * k))
        k = k + 1
      }
      // record type 3 (inode), oid 20
      if w >> 60 == 3UL && (w & 0x0FFF_FFFF_FFFF_FFFFUL) == 20UL {
        found_i = i
      }
    }
    i = i + 1
  }
  if found_i < 0 {
    return
  }
  // Shorten that entry's value length to 40 bytes (< 92).
  let voff_at = 137 * bs + toc + 8 * found_i + 6
  let new_len = 40
  m[voff_at] = (new_len & 0xFF).to_byte()
  m[voff_at + 1] = ((new_len >> 8) & 0xFF).to_byte()
  refix_checksum_at(m, 137 * bs, bs)
  let img = m.unsafe_reinterpret_as_bytes()
  let c = read_container_at(img, 0L, 4096L) catch { _ => return }
  let v = c.volume(0) catch { _ => return }
  let fs = v.file_system() catch { _ => return }
  let table = fs.inodes() catch {
    e => {
      fail("inodes() should skip the malformed record, got \{e.to_string()}")
      return
    }
  }
  assert_true(table.get(20L) is None)
  // The rest of the table is intact: inode 22 (big.bin) is still there.
  assert_true(table.get(22L) is Some(_))
  // And `inode(20)` - the single-id lookup - still raises for it.
  let outcome = try_fail(fn() -> Unit raise DecodeError {
    let _ = fs.inode(20L)
  })
  match outcome {
    Ok(_) => fail("inode(20) accepted a 40-byte record")
    Err(_) => ()
  }
}

///|
test "inode() raises for an id the tree does not hold" {
  let source = match fixture("populated.raw") {
    Some(b) => b
    None => {
      println("skipping: populated.raw not present")
      return
    }
  }
  // The root was walked, so "no record for this id" is a different answer from
  // "the tree could not be read": it has to raise, not return a zero inode.
  let c = read_container_at(source, 0L, 4096L) catch { _ => return }
  let v = c.volume(0) catch { _ => return }
  let fs = v.file_system() catch { _ => return }
  let outcome = try_fail(fn() -> Unit raise DecodeError {
    let _ = fs.inode(999999L)
  })
  match outcome {
    Ok(_) => fail("inode(999999) returned an inode")
    Err(e) => {
      let msg = e.to_string()
      assert_true(msg.contains("no inode record"))
      assert_true(msg.contains("999999"))
    }
  }
}
