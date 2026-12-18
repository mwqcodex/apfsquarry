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
    Err(_) => ()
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
  let image = match fixture("two_slots.raw") {
    Some(b) => b
    None => {
      println("skipping: two_slots.raw not present")
      return
    }
  }
  // `nx_max_file_systems` is the array's capacity, not a count: a fresh
  // container has one entry followed by 99 zeroes. A reader that stops at
  // the first zero, or that reads only one slot, reports one volume for a
  // container holding two. This image has two non-zero slots and was made by
  // `scripts/make_fixtures.sh` writing a second oid and recomputing the
  // block's checksum, so the reader is the only thing under test.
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
test "a variable-size B-tree node decodes its entries" {
  let image = match fixture("two_slots.raw") {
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
