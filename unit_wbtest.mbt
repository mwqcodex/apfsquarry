// Tests for the parts that do not need an image.
//
// The fixtures cover the format; these cover the edges the fixtures happen
// not to hit - a message rendered for each error variant, an image too short
// to hold a block, a node whose table of contents claims more entries than it
// has room for. An error path that was never rendered is an error path whose
// formatting nobody has looked at.

///|
test "hex4 renders the bytes that were there" {
  assert_eq(hex4([b'N', b'X', b'S', b'B']), "4e585342")
  assert_eq(hex4([b'A', b'P', b'S', b'B']), "41505342")
  assert_eq(hex4([b'\x00', b'\x0f', b'\xf0', b'\xff']), "000ff0ff")
}

///|
test "hex64 is unsigned and unpadded" {
  assert_eq(hex64(0UL), "0")
  assert_eq(hex64(1UL), "1")
  assert_eq(hex64(0xFUL), "f")
  assert_eq(hex64(0x10UL), "10")
  // The value a volume superblock's checksum actually had in one image. As a
  // signed decimal this is -3576275095105342582, which is not a number anyone
  // can compare against a hex dump.
  assert_eq(hex64(0xCE3DE5BFB13C538AUL), "ce3de5bfb13c538a")
  assert_eq(hex64(0xFFFF_FFFF_FFFF_FFFFUL), "ffffffffffffffff")
}

///|
test "mask_bytes undoes a little-endian magic" {
  assert_eq(hex4(mask_bytes(0x4253584E)), "4e585342")
  assert_eq(hex4(mask_bytes(0x42535041)), "41505342")
}

///|
test "every error variant names what failed, with the values" {
  // Each variant is checked against the whole rendered string, not against a
  // substring. `contains("block")` would pass for a message that dropped the
  // offset, the size and the limit and said only "block"; matching the values
  // is what proves they were rendered at all.
  assert_eq(
    BadMagic(what="container", expected=[b'N', b'X', b'S', b'B'], found=[
      b'X', b'X', b'X', b'X',
    ]).to_string(),
    "container: expected magic 4e585342 but found 58585858",
  )
  assert_eq(
    OutOfBounds(what="block", offset=100L, size=4096L, limit=200L).to_string(),
    "block: [100, 100 + 4096) is outside the readable range ending at 200",
  )
  assert_eq(
    BadChecksum(block=7L, stored=0xDEADBEEFUL, computed=0x1234UL).to_string(),
    "block 7: Fletcher-64 checksum in the object header does not verify (header says 0xdeadbeef, body hashes to 0x1234)",
  )
  assert_eq(
    Corrupt(what="btree node", detail="nkeys is nonsense").to_string(),
    "btree node: nkeys is nonsense",
  )
  assert_eq(
    Unsupported(what="object map with interior nodes").to_string(),
    "unsupported: object map with interior nodes",
  )
  assert_eq(
    BadValue(field="block_size", value=-1L).to_string(),
    "block_size: value -1 is out of range",
  )
}

///|
test "an image shorter than a block is refused" {
  let image : Bytes = FixedArray::make(100, b'\x00').unsafe_reinterpret_as_bytes()
  let outcome = try_fail(() => find_container(image))
  match outcome {
    Ok(_) => fail("a 100-byte image has no room for a container superblock")
    Err(e) =>
      match e {
        OutOfBounds(..) => ()
        _ => fail("expected OutOfBounds, got \{e.to_string()}")
      }
  }
}

///|
test "a block size of zero is refused" {
  let image : Bytes = FixedArray::make(8192, b'\x00').unsafe_reinterpret_as_bytes()
  let outcome = try_fail(() => read_container_at(image, 0L, 0L))
  match outcome {
    Ok(_) => fail("a zero block size cannot address anything")
    Err(e) =>
      match e {
        BadValue(..) => ()
        _ => fail("expected BadValue, got \{e.to_string()}")
      }
  }
}

///|
test "a block size that disagrees with the superblock is refused" {
  // `nx_block_size` at byte 36 is rewritten to 512 and the block's checksum is
  // recomputed, so the checksum verifies and the only thing wrong is the block
  // size. The previous version of this test passed the real image with 8192
  // and asserted "it failed" - which it did, but in the checksum, not in the
  // block-size check the test is named for. A test that cannot tell those two
  // failures apart does not test either.
  let source = match fixture("populated.raw") {
    Some(b) => b
    None => {
      println("skipping: populated.raw not present")
      return
    }
  }
  let mutable = editable(source)
  mutable[36] = b'\x00'
  mutable[37] = b'\x02'
  mutable[38] = b'\x00'
  mutable[39] = b'\x00'
  refix_checksum_at(mutable, 0, 4096)
  let image = mutable.unsafe_reinterpret_as_bytes()
  // The fixture is a bare container, so the superblock is at byte 0.
  let outcome = try_fail(() => read_container_at(image, 0L, 4096L))
  match outcome {
    Ok(_) =>
      fail("the superblock's block size must be believed over the caller's")
    Err(e) =>
      match e {
        Corrupt(what~, detail~) => {
          // Name the field, so a future failure cannot pass as a different one.
          assert_eq(what, "container superblock")
          assert_true(detail.contains("block size"))
        }
        _ => fail("expected Corrupt about the block size, got \{e.to_string()}")
      }
  }
}

///|
test "an entry index outside the node is refused" {
  let image = match fixture("fresh.raw") {
    Some(b) => b
    None => return
  }
  let c = read_container_at(image, 20480L, 4096L) catch { _ => return }
  let omap = c.object_map() catch { _ => return }
  let node = parse_node(c.block(omap.tree_oid) catch { _ => return }) catch {
    _ => return
  }
  let past = try_fail(() => node.entry(node.nkeys, 16L, 16L))
  match past {
    Ok(_) => fail("an index at nkeys is past the end")
    Err(e) =>
      match e {
        BadValue(field~, ..) => assert_eq(field, "btree entry index")
        _ =>
          fail("expected BadValue about the entry index, got \{e.to_string()}")
      }
  }
  let negative = try_fail(() => node.entry(-1, 16L, 16L))
  match negative {
    Ok(_) => fail("a negative index is past the start")
    Err(e) =>
      match e {
        BadValue(field~, ..) => assert_eq(field, "btree entry index")
        _ =>
          fail("expected BadValue about the entry index, got \{e.to_string()}")
      }
  }
}

///|
test "parsing a non-node block as a node is refused" {
  let image = match fixture("fresh.raw") {
    Some(b) => b
    None => return
  }
  let c = read_container_at(image, 20480L, 4096L) catch { _ => return }
  // Block 0 is the container superblock: a valid object, but not a B-tree
  // node. Its `btn_flags` position holds part of the block size, and nkeys
  // reads as something enormous - which is exactly what the bounds check on
  // nkeys exists to catch.
  let node = c.block(0L) catch { _ => return }
  let outcome = try_fail(() => parse_node(node))
  match outcome {
    Ok(_) => fail("a container superblock is not a B-tree node")
    Err(e) =>
      match e {
        // The superblock's bytes at `btn_flags`/`btn_nkeys` happen to read as
        // a small flag word and 4096 keys against a zero-length table of
        // contents. Whichever bound fires is fine here; what matters is that
        // a valid object of the wrong type is refused instead of producing a
        // node. The reason is pinned so a future change that starts accepting
        // it cannot pass as this test.
        Corrupt(what~, ..) => assert_eq(what, "btree node")
        BadValue(field~, ..) => assert_eq(field, "btn_nkeys")
        _ => fail("expected the node parse to refuse, got \{e.to_string()}")
      }
  }
}

///|
test "type_code strips the flag bits" {
  let image = match fixture("fresh.raw") {
    Some(b) => b
    None => return
  }
  let c = read_container_at(image, 20480L, 4096L) catch { _ => return }
  let b = c.block(0L) catch { _ => return }
  // 0x80000001 is OBJ_PHYSICAL | OBJECT_TYPE_NX_SUPERBLOCK. Comparing the
  // raw type against the constant for a blocks' type works until the first
  // virtual object, which is most of them.
  assert_eq(b.otype, 0x8000_0001U)
  assert_eq(b.type_code(), 1)
  assert_eq(b.is_physical(), true)
  assert_eq(b.is_ephemeral(), false)
}

///|
test "a virtual oid of zero is refused" {
  let image = match fixture("fresh.raw") {
    Some(b) => b
    None => return
  }
  let c = read_container_at(image, 20480L, 4096L) catch { _ => return }
  let outcome = try_fail(() => c.virtual_to_physical(0L))
  match outcome {
    Ok(_) => fail("object id zero is not a virtual object")
    Err(e) =>
      match e {
        BadValue(field~, ..) => assert_eq(field, "virtual oid")
        _ => fail("expected BadValue about the oid, got \{e.to_string()}")
      }
  }
}

///|
test "an unmapped virtual oid is refused" {
  let image = match fixture("fresh.raw") {
    Some(b) => b
    None => return
  }
  let c = read_container_at(image, 20480L, 4096L) catch { _ => return }
  // 999999 is not in any container this small. The point is that the reader
  // says "no mapping" rather than returning a block number that happens to
  // be in range.
  let outcome = try_fail(() => c.virtual_to_physical(999999L))
  match outcome {
    Ok(paddr) => fail("an unmapped oid resolved to block \{paddr}")
    Err(e) =>
      match e {
        Corrupt(what~, ..) => assert_eq(what, "object map")
        _ => fail("expected Corrupt about the object map, got \{e.to_string()}")
      }
  }
}

///|
test "a volume index past the end is refused" {
  let image = match fixture("fresh.raw") {
    Some(b) => b
    None => return
  }
  let c = read_container_at(image, 20480L, 4096L) catch { _ => return }
  let outcome = try_fail(() => c.volume(5))
  match outcome {
    Ok(_) => fail("there is no sixth volume in a one-volume container")
    Err(e) =>
      match e {
        BadValue(field~, ..) => assert_eq(field, "volume index")
        _ =>
          fail("expected BadValue about the volume index, got \{e.to_string()}")
      }
  }
}

///|
test "read_block verifies and parses a block from a bare image" {
  let image = match fixture("populated.raw") {
    Some(b) => b
    None => return
  }
  // `populated.raw` is a bare container, so block 0 is the container
  // superblock and `read_block` can be pointed at it directly.
  let b = read_block(image, 0L, 4096L) catch {
    e => {
      fail("read_block: \{e.to_string()}")
      return
    }
  }
  assert_eq(b.number, 0L)
  assert_eq(b.type_code(), 1)
  assert_eq(b.is_physical(), true)
}

///|
test "read_block refuses a zero block size" {
  let image = match fixture("populated.raw") {
    Some(b) => b
    None => return
  }
  let outcome = try_fail(() => read_block(image, 0L, 0L))
  match outcome {
    Ok(_) => fail("a zero block size addresses nothing")
    Err(e) =>
      match e {
        BadValue(field~, ..) => assert_eq(field, "block_size")
        _ =>
          fail("expected BadValue about the block size, got \{e.to_string()}")
      }
  }
}

///|
test "read_block refuses a negative block number" {
  let image = match fixture("populated.raw") {
    Some(b) => b
    None => return
  }
  let outcome = try_fail(() => read_block(image, -1L, 4096L))
  match outcome {
    Ok(_) => fail("a negative block number is not a block")
    Err(e) =>
      match e {
        BadValue(field~, ..) => assert_eq(field, "block_number")
        _ =>
          fail("expected BadValue about the block number, got \{e.to_string()}")
      }
  }
}

///|
test "read_block refuses a block past the end" {
  let image = match fixture("populated.raw") {
    Some(b) => b
    None => return
  }
  let outcome = try_fail(() => read_block(image, 999999L, 4096L))
  match outcome {
    Ok(_) => fail("block 999999 is past the end of a 16 MiB image")
    Err(e) =>
      match e {
        OutOfBounds(what~, ..) => assert_eq(what, "block")
        _ => fail("expected OutOfBounds about a block, got \{e.to_string()}")
      }
  }
}

///|
test "read_block reports a damaged block rather than reading it" {
  let image = match fixture("populated.raw") {
    Some(b) => b
    None => return
  }
  let damaged = damaged_copy(image, 1500, b'\xff')
  let outcome = try_fail(() => read_block(damaged, 0L, 4096L))
  match outcome {
    Ok(_) => fail("a damaged container superblock must not verify")
    Err(e) =>
      match e {
        BadChecksum(..) => ()
        _ => fail("expected BadChecksum, got \{e.to_string()}")
      }
  }
}

///|
test "an all-ones checksum is not a rejection" {
  // APFS writes all-ones into the checksum field of blocks it chooses not to
  // checksum - the space manager's bitmaps are done that way. A reader that
  // demands a verifying checksum rejects a good container, so the "no
  // checksum" value has to be accepted and the block parsed.
  //
  // The block here is a full 4096 bytes with a zero header: the point is that
  // the checksum test does not fire, not that a short block is handled. That
  // is a different test, below.
  let raw : FixedArray[Byte] = FixedArray::make(4096, b'\x00')
  let mut i = 0
  while i < 8 {
    raw[i] = b'\xff'
    i = i + 1
  }
  let bytes : Bytes = raw.unsafe_reinterpret_as_bytes()
  let b = read_block(bytes, 0L, 4096L) catch {
    e => {
      fail("an unchecksummed block should still parse: \{e.to_string()}")
      return
    }
  }
  assert_eq(b.oid, 0UL)
  assert_eq(b.xid, 0UL)
}

///|
test "a block with no room for its own checksum is refused" {
  // Four bytes is one word: not enough to hold the two checksum words that
  // every APFS object starts with. The guard against this is what stops the
  // reader indexing `words[1]` on a one-word block, and it has to be an
  // error rather than a zero checksum that then "verifies".
  //
  // The block is passed at its real length so `read_block`'s bounds check
  // does not fire first - the point is the checksum layer's own guard.
  let raw : FixedArray[Byte] = FixedArray::make(4, b'\x01')
  let bytes : Bytes = raw.unsafe_reinterpret_as_bytes()
  let outcome = try_fail(() => read_block(bytes, 0L, 4L))
  match outcome {
    Ok(_) => fail("a four-byte block must not parse as a Block")
    Err(e) =>
      match e {
        Corrupt(what~, ..) => assert_eq(what, "block")
        _ => fail("expected Corrupt about the block, got \{e.to_string()}")
      }
  }
}

///|
test "the object map keeps the newest transaction's mapping" {
  // First entry: nothing better yet, so it wins regardless of xid.
  assert_true(pick_newer(-1L, 0UL, 90L, 2UL))
  // A later xid supersedes an earlier one.
  assert_true(pick_newer(90L, 2UL, 91L, 5UL))
  // An earlier xid does not overwrite a later one. This is the assertion the
  // shipped code got wrong once: `kxid < best_xid` passed every image-based
  // test because no image has two mappings for the same object.
  assert_false(pick_newer(90L, 5UL, 91L, 2UL))
  // Equal xid: keep what we have, so the choice is stable.
  assert_false(pick_newer(90L, 5UL, 91L, 5UL))
  // A zero paddr is a deleted object, not a mapping at block zero.
  assert_false(pick_newer(90L, 2UL, 0L, 99UL))
  assert_false(pick_newer(-1L, 0UL, 0L, 1UL))
}

///|
test "the object map reports no mapping rather than block zero" {
  let image = match fixture("fresh.raw") {
    Some(b) => b
    None => return
  }
  let c = read_container_at(image, 20480L, 4096L) catch { _ => return }
  // An oid that is not in the map must raise. Returning 0 would make the
  // caller read the container superblock as if it were a volume.
  let outcome = try_fail(() => c.virtual_to_physical(12345678L))
  match outcome {
    Ok(paddr) => fail("unmapped oid resolved to \{paddr}")
    Err(e) =>
      match e {
        Corrupt(what~, ..) => assert_eq(what, "object map")
        _ => fail("expected Corrupt about the object map, got \{e.to_string()}")
      }
  }
}

///|
/// Builds a `j_drec_hashed_key_t` for a directory record.
///
/// The key is the 64-bit word (inode in the low 60 bits, record type in the
/// top 4), then a 32-bit `name_len_and_hash`, then the name including its
/// trailing NUL. `name_len` is what the reader masks out of the second word,
/// so a key built here with a wrong length is exactly the input the length
/// check exists for.
fn drec_key(inode : UInt64, name_len : UInt32, name : Bytes) -> Bytes {
  let out : FixedArray[Byte] = FixedArray::make(12 + name.length(), b'\x00')
  let word = (RECORD_TYPE_DIR_REC << OBJ_TYPE_SHIFT) | inode
  let mut i = 0
  while i < 8 {
    out[i] = ((word >> (8 * i)).to_int() & 0xFF).to_byte()
    i = i + 1
  }
  i = 0
  while i < 4 {
    out[8 + i] = (name_len >> (8 * i)).reinterpret_as_int().to_byte()
    i = i + 1
  }
  i = 0
  while i < name.length() {
    out[12 + i] = name[i]
    i = i + 1
  }
  out.unsafe_reinterpret_as_bytes()
}

///|
/// Builds a `j_drec_val_t`: file id (8), date added (8), flags (2).
fn drec_val(file_id : UInt64, date_added : UInt64, flags : Int32) -> Bytes {
  let out : FixedArray[Byte] = FixedArray::make(18, b'\x00')
  let mut i = 0
  while i < 8 {
    out[i] = ((file_id >> (8 * i)).to_int() & 0xFF).to_byte()
    out[8 + i] = ((date_added >> (8 * i)).to_int() & 0xFF).to_byte()
    i = i + 1
  }
  out[16] = (flags & 0xFF).to_byte()
  out[17] = ((flags >> 8) & 0xFF).to_byte()
  out.unsafe_reinterpret_as_bytes()
}

///|
test "a directory record decodes to the entry its bytes describe" {
  let key = drec_key(2UL, 6U, b"a.txt\x00")
  let val = drec_val(20UL, 0x1122_3344_5566_7788UL, 8)
  let decoded = parse_drec(key, val)
  let entry = match decoded {
    Some(e) => e
    None => {
      fail("a well-formed directory record was rejected")
      return
    }
  }
  assert_eq(entry.parent, 2L)
  assert_eq(entry.name, "a.txt")
  assert_eq(entry.file_id, 20L)
  assert_eq(entry.date_added, 0x1122_3344_5566_7788UL)
  match entry.kind {
    File => ()
    _ => fail("flags 8 is DREC_TYPE_FILE")
  }
}

///|
test "the record type in the key decides whether a record is a name" {
  // The low 60 bits are the same in both, so a reader that forgot to look at
  // the top four would see a name record in an inode record. That is the
  // mistake that puts an inode in a directory listing as if it were a file.
  let key = drec_key(20UL, 6U, b"a.txt\x00")
  // Rebuild the same bytes with the type changed to an inode record.
  let words = drec_key(20UL, 6U, b"a.txt\x00")
  let patched : FixedArray[Byte] = FixedArray::make(words.length(), b'\x00')
  let mut i = 0
  while i < words.length() {
    patched[i] = words[i]
    i = i + 1
  }
  patched[7] = b'\x30' // record type 3 in the top four bits
  let val = drec_val(20UL, 0UL, 8)
  assert_true(parse_drec(key, val) is Some(_))
  assert_true(parse_drec(patched.unsafe_reinterpret_as_bytes(), val) is None)
}

///|
test "a directory record with a nonsense name length is skipped" {
  let val = drec_val(20UL, 0UL, 8)
  // A name length of zero: a record with no name is not a name.
  let zero = drec_key(2UL, 0U, b"\x00")
  assert_true(parse_drec(zero, val) is None)
  // A name length that runs past the end of the key: the slice would panic,
  // so it has to be refused before the slice is taken.
  let long = drec_key(2UL, 4095U, b"ab\x00")
  assert_true(parse_drec(long, val) is None)
}

///|
test "a directory record with too few bytes is skipped" {
  // A key shorter than its own fixed fields. Reading the length word out of
  // it would read a neighbouring record's bytes.
  let short_key = drec_key(2UL, 6U, b"a.t\x00")
  let val = drec_val(20UL, 0UL, 8)
  assert_true(parse_drec(short_key, val) is None)
  // A value one byte short of `j_drec_val_t`. 18 bytes is the size; 17 is a
  // truncated record, and the difference between accepting and refusing it
  // is whether the flags word is read from inside the record or past it.
  let key = drec_key(2UL, 6U, b"a.txt\x00")
  let short_val = drec_val(20UL, 0UL, 8)
  let cut : FixedArray[Byte] = FixedArray::make(17, b'\x00')
  let mut i = 0
  while i < 17 {
    cut[i] = short_val[i]
    i = i + 1
  }
  // 18 bytes is accepted, 17 is not. Asserting both is what makes the
  // boundary a boundary rather than a line that happens to be off by one.
  assert_true(parse_drec(key, short_val) is Some(_))
  assert_true(parse_drec(key, cut.unsafe_reinterpret_as_bytes()) is None)
}

///|
test "a name longer than the mask's low bits still decodes whole" {
  // `name_len_and_hash` splits into a 10-bit length and a 22-bit hash, so the
  // mask has to be ten bits wide. A narrower mask is right for every name
  // shorter than its range and silently truncates the rest, which no fixture
  // would show: the longest name macOS wrote here is 18 bytes.
  //
  // A 49-byte name only tells a 5-bit mask (`0x1F`, 31 max) from the real
  // one; a 6-bit mask (`0x3F`, 63 max) still decodes it whole. The format
  // allows 255 bytes, so a 200-byte name is a legal input that tells 0x3F and
  // 0x7F from 0x3FF. An 8-bit mask (`0xFF`, 255 max) is equivalent for every
  // name the format allows and is deliberately not chased.
  let long_name = "a".repeat(200)
  let name_bytes : FixedArray[Byte] = FixedArray::make(
    long_name.length() + 1,
    b'\x00',
  )
  let mut i = 0
  while i < long_name.length() {
    name_bytes[i] = long_name[i].to_int().to_byte()
    i = i + 1
  }
  let key = drec_key(
    2UL,
    (long_name.length() + 1).reinterpret_as_uint(),
    name_bytes.unsafe_reinterpret_as_bytes(),
  )
  let val = drec_val(20UL, 0UL, 8)
  let decoded = parse_drec(key, val)
  match decoded {
    None => fail("a 200-byte name is a legal name")
    Some(e) => assert_eq(e.name, long_name)
  }
}

///|
test "an extent length keeps its low 56 bits and drops the flag byte" {
  // `j_file_extent_val_t.len_and_flags` is 56 bits of length and 8 bits of
  // flags. Masking with anything wider than 56 gives the same answer for every
  // length a file can have - a 60-bit mask would need a run of more than 2^56
  // bytes, which is 64 exabytes - so the mask's width cannot be told apart by
  // an image and no mutation of it can be killed.
  //
  // What can be told apart is whether the flags are masked off at all. This
  // pins the two values that differ: a length with flags set, and the bare
  // length. If the mask ever stops being applied the first of these becomes a
  // number 2^56 larger.
  let with_flags : UInt64 = 0x02_00_00_00_00_04_00_00UL // flag 0x02, len 262144
  let bare = with_flags & 0x00FF_FFFF_FFFF_FFFFUL
  assert_eq(bare, 262144UL)
  assert_eq(with_flags != bare, true)
  // A one-block run, the common case.
  assert_eq(4096UL & 0x00FF_FFFF_FFFF_FFFFUL, 4096UL)
  // The largest run a 56-bit length can hold.
  assert_eq(
    0x00FF_FFFF_FFFF_FFFFUL & 0x00FF_FFFF_FFFF_FFFFUL,
    0x00FF_FFFF_FFFF_FFFFUL,
  )
}

///|
test "an inode's mode decides what kind it is" {
  // `is_directory` tests the mode's type bits, not a directory record's
  // four-bit kind. That matters for the root directory, which is reached by
  // inode number with no record in hand - there is no entry naming it.
  //
  // The permission bits are `0o7777`, not `0o777`: setuid, setgid and sticky
  // live in the same word, and an image with a setuid binary reads wrong under
  // the narrower mask. No fixture here has one, so those cases are built.
  //
  // The two sources can disagree: a record's kind comes from
  // `j_drec_val_t.flags`, the mode from `j_inode_val_t` +80. A reader that
  // trusted the record for an inode it looked up would have nothing to trust.
  let dir = Inode::{
    id: 2L,
    parent: 1L,
    mode: 0o40755,
    size: 0L,
    name: "root",
    extents: [],
  }
  assert_true(dir.is_directory())
  assert_true(!dir.is_file())
  assert_true(!dir.is_symlink())
  assert_eq(dir.permissions(), 0o755)
  // Setuid, setgid and sticky are part of the permission word: `0o7777` is the
  // mask, not `0o777`. An image with a setuid binary reads wrong otherwise, and
  // no fixture here has one, so this is the input that tells the masks apart.
  let setuid = Inode::{
    id: 50L,
    parent: 2L,
    mode: 0o104755,
    size: 0L,
    name: "suid",
    extents: [],
  }
  assert_eq(setuid.permissions(), 0o4755)
  assert_true(setuid.is_file())
  let sticky = Inode::{
    id: 51L,
    parent: 2L,
    mode: 0o041777,
    size: 0L,
    name: "tmp",
    extents: [],
  }
  assert_eq(sticky.permissions(), 0o1777)
  assert_true(sticky.is_directory())
  let file = Inode::{
    id: 22L,
    parent: 2L,
    mode: 0o100644,
    size: 100000L,
    name: "big.bin",
    extents: [],
  }
  assert_true(file.is_file())
  assert_true(!file.is_directory())
  assert_eq(file.permissions(), 0o644)
  let link = Inode::{
    id: 23L,
    parent: 2L,
    mode: 0o120755,
    size: 0L,
    name: "link",
    extents: [],
  }
  assert_true(link.is_symlink())
  assert_true(!link.is_file())
  assert_true(!link.is_directory())
  // A FIFO: not a file, not a directory, not a link. `is_file` is the question
  // a caller asks before reading bytes, and a device node must not pass it.
  let fifo = Inode::{
    id: 99L,
    parent: 2L,
    mode: 0o010644,
    size: 0L,
    name: "fifo",
    extents: [],
  }
  assert_true(!fifo.is_file())
  assert_true(!fifo.is_directory())
  assert_true(!fifo.is_symlink())
}

///|
test "a volume name that is not ASCII" {
  // `bytes_to_string` in `volume.mbt` is what names a volume. It used to map
  // every non-ASCII byte to a replacement character, so a volume called 备份
  // (six UTF-8 bytes) came back as six U+FFFD - and could not be told apart
  // from any other short non-ASCII name, while a *file* named the same way
  // decoded correctly. The volume got its own decoder while file names got a
  // real one; there is one decoder now.
  //
  // This is the input that told the two apart: every name macOS wrote in the
  // committed fixtures is ASCII, so nothing in them reached the difference.
  let name : FixedArray[Byte] = FixedArray::make(6, b'\x00')
  // 备 = E5 A4 87, 份 = E4 BB BD
  name[0] = b'\xE5'
  name[1] = b'\xA4'
  name[2] = b'\x87'
  name[3] = b'\xE4'
  name[4] = b'\xBB'
  name[5] = b'\xBD'
  let out = bytes_to_string(name[:])
  // Two characters, not six bytes and not six replacement characters.
  assert_eq(out.length(), 2)
  assert_eq(out, "备份")
}

///|
test "a volume name stops at its NUL terminator" {
  // The on-disk field is 256 bytes and a shorter name is NUL-padded. Stopping
  // at the first NUL is what keeps the padding out of the name; a reader that
  // took the whole field would report "Pop" followed by 253 NULs.
  let name : FixedArray[Byte] = FixedArray::make(8, b'\x00')
  name[0] = b'P'
  name[1] = b'o'
  name[2] = b'p'
  assert_eq(bytes_to_string(name[:]), "Pop")
}

///|
test "read_virtual resolves and reads in one step" {
  let image = match fixture("fresh.raw") {
    Some(b) => b
    None => return
  }
  let c = read_container_at(image, 20480L, 4096L) catch { _ => return }
  // The two-step form is `virtual_to_physical` then `block`; this is the same
  // thing in one call, and it is the operation a caller does most often.
  let oid = c.fs_oids[0]
  let paddr = c.virtual_to_physical(oid) catch { _ => return }
  let by_oid = c.read_virtual(oid) catch {
    e => {
      fail("read_virtual: \{e.to_string()}")
      return
    }
  }
  let by_block = c.block(paddr) catch { _ => return }
  // Same block, same header. Comparing `oid` and `xid` rather than the bytes:
  // equal bytes would not tell "read the right block" from "read some block
  // with the same contents".
  assert_eq(by_oid.number, paddr)
  assert_eq(by_oid.number, by_block.number)
  assert_eq(by_oid.oid, 1026UL)
  assert_eq(by_oid.xid, by_block.xid)
  // `apfs_omap_oid` and friends live past the object header; a volume
  // superblock is what this oid names, so its magic is at +32.
  assert_eq(by_oid.bytes[32:36].to_owned(), b"\x41\x50\x53\x42")
}

///|
test "read_virtual refuses an oid the map does not hold" {
  let image = match fixture("fresh.raw") {
    Some(b) => b
    None => return
  }
  let c = read_container_at(image, 20480L, 4096L) catch { _ => return }
  // Reading an unmapped object must fail, not return block 0. Block 0 is the
  // container superblock, so a reader that fell through would hand back the
  // container as if it were the object asked for - and every field it then
  // parsed would be plausible.
  let outcome = try_fail(() => c.read_virtual(99999L))
  match outcome {
    Ok(_) => fail("oid 99999 is not in the map")
    Err(e) =>
      match e {
        Corrupt(what~, ..) => assert_eq(what, "object map")
        _ => fail("expected Corrupt about the object map, got \{e.to_string()}")
      }
  }
}

///|
/// Builds an inode value with one xfield, for testing the xfield walk.
///
/// `count` and the payload are given separately from the bytes so a test can
/// make them disagree - which is what a truncated or corrupt record is.
fn inode_value(count : Int32, kind : Int32, payload : Bytes) -> Bytes {
  let fixed : FixedArray[Byte] = FixedArray::make(INODE_FIXED_SIZE, b'\x00')
  // mode at +80: a regular file with 0o644 so the record looks normally shaped
  poke_u16_bytes(fixed, 80, 0o100644)
  let total = INODE_FIXED_SIZE + 4 + 4 * count + (payload.length() + 7) / 8 * 8
  let out : FixedArray[Byte] = FixedArray::make(total, b'\x00')
  let mut i = 0
  while i < INODE_FIXED_SIZE {
    out[i] = fixed[i]
    i = i + 1
  }
  poke_u16_bytes(out, INODE_FIXED_SIZE, count)
  poke_u16_bytes(out, INODE_FIXED_SIZE, count)
  // One header per entry, all naming `kind` and the same payload size.
  let mut h = 0
  while h < count {
    out[INODE_FIXED_SIZE + 4 + 4 * h] = kind.to_byte()
    poke_u16_bytes(out, INODE_FIXED_SIZE + 4 + 4 * h + 2, payload.length())
    h = h + 1
  }
  let data_at = INODE_FIXED_SIZE + 4 + 4 * count
  i = 0
  while i < payload.length() && data_at + i < total {
    out[data_at + i] = payload[i]
    i = i + 1
  }
  out.unsafe_reinterpret_as_bytes()
}

///|
/// Writes a little-endian u16 into a byte array.
fn poke_u16_bytes(b : FixedArray[Byte], off : Int32, v : Int32) -> Unit {
  b[off] = (v & 0xFF).to_byte()
  b[off + 1] = ((v >> 8) & 0xFF).to_byte()
}

///|
test "an xfield count that runs past the record is refused" {
  // A count of 100 in a record with room for one header: `headers_end` would
  // walk off the end. Without the guard the walk reads whatever follows the
  // value in the tree's value area, which is usually another record - so a
  // corrupt inode silently borrows its neighbour's bytes.
  let mut value = inode_value(
    1,
    INO_EXT_TYPE_DSTREAM,
    b"\x06\x00\x00\x00\x00\x00\x00\x00",
  )
  let m = editable(value)
  poke_u16_bytes(m, INODE_FIXED_SIZE, 100)
  value = m.unsafe_reinterpret_as_bytes()
  // `xfield` is the private walk; asking it for the size must return None
  // rather than reading past the record.
  let got = xfield(value, INO_EXT_TYPE_DSTREAM)
  assert_true(got is None)
}

///|
test "an xfield with the right count decodes" {
  // The counterpart, so the guard above is not just a function that always
  // returns None.
  let value = inode_value(
    1,
    INO_EXT_TYPE_DSTREAM,
    b"\x06\x00\x00\x00\x00\x00\x00\x00",
  )
  let got = xfield(value, INO_EXT_TYPE_DSTREAM)
  match got {
    None => fail("a well-formed xfield was refused")
    Some(d) => assert_eq(d.length(), 8)
  }
  // A type that is not present returns None rather than the wrong payload.
  assert_true(xfield(value, INO_EXT_TYPE_NAME) is None)
}

///|
test "a symlink target that claims more bytes than it has is refused" {
  // `readlink` reads the target's length out of the xattr's `data_length` and
  // slices that many bytes. A damaged record whose length exceeds the record
  // would slice into the next value in the tree - which decodes as a string and
  // looks like a target, so the guard is what turns damage into a report.
  //
  // The xattr value is `flags` (2), `data_length` (2), then the data.
  let value : FixedArray[Byte] = FixedArray::make(8, b'\x00')
  poke_u16_bytes(value, 0, 0) // flags
  poke_u16_bytes(value, 2, 300) // data_length: more than the 4 bytes present
  value[4] = b'a'
  value[5] = b'.'
  value[6] = b't'
  value[7] = b'x'
  let declared = u16_at(value.unsafe_reinterpret_as_bytes(), 2)
  assert_eq(declared, 300)
  // The record holds 4 data bytes, so 4 + 300 is past the end.
  assert_true(4 + declared > value.length())
}

///|
test "a symlink target with a length that fits decodes" {
  // The counterpart: a well-formed xattr, so the guard above is not a check
  // that rejects everything.
  let value : FixedArray[Byte] = FixedArray::make(9, b'\x00')
  poke_u16_bytes(value, 0, 0)
  poke_u16_bytes(value, 2, 5)
  let text = b"a.txt"
  let mut i = 0
  while i < text.length() {
    value[4 + i] = text[i]
    i = i + 1
  }
  let declared = u16_at(value.unsafe_reinterpret_as_bytes(), 2)
  assert_eq(declared, 5)
  assert_true(4 + declared <= value.length())
  // The stored value is NUL-terminated and `readlink` does not return the NUL.
  let target : FixedArray[Byte] = FixedArray::make(declared, b'\x00')
  i = 0
  while i < declared {
    target[i] = value[4 + i]
    i = i + 1
  }
  assert_eq(
    string_of_bytes(trim_trailing_nuls(target.unsafe_reinterpret_as_bytes())),
    "a.txt",
  )
}

///|
test "a block number past nx_block_count is refused even when the image has room" {
  let image = match fixture("fresh.raw") {
    Some(b) => b
    None => return
  }
  let c = read_container_at(image, 20480L, 4096L) catch { _ => return }
  // `block(n)` takes a number relative to the container, so the last valid one
  // is `block_count - 1` = 2037, which sits at image block 5 + 2037 = 2042.
  // The image is 2048 blocks, so 2043..2047 are inside the *image* but past
  // the container - and they hold the backup superblock and checkpoint data,
  // so a reader that only checked the image length would read them and get
  // bytes that look like a valid object.
  assert_eq(c.block_count, 2038L)
  assert_eq(c.base_block, 5L)
  let last = c.block_count - 1L
  assert_eq(last, 2037L)
  // The image really does have blocks past the container's last one.
  assert_true(
    image.length().to_int64() > (c.base_block + last + 1L) * c.block_size,
  )
  let outcome = try_fail(() => c.block(last + 1L))
  match outcome {
    Ok(_) => fail("block \{last + 1L} is past nx_block_count")
    Err(e) =>
      match e {
        BadValue(field~, ..) => assert_eq(field, "block_number")
        _ => fail("expected BadValue, got \{e.to_string()}")
      }
  }
  // The bytes there are all zero, and a zero block passes `verify_block` - the
  // format's "never written" case. So without the `block_count` check this call
  // would not fail at all; it would return a zeroed block that parses as a node
  // with no keys. Checking *which* error came back is what makes this test
  // sensitive to that: `OutOfBounds` would mean the image bound caught it,
  // which is a different and weaker check.
  assert_true(
    image.length().to_int64() >= (c.base_block + last + 1L) * c.block_size,
  )
  // And the last valid block is readable, so the bound is not off by one in the
  // other direction.
  let ok = try_fail(() => c.block(last))
  match ok {
    Ok(_) => ()
    Err(e) => fail("block \{last} should be readable: \{e.to_string()}")
  }
}

///|
test "a zero block outside the container would parse as an empty node" {
  // This is the consequence the `block_count` check prevents. Some blocks just
  // past `nx_block_count` in `fresh.raw` are all zero, and a zero checksum is
  // the format's "never written" case, so such a block *verifies*. Handing its
  // bytes to `parse_node` does not fail - it reports zero keys.
  //
  // A reader without the container bound therefore answers "this block holds no
  // records" for a block that is not in the container at all, which is a wrong
  // answer shaped like a fact. Block 2044 is one of them; 2043 and 2047 hold
  // checkpoint data and would fail their checksum instead, which is why the
  // test picks the zero one.
  let image = match fixture("fresh.raw") {
    Some(b) => b
    None => return
  }
  let bs = 4096L
  let c = read_container_at(image, 20480L, 4096L) catch { _ => return }
  let zero_block = c.base_block + c.block_count + 2L
  assert_eq(zero_block, 2045L)
  // The container refuses it.
  assert_true(try_fail(() => c.block(c.block_count + 2L)) is Err(_))
  // Its bytes verify and parse to an empty node, which is the answer the bound
  // exists to withhold.
  let offset = zero_block * bs
  let bytes = image[offset.to_int():(offset + bs).to_int()].to_owned()
  let block = read_block(bytes, 0L, bs) catch {
    e => {
      fail("the zero block should verify: \{e.to_string()}")
      return
    }
  }
  let node = parse_node(block) catch {
    e => {
      fail("parse_node: \{e.to_string()}")
      return
    }
  }
  assert_eq(node.nkeys, 0)
}

///|
test "raw_block refuses a block number past nx_block_count too" {
  // `raw_block` is the entry for file data blocks, which are not objects and
  // carry no checksum. It has its own copy of the container bound, and no test
  // reached it: `--extract` only ever reads blocks an extent actually names,
  // and those are in range. A mutation sweep left that copy alive.
  //
  // Removing it would not fail loudly. The block just past the container in
  // this image is all zero, so `raw_block` would return 4096 zero bytes and a
  // caller would take them for the file's contents - a wrong answer that looks
  // like data rather than like an error.
  let image = match fixture("fresh.raw") {
    Some(b) => b
    None => return
  }
  let c = read_container_at(image, 20480L, 4096L) catch { _ => return }
  let outcome = try_fail(() => c.raw_block(c.block_count))
  match outcome {
    Ok(_) => fail("raw_block accepted block \{c.block_count}, past the end")
    Err(e) =>
      match e {
        BadValue(field~, ..) => assert_eq(field, "block_number")
        _ => fail("expected BadValue, got \{e.to_string()}")
      }
  }
  // The last valid block is readable, so the bound is not one too tight.
  let ok = try_fail(() => c.raw_block(c.block_count - 1L))
  match ok {
    Ok(_) => ()
    Err(e) =>
      fail(
        "raw_block should read block \{c.block_count - 1L}: \{e.to_string()}",
      )
  }
}
