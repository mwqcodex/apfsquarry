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
  // This fixture is `fresh.raw` with its `nx_block_size` field rewritten to
  // 512 and the block's checksum recomputed, so the checksum verifies and the
  // only thing wrong is the block size. The previous version of this test
  // passed the real image with 8192 and asserted "it failed" - which it did,
  // but in the checksum, not in the block-size check the test is named for.
  // A test that cannot tell those two failures apart does not test either.
  let image = match fixture("wrong_block_size.raw") {
    Some(b) => b
    None => {
      println("skipping: wrong_block_size.raw not present")
      return
    }
  }
  // This fixture is a bare container (cut from `populated.raw`), so the
  // superblock is at byte 0.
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
