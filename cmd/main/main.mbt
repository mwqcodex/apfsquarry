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
  /// Print each entry's mode, size and extent count alongside its name.
  /// `--list` alone prints name, kind and inode, which is what a directory
  /// record holds; `--long` adds the inode lookup.
  long : Bool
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
  let mut long = false
  let mut vol : Int32 = 0
  let mut i = 1
  while i < args.length() {
    let a = args[i]
    if a == "-h" || a == "--help" {
      usage = true
    } else if a == "-l" || a == "--list" {
      list = true
    } else if a == "--long" {
      long = true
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
  { path, usage, list, cat, cat_path, long, vol, }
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
    "usage: moon run cmd/main -- [-l] [--long] [--extract=INODE:PATH] [--vol=N] <image>",
  )
  println("")
  println("  -l, --list             list every directory entry in the volume")
  println(
    "      --long             with --list, also print mode, size and extents",
  )
  println(
    "      --extract=INODE:PATH  write the bytes of inode INODE to file PATH",
  )
  println("      --vol=N            which volume to read, default 0")
  println("  -h, --help             print this text")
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
  long : Bool,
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
  // A volume that fails to parse is reported and skipped, so one damaged
  // superblock does not hide a healthy sibling. But if *every* volume asked
  // for failed, the command did nothing: printing the error and exiting 0 is
  // what makes a script think the listing succeeded when no entry was ever
  // read. Track it and fail at the end.
  let mut volumes = 0
  let mut unreadable = 0
  let mut i = 0
  while i < container.fs_oids.length() {
    // `--extract` answers a question about one volume. Applying it to every volume
    // would concatenate file 22 of volume 0 with file 22 of volume 1, which is
    // not what a caller redirecting stdout wants.
    if cat >= 0L && i != vol {
      i = i + 1
      continue
    }
    volumes = volumes + 1
    match read_volume(container, i) {
      Ok(v) => {
        println("")
        println("volume \{i}: \{v.name}")
        println("  oid:         \{v.oid}")
        println("  files:       \{v.file_count}")
        println("  directories: \{v.dir_count}")
        println("  encrypted:   \{v.encrypted}")
        println("  case-insensitive: \{v.case_insensitive}")
        println("  formatted by: \{v.formatted_by}")
        println("  incompat:    0x\{@lib.hex64(v.incompatible_features)}")
        println("  fs tree oid: \{v.root_tree_oid}")
        if list {
          print_tree(v, long)
        }
        if cat >= 0L {
          extract_inode(v, cat, cat_path)
        }
      }
      Err(msg) => {
        unreadable = unreadable + 1
        println("volume \{i}: \{msg}")
      }
    }
    i = i + 1
  }
  if volumes > 0 && unreadable == volumes {
    // The message is already on stderr-bound output above; this only carries
    // the exit status.
    raise Failure("no volume could be read")
  }
}

///|
/// Prints every entry in the volume, grouped by parent inode.
///
/// Grouped rather than as a full path tree: APFS stores no paths, only
/// `(parent inode, name)` pairs, and turning those into paths is a walk from
/// the root that the caller can do. Printing the parent makes that possible
/// and keeps the output honest about what the format actually holds.
///
/// A volume whose filesystem tree cannot be read is a failed listing, not an
/// empty one: it raises rather than printing the error and returning. The
/// per-entry inode lookup below still reports `<unreadable>` in place, because
/// one missing inode is damage a listing should surface, not a reason to hide
/// the other entries - but there is no partial answer to "list this tree".
fn print_tree(v : @lib.Volume, long : Bool) -> Unit raise Failure {
  let fs = v.file_system() catch { e => raise Failure(e.to_string()) }
  let entries = fs.entries() catch { e => raise Failure(e.to_string()) }
  // `--long` needs every entry's inode. Asking `fs.inode(id)` per entry is a
  // whole-tree scan per row - 16 seconds for the 2400-file fixture - so the
  // inodes come from one walk into a table instead. It is built only when
  // `--long` is set: a plain listing does not need it.
  let table = if long {
    Some(fs.inodes() catch { e => raise Failure(e.to_string()) })
  } else {
    None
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
    if table is Some(t) {
      // The inode is a second lookup beyond the directory record, and it can
      // fail on its own - a record pointing at an inode that is not in the
      // tree is exactly the sort of damage a listing exists to expose. One
      // unreadable inode is reported in place rather than aborting the
      // listing.
      let ino = match t.get(e.file_id) {
        Some(i) => i
        None => {
          println(
            "    \{e.parent}/\{e.name}  \{kind}  inode \{e.file_id}  <unreadable>",
          )
          continue
        }
      }
      println(
        "    \{e.parent}/\{e.name}  \{kind}  \{octal(ino.mode, 6)}  \{ino.size}  \{ino.extents.length()} ext  inode \{e.file_id}",
      )
    } else {
      println("    \{e.parent}/\{e.name}  \{kind}  inode \{e.file_id}")
    }
  }
}

///|
/// Formats a number in octal, zero-padded to `width`.
///
/// `mode` is only meaningful in octal - `0o100644` is a regular file with
/// `rw-r--r--`, while `33188` says nothing to a reader. There is no format
/// intrinsic here, so this is the loop that does it.
fn octal(value : Int32, width : Int32) -> String {
  if value == 0 {
    return "0"
  }
  let digits = "01234567"
  let out = StringBuilder()
  let mut v = value
  let buf : Array[Int32] = []
  while v > 0 {
    buf.push(v % 8)
    v = v / 8
  }
  let mut pad = width - buf.length()
  while pad > 0 {
    out.write_char(Int32::unsafe_to_char('0'.to_int()))
    pad = pad - 1
  }
  let mut i = buf.length() - 1
  while i >= 0 {
    out.write_char(Int32::unsafe_to_char(digits[buf[i]].to_int()))
    i = i - 1
  }
  out.to_string()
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
fn extract_inode(
  v : @lib.Volume,
  id : Int64,
  dest : String,
) -> Unit raise Failure {
  let fs = v.file_system() catch { e => raise Failure(e.to_string()) }
  let ino = fs.inode(id) catch { e => raise Failure(e.to_string()) }
  if ino.is_symlink() {
    let target = fs.readlink(id) catch { e => raise Failure(e.to_string()) }
    raise Failure("inode \{id} is a symlink to \{target}, not a file")
  }
  if !ino.is_file() {
    raise Failure("inode \{id} is not a regular file (mode \{ino.mode})")
  }
  let data = fs.read_file(id) catch { e => raise Failure(e.to_string()) }
  @fs.write_bytes_to_file(dest, data) catch {
    _ => raise Failure("cannot write \{dest}")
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
      // A bad argument is a failure, not a request for help: `--bogus` printed
      // its error and exited 0, so a script could not tell a mistyped flag
      // from a successful run. Only an explicit `--help` (or no arguments at
      // all, below) exits 0 after printing the usage text.
      println("apfsquarry: \{e}")
      usage()
      @env.exit(1)
    }
  }
  if opts.usage || opts.path == "" {
    usage()
    return
  }
  run(opts.path, opts.list, opts.cat, opts.cat_path, opts.long, opts.vol) catch {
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
    Err(msg) => {
      // A non-empty message is not enough: "cannot read" and "index out of
      // range" are different problems and a caller reading the output needs to
      // know which. The decoder names the field it refused on.
      assert_true(msg.contains("volume index"))
      assert_true(msg.contains("99"))
    }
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

///|
/// Runs `extract_inode`, returning the failure message or `None` on success.
fn try_extract(v : @lib.Volume, id : Int64, dest : String) -> String? {
  let _ = extract_inode(v, id, dest) catch { e => return Some(e.to_string()) }
  None
}

///|
test "extract refuses what it cannot write, rather than printing and moving on" {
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
  // Every one of these used to print a message and return unit, so the command
  // exited 0 after doing nothing. A caller scripting an extraction reads the
  // exit code, not the log.
  let dir = try_extract(v, 2L, "/tmp/apfsquarry-dir-test")
  match dir {
    Some(msg) => assert_true(msg.contains("not a regular file"))
    None => fail("extracting a directory was accepted")
  }
  let link = try_extract(v, 23L, "/tmp/apfsquarry-link-test")
  match link {
    Some(msg) => {
      assert_true(msg.contains("symlink"))
      // The target is worth reporting: it says what to extract instead.
      assert_true(msg.contains("a.txt"))
    }
    None => fail("extracting a symlink was accepted")
  }
  let missing = try_extract(v, 9999L, "/tmp/apfsquarry-missing-test")
  match missing {
    Some(msg) => assert_true(msg.contains("9999"))
    None => fail("extracting a nonexistent inode was accepted")
  }
  let unwritable = try_extract(v, 20L, "/nonexistent-dir/x")
  match unwritable {
    Some(msg) => assert_true(msg.contains("cannot write"))
    None => fail("writing to an unwritable path was accepted")
  }
  // And the success path still works, so the refusals above are not just a
  // function that always fails.
  let ok = try_extract(v, 20L, "/tmp/apfsquarry-ok-test")
  match ok {
    Some(msg) => fail("extracting a.txt failed: \{msg}")
    None => ()
  }
  let back = @fs.read_file_to_bytes("/tmp/apfsquarry-ok-test") catch {
    _ => {
      fail("nothing was written")
      return
    }
  }
  assert_eq(back.length(), 6)
  @fs.remove_file("/tmp/apfsquarry-ok-test") catch {
    _ => ()
  }
}

///|
test "octal formats a mode the way ls does" {
  // `0o40755` is `drwxr-xr-x` and `0o100644` is `-rw-r--r--`; the leading 0 in
  // the printed form is what makes the string read as octal rather than
  // decimal, which is why the width is six and not five.
  assert_eq(octal(0o40755, 6), "040755")
  assert_eq(octal(0o100644, 6), "100644")
  assert_eq(octal(0o120755, 6), "120755")
  // The sticky bit, which is the case a `0o777` mask would drop.
  assert_eq(octal(0o041777, 6), "041777")
  assert_eq(octal(0, 6), "0")
  // A width narrower than the number does not truncate it.
  assert_eq(octal(0o100644, 3), "100644")
}

///|
test "--long is parsed and is independent of --list" {
  let a = parse_args(["moon", "--long", "img.dmg"]) catch {
    _ => fail("should parse")
  }
  assert_eq(a.long, true)
  // `--long` alone is not a listing: `print_tree` is only called for `--list`,
  // so this flag qualifies a listing rather than replacing it.
  assert_eq(a.list, false)
  let both = parse_args(["moon", "-l", "--long", "img.dmg"]) catch {
    _ => fail("should parse")
  }
  assert_eq(both.list, true)
  assert_eq(both.long, true)
  let neither = parse_args(["moon", "img.dmg"]) catch {
    _ => fail("should parse")
  }
  assert_eq(neither.long, false)
}

///|
test "a long listing reads each entry's inode" {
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
  let fs = v.file_system() catch { _ => return }
  let entries = fs.entries() catch { _ => return }
  // What `--long` does per entry: look up the inode and report its mode and
  // size. Every entry must resolve, because a record pointing at a missing
  // inode is damage and this is the pass that would show it.
  let mut checked = 0
  for e in entries {
    let ino = fs.inode(e.file_id) catch {
      err => {
        fail("inode \{e.file_id} for \{e.name}: \{err.to_string()}")
        continue
      }
    }
    assert_eq(ino.id, e.file_id)
    // The kind in the directory record and the mode's type bits are two
    // independent statements about the same thing, and they have to agree.
    let kind_agrees = match e.kind {
      File => ino.is_file()
      Directory => ino.is_directory()
      Symlink => ino.is_symlink()
      Other(_) => true
    }
    if !kind_agrees {
      fail("\{e.name}: record says one kind, mode says another")
    }
    checked = checked + 1
  }
  assert_eq(checked, 12)
}

///|
/// Writes the first `n` bytes of a fixture to a path, for a damaged image.
fn write_prefix(name : String, n : Int32, dest : String) -> Bool {
  let image = @fs.read_file_to_bytes("internal/fixtures/\{name}") catch {
    _ => return false
  }
  let cut = if image.length() < n { image.length() } else { n }
  let part = image[0:cut].to_owned()
  @fs.write_bytes_to_file(dest, part) catch {
    _ => return false
  }
  true
}

///|
/// Runs `run`, turning whatever it raises into the message.
fn try_run(
  path : String,
  list : Bool,
  cat : Int64,
  cat_path : String,
  long : Bool,
  vol : Int32,
) -> String? {
  run(path, list, cat, cat_path, long, vol) catch {
    e => return Some(e.to_string())
  }
  None
}

///|
test "a truncated image exits non-zero instead of printing and returning 0" {
  // `fresh.raw` is 8 MB. At 300000 bytes the container superblock and the
  // volume superblock still parse, but the volume's filesystem tree does not:
  // the block its map names is past the end of what was read. The command
  // printed that error and returned 0, so a script saw success for a listing
  // that produced no entries at all.
  let dest = "/tmp/apfsquarry-truncated.raw"
  if !write_prefix("fresh.raw", 300000, dest) {
    return
  }
  match try_run(dest, true, -1L, "", false, 0) {
    Some(msg) => assert_true(msg.contains("no volume could be read"))
    None => fail("a truncated image returned success")
  }
  @fs.remove_file(dest) catch {
    _ => ()
  }
  // And a whole image still succeeds, so the check above is not a function
  // that always fails.
  match try_run("internal/fixtures/fresh.raw", true, -1L, "", false, 0) {
    Some(msg) => fail("a whole image was refused: \{msg}")
    None => ()
  }
}

///|
/// A mutable copy of an image. The library's fixture-poking helpers live in
/// the root package's tests, which this package cannot see, so the three it
/// needs are repeated here in miniature.
fn mutable_copy(image : Bytes) -> FixedArray[Byte] {
  let out : FixedArray[Byte] = FixedArray::make(image.length(), b'\x00')
  let mut i = 0
  while i < image.length() {
    out[i] = image[i]
    i = i + 1
  }
  out
}

///|
fn poke_u64_at(image : FixedArray[Byte], offset : Int32, v : UInt64) -> Unit {
  let mut i = 0
  while i < 8 {
    image[offset + i] = ((v >> (8 * i)).to_int() & 0xFF).to_byte()
    i = i + 1
  }
}

///|
/// Rewrites the Fletcher-64 checksum of one block in place. Same arithmetic as
/// `refix_checksum_at` in the root package's tests: the stored pair is
/// `(-(b1 + b2), b2) mod 2^32-1`, not the fold result.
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
test "a volume whose tree cannot be read fails the listing" {
  // `print_tree` catches the error from `file_system()` and from `entries()`,
  // and it used to print the message and return, so the command exited 0 over
  // a listing that produced no rows. The message was on screen; the exit code
  // said success.
  //
  // A volume whose `apsb_root_tree_oid` is not in its object map reaches that
  // path without touching anything else: the superblock parses, the volume is
  // returned, and only the tree lookup fails.
  let source = @fs.read_file_to_bytes("internal/fixtures/populated.raw") catch {
    _ => return
  }
  let mutable = mutable_copy(source)
  poke_u64_at(mutable, 143 * 4096 + 136, 0x123456UL)
  // The volume superblock at block 143 is the one the container map answers
  // with; refixing its checksum is what lets the block get as far as the tree
  // lookup rather than failing as damage.
  refix_checksum_at(mutable, 143 * 4096, 4096)
  let dest = "/tmp/apfsquarry-bad-tree.raw"
  @fs.write_bytes_to_file(dest, mutable.unsafe_reinterpret_as_bytes()) catch {
    _ => return
  }
  match try_run(dest, true, -1L, "", false, 0) {
    Some(msg) =>
      assert_true(msg.contains("123456") || msg.contains("no mapping"))
    None => fail("a listing whose tree could not be read returned success")
  }
  @fs.remove_file(dest) catch {
    _ => ()
  }
}
