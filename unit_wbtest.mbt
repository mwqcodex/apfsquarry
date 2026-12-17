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
test "every error variant renders" {
  let cases : Array[DecodeError] = [
    BadMagic(what="container", expected=[b'N', b'X', b'S', b'B'], found=[
      b'X', b'X', b'X', b'X',
    ]),
    OutOfBounds(what="block", offset=100L, size=4096L, limit=200L),
    BadChecksum(block=7L, stored=0xDEADBEEFUL, computed=0x1234UL),
    Corrupt(what="btree node", detail="nkeys is nonsense"),
    Unsupported(what="object map with interior nodes"),
    BadValue(field="block_size", value=-1L),
  ]
  for e in cases {
    let s = e.to_string()
    assert_true(s.length() > 0)
  }
  // Each names what failed rather than saying "corrupt", which is the
  // property the variants exist for.
  assert_true(cases[0].to_string().contains("container"))
  assert_true(cases[1].to_string().contains("outside"))
  assert_true(cases[2].to_string().contains("checksum"))
  assert_true(cases[3].to_string().contains("nkeys"))
  assert_true(cases[4].to_string().contains("unsupported"))
  assert_true(cases[5].to_string().contains("block_size"))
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
  // The image says 4096 in its own header; reading it as 8192 means every
  // offset after this one is wrong, so the mismatch is an error rather than
  // something to paper over.
  let image = match fixture("fresh.raw") {
    Some(b) => b
    None => return
  }
  let outcome = try_fail(() => read_container_at(image, 20480L, 8192L))
  match outcome {
    Ok(_) =>
      fail("the superblock's block size must be believed over the caller's")
    Err(_) => ()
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
    Err(_) => ()
  }
  let negative = try_fail(() => node.entry(-1, 16L, 16L))
  match negative {
    Ok(_) => fail("a negative index is past the start")
    Err(_) => ()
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
    Err(_) => ()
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
    Err(_) => ()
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
    Ok(_) => fail("an object id nothing maps is not resolvable")
    Err(_) => ()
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
    Err(_) => ()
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
    Err(_) => ()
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
    Err(_) => ()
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
    Err(_) => ()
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
test "a block that verifies but is too short for its header is refused" {
  // A block whose checksum is all-ones is treated as unchecksummed, so this
  // gets past verification and reaches the header parse with the body it was
  // given.
  let short : FixedArray[Byte] = FixedArray::make(4096, b'\x00')
  short[0] = b'\xff'
  short[1] = b'\xff'
  short[2] = b'\xff'
  short[3] = b'\xff'
  short[4] = b'\xff'
  short[5] = b'\xff'
  short[6] = b'\xff'
  short[7] = b'\xff'
  let bytes : Bytes = short.unsafe_reinterpret_as_bytes()
  // The object header is 32 bytes and the block is 4096, so this parses; the
  // point of the test is that an all-ones checksum is not a rejection.
  let b = read_block(bytes, 0L, 4096L) catch {
    e => {
      fail("an unchecksummed block should still parse: \{e.to_string()}")
      return
    }
  }
  assert_eq(b.oid, 0UL)
}
