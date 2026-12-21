// A command line for reading an APFS image.
//
// The library is the point; this exists so an image can be pointed at from a
// shell, which is how the end-to-end tests drive it and how someone checks an
// `.dmg` without writing MoonBit.

///|
/// What the command line was asked to do.
struct Options {
  path : String
  usage : Bool
  list : Bool
  /// An inode number whose bytes should be written out, or a negative value
  /// for "no file was asked for", together with the path to write them to.
  ///
  /// Written to a file rather than to stdout: MoonBit's core has no byte-level
  /// stdout, and rendering bytes through a `String` - which is what printing
  /// would do - round-trips each byte as a character and mangles anything that
  /// is not ASCII. A path keeps the bytes exact, which is the whole point of
  /// extracting them.
  cat : Int64
  cat_path : String
  /// Which volume to read. Defaults to 0, the only volume in every image here.
  vol : Int32
}

///|
/// Parses the argument list.
fn parse_args(args : Array[String]) -> Options raise Error {
  let mut path = ""
  let mut usage = false
  let mut list = false
  let mut cat : Int64 = -1L
  let mut cat_path = ""
  let mut vol : Int32 = 0
  let mut i = 1
  while i < args.length() {
    let a = args[i]
    if a == "-h" || a == "--help" {
      usage = true
    } else if a == "-l" || a == "--list" {
      list = true
    } else if a.has_prefix("--extract=") {
      let spec = a[10:].to_owned()
      let mut colon = -1
      let mut j = 0
      while j < spec.length() {
        if spec[j] == ':' && colon < 0 {
          colon = j
        }
        j = j + 1
      }
      if colon < 0 {
        raise Failure("--extract wants INODE:PATH, got \"{spec}\"")
      }
      cat = parse_inode(spec[0:colon].to_owned())
      cat_path = spec[colon + 1:].to_owned()
      if cat_path == "" {
        raise Failure("--extract wants a path after the colon")
      }
    } else if a.has_prefix("--vol=") {
      vol = parse_inode(a[6:].to_owned()).to_int()
    } else if a.has_prefix("-") {
      raise Failure("unknown option: \{a}")
    } else if path == "" {
      path = a
    } else {
      raise Failure("two file names given: \{path} and \{a}")
    }
    i = i + 1
  }
  { path, usage, list, cat, cat_path, vol, }
}

///|
/// Refuses a volume index the container does not have.
///
/// Extracted from `run` so a test can ask the question directly: `run` writes
/// to stdout and exits the process on failure, which is not something a test
/// can observe. A `--vol` the image does not have used to skip every volume and
/// return unit, so the command exited 0 having done nothing - and with
/// `--extract` produced no file and no message.
fn check_volume(vol : Int32, have : Int32) -> Int32 raise Failure {
  if vol < 0 || vol >= have {
    raise Failure("no volume \{vol}: the container has \{have}")
  }
  vol
}

///|
/// `check_volume` as an `Option`, so a test can ask whether it refused.
fn try_check(vol : Int32, have : Int32) -> Int32? {
  let v = check_volume(vol, have) catch { _ => return None }
  Some(v)
}

///|
/// The message `check_volume` refuses with, or `None` if it accepts.
fn run_check(vol : Int32, have : Int32) -> String? {
  let _ = check_volume(vol, have) catch { e => return Some(e.to_string()) }
  None
}

///|
/// `parse_inode`, as a `Result` so a test can ask whether it refused.
fn try_parse_inode(text : String) -> Int64? {
  let v = parse_inode(text) catch { _ => return None }
  Some(v)
}

///|
/// Parses an inode number given to `--extract`.
///
/// `Int64::from_string` would accept `1_000`, which is a MoonBit literal
/// convention rather than a shell one; digits only is what a command line
/// should take.
fn parse_inode(text : String) -> Int64 raise Failure {
  if text.length() == 0 || text.length() > 18 {
    raise Failure("--extract wants an inode number, got \"{text}\"")
  }
  let mut v : Int64 = 0L
  let mut i = 0
  while i < text.length() {
    let c = text[i]
    if c < '0' || c > '9' {
      raise Failure("--extract wants an inode number, got \"{text}\"")
    }
    v = v * 10L + (c.to_int() - '0'.to_int()).to_int64()
    i = i + 1
  }
  v
}

///|
/// Prints the usage text.
fn usage() -> Unit {
  println("apfsquarry - read an APFS image without mounting it")
  println("")
  println(
    "usage: moon run cmd/main -- [-l] [--extract=INODE:PATH] [--vol=N] <image>",
  )
  println("")
  println("  -l, --list         list every directory entry in the volume")
  println("      --extract=N:P  write the bytes of inode N to file P")
  println("      --vol=N        which volume to read, default 0")
  println("")
  println("Prints the container, its volumes, and for each volume the record")
  println("counts it records. An image may be a bare container or a whole-disk")
  println("image with a GPT in front; the container is located either way.")
}

///|
fn run(
  path : String,
  list : Bool,
  cat : Int64,
  cat_path : String,
  vol : Int32,
) -> Unit raise Error {
  let image = @fs.read_file_to_bytes(path) catch {
    _ => raise Failure("cannot read \{path}")
  }
  println("\{path}: \{image.length()} bytes")
  let container = match locate(image) {
    Ok(c) => c
    Err(msg) => raise Failure(msg)
  }

  println("container at byte \{container.base_block * container.block_size}")
  println("  block size:  \{container.block_size}")
  println("  blocks:      \{container.block_count}")
  println("  next xid:    \{container.next_xid}")
  println("  volumes:     \{container.fs_oids.length()}")
  // A `--vol` the image does not have would otherwise skip every volume and
  // exit 0 having done nothing, which reads as success. With `--extract` that
  // is a silently empty result.
  let _ = check_volume(vol, container.fs_oids.length())
  let mut i = 0
  while i < container.fs_oids.length() {
    // `--cat` answers a question about one volume. Applying it to every volume
    // would concatenate file 22 of volume 0 with file 22 of volume 1, which is
    // not what a caller redirecting stdout wants.
    if cat >= 0L && i != vol {
      i = i + 1
      continue
    }
    match read_volume(container, i) {
      Ok(v) => {
        println("")
        println("volume \{i}: \{v.name}")
        println("  oid:         \{v.oid}")
        println("  files:       \{v.file_count}")
        println("  directories: \{v.dir_count}")
        println("  encrypted:   \{v.encrypted}")
        println("  case-insensitive: \{v.case_insensitive}")
        println("  fs tree oid: \{v.root_tree_oid}")
        if list {
          print_tree(v)
        }
        if cat >= 0L {
          extract_inode(v, cat, cat_path)
        }
      }
      Err(msg) => println("volume \{i}: \{msg}")
    }
    i = i + 1
  }
}

///|
/// Prints every entry in the volume, grouped by parent inode.
///
/// Grouped rather than as a full path tree: APFS stores no paths, only
/// `(parent inode, name)` pairs, and turning those into paths is a walk from
/// the root that the caller can do. Printing the parent makes that possible
/// and keeps the output honest about what the format actually holds.
fn print_tree(v : @lib.Volume) -> Unit {
  let fs = v.file_system() catch {
    e => {
      println("  entries: \{e.to_string()}")
      return
    }
  }
  let entries = fs.entries() catch {
    e => {
      println("  entries: \{e.to_string()}")
      return
    }
  }
  // Both numbers, because they are the two ends of one lookup: the id the
  // volume superblock names and the block the volume's object map answers with.
  println("  fs tree: oid \{fs.root_oid} at block \{fs.root_block}")
  println("  entries: \{entries.length()}")
  for e in entries {
    let kind = match e.kind {
      File => "f"
      Directory => "d"
      Symlink => "l"
      Other(_) => "?"
    }
    println("    \{e.parent}/\{e.name}  \{kind}  inode \{e.file_id}")
  }
}

///|
/// Writes one inode's bytes to a file.
///
/// A symlink is reported rather than written: its target is an xattr, so the
/// data stream is empty and writing an empty file would be indistinguishable
/// from extracting an empty file. A directory is refused for the same reason.
///
/// The bytes go through `write_bytes_to_file`, not through a `String`: on a
/// non-ASCII file, `println` round-trips each byte as a character and the
/// output is longer than the input and different from it. That is the bug this
/// exists to avoid, and it is why `--extract` takes a path instead of writing
/// to stdout.
fn extract_inode(v : @lib.Volume, id : Int64, dest : String) -> Unit {
  let fs = v.file_system() catch {
    e => {
      println("  extract: \{e.to_string()}")
      return
    }
  }
  let ino = fs.inode(id) catch {
    e => {
      println("  extract: \{e.to_string()}")
      return
    }
  }
  if ino.is_symlink() {
    let target = fs.readlink(id) catch {
      e => {
        println("  extract: \{e.to_string()}")
        return
      }
    }
    println("  extract: inode \{id} is a symlink to \{target}, not a file")
    return
  }
  if !ino.is_file() {
    println("  extract: inode \{id} is not a regular file (mode \{ino.mode})")
    return
  }
  let data = fs.read_file(id) catch {
    e => {
      println("  extract: \{e.to_string()}")
      return
    }
  }
  @fs.write_bytes_to_file(dest, data) catch {
    _ => {
      println("  extract: cannot write \{dest}")
      return
    }
  }
  println(
    "  extract: inode \{id} (\{ino.name}) -> \{dest} (\{data.length()} bytes)",
  )
}

///|
/// Locates the container, turning a decode error into a message.
fn locate(image : Bytes) -> Result[@lib.Container, String] {
  let offset = @lib.find_container(image) catch {
    e => return Err(e.to_string())
  }
  let container = @lib.read_container_at(image, offset, 4096L) catch {
    e => return Err(e.to_string())
  }
  Ok(container)
}

///|
/// Reads one volume, turning a decode error into a message.
///
/// A volume that fails to parse is reported and skipped rather than aborting
/// the run: an image with two volumes where one has a damaged superblock
/// should still tell the reader about the other one.
fn read_volume(
  container : @lib.Container,
  index : Int32,
) -> Result[@lib.Volume, String] {
  let v = container.volume(index) catch { e => return Err(e.to_string()) }
  Ok(v)
}

///|
/// Runs the command first in a test, where the point is that it compiles and
/// its argument parsing works.
test "parse_args" {
  let o = parse_args(["moon", "img.dmg"]) catch { _ => fail("should parse") }
  assert_eq(o.path, "img.dmg")
  assert_eq(o.usage, false)
}

///|
test "parse_args rejects two paths" {
  let _ = parse_args(["moon", "a", "b"]) catch { _ => return }
  fail("two paths should be rejected")
}

///|
fn main {
  let args = @env.args()
  let opts = parse_args(args) catch {
    e => {
      println("apfsquarry: \{e}")
      usage()
      return
    }
  }
  if opts.usage || opts.path == "" {
    usage()
    return
  }
  run(opts.path, opts.list, opts.cat, opts.cat_path, opts.vol) catch {
    e => {
      println("apfsquarry: \{e.to_string()}")
      // Exit non-zero so a caller can tell a refused image from a read one.
      // Printing a message and returning 0 is the shape that makes a CI job
      // green when the tool did nothing.
      @env.exit(1)
    }
  }
}

///|
test "no arguments leaves the path empty" {
  // `main` prints the usage text when the path is empty or `--help` was
  // given. What this checks is the parse: an empty path and no help flag.
  // The previous name claimed the usage *was printed*, which the test never
  // observed - the printing is in `main`, which no test drives.
  let o = parse_args(["moon"]) catch {
    _ => fail("an empty argument list is valid")
  }
  assert_eq(o.path, "")
  assert_eq(o.usage, false)
}

///|
test "-h and --help set usage" {
  let a = parse_args(["moon", "-h"]) catch { _ => fail("should parse") }
  assert_eq(a.usage, true)
  let b = parse_args(["moon", "--help"]) catch { _ => fail("should parse") }
  assert_eq(b.usage, true)
}

///|
test "an unknown option is rejected" {
  let _ = parse_args(["moon", "--verbose"]) catch { _ => return }
  fail("--verbose is not an option this command has")
}

///|
test "locate reports a message for something that is not an image" {
  let not_an_image : Bytes = FixedArray::make(8192, b'\x00').unsafe_reinterpret_as_bytes()
  match locate(not_an_image) {
    Ok(_) => fail("zeroes are not an APFS image")
    Err(msg) => assert_true(msg.contains("container"))
  }
}

///|
test "read_volume reports a message for an index past the end" {
  let image = @fs.read_file_to_bytes("internal/fixtures/fresh.raw") catch {
    _ => return
  }
  let container = match locate(image) {
    Ok(c) => c
    Err(_) => return
  }
  match read_volume(container, 99) {
    Ok(_) => fail("there is no hundredth volume")
    Err(msg) => assert_true(msg.length() > 0)
  }
}

///|
test "a real image locates and reads" {
  let image = @fs.read_file_to_bytes("internal/fixtures/fresh.raw") catch {
    _ => return
  }
  let container = match locate(image) {
    Ok(c) => c
    Err(e) => {
      fail("locate: \{e}")
      return
    }
  }
  assert_eq(container.fs_oids.length(), 1)
  match read_volume(container, 0) {
    Ok(v) => assert_eq(v.name, "Fixture")
    Err(e) => fail("read_volume: \{e}")
  }
}

///|
test "extract parses an inode and a path" {
  let o = parse_args(["moon", "--extract=22:/tmp/x.bin", "img.dmg"]) catch {
    _ => fail("should parse")
  }
  assert_eq(o.cat, 22L)
  assert_eq(o.cat_path, "/tmp/x.bin")
  assert_eq(o.path, "img.dmg")
}

///|
test "extract without a colon is refused" {
  let _ = parse_args(["moon", "--extract=22", "img.dmg"]) catch { _ => return }
  fail("--extract needs INODE:PATH")
}

///|
test "extract without a path is refused" {
  let _ = parse_args(["moon", "--extract=22:", "img.dmg"]) catch { _ => return }
  fail("--extract needs a path after the colon")
}

///|
test "an inode number must be digits" {
  // `1e3`, `0x10` and `1_000` are all things a shell user might type and none
  // is an inode number this command accepts. Reading them as one would extract
  // a file nobody asked for.
  for bad in ["1e3", "0x10", "1_000", "-5", ""] {
    let outcome = try_parse_inode(bad)
    match outcome {
      Some(v) => fail("\{bad} parsed as \{v}")
      None => ()
    }
  }
  match try_parse_inode("22") {
    Some(v) => assert_eq(v, 22L)
    None => fail("22 is an inode number")
  }
}

///|
test "extract writes the file's exact bytes to disk" {
  let image = @fs.read_file_to_bytes("internal/fixtures/populated.raw") catch {
    _ => return
  }
  let container = match locate(image) {
    Ok(c) => c
    Err(_) => return
  }
  let v = match read_volume(container, 0) {
    Ok(v) => v
    Err(_) => return
  }
  let dest = "/tmp/apfsquarry-extract-test.bin"
  extract_inode(v, 22L, dest)
  let back = @fs.read_file_to_bytes(dest) catch {
    _ => {
      fail("extract did not write \{dest}")
      return
    }
  }
  // The file is 100000 bytes of random data, so the check has to compare
  // bytes. This compares the written file against the library's own read of
  // the same inode, which is the only thing that can tell "extract wrote what
  // read_file returned" from "extract wrote something the right length" - and
  // the two differ exactly when the write mangles bytes, which is what a
  // string round-trip would do.
  let fs = v.file_system() catch { _ => return }
  let direct = fs.read_file(22L) catch { _ => return }
  assert_eq(back.length(), direct.length())
  assert_eq(back.length(), 100000)
  let mut i = 0
  while i < direct.length() {
    if back[i] != direct[i] {
      fail("extract differs from read_file at byte \{i}")
      @fs.remove_file(dest) catch {
        _ => ()
      }
      return
    }
    i = i + 1
  }
  @fs.remove_file(dest) catch {
    _ => ()
  }
}

///|
test "--vol parses a volume index" {
  let o = parse_args(["moon", "--vol=1", "img.dmg"]) catch {
    _ => fail("should parse")
  }
  assert_eq(o.vol, 1)
  // The default is volume 0, which is the only volume most images have.
  let d = parse_args(["moon", "img.dmg"]) catch { _ => fail("should parse") }
  assert_eq(d.vol, 0)
}

///|
test "a volume index outside the container is refused" {
  // `run` cannot be called from a test: it writes to stdout and calls
  // `env.exit` on failure. The range check is extracted so the decision itself
  // is testable, and the test asserts the message rather than just a boolean -
  // "no volume 5: the container has 1" is what an operator reads.
  let ok = try_check(0, 1)
  match ok {
    Some(v) => assert_eq(v, 0)
    None => fail("volume 0 of 1 was refused")
  }
  let bad = run_check(5, 1)
  match bad {
    Some(msg) => {
      assert_true(msg.contains("no volume 5"))
      assert_true(msg.contains("has 1"))
    }
    None => fail("volume 5 of 1 was accepted")
  }
  // Index 1 of a one-volume container is out of range too, and it is the
  // off-by-one a caller actually hits.
  assert_true(run_check(1, 1) is Some(_))
  assert_true(run_check(-1, 1) is Some(_))
}
