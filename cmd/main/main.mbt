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
}

///|
/// Parses the argument list.
fn parse_args(args : Array[String]) -> Options raise Error {
  let mut path = ""
  let mut usage = false
  let mut i = 1
  while i < args.length() {
    let a = args[i]
    if a == "-h" || a == "--help" {
      usage = true
    } else if a.has_prefix("-") {
      raise Failure("unknown option: \{a}")
    } else if path == "" {
      path = a
    } else {
      raise Failure("two file names given: \{path} and \{a}")
    }
    i = i + 1
  }
  { path, usage, }
}

///|
/// Prints the usage text.
fn usage() -> Unit {
  println("apfsquarry - read an APFS image without mounting it")
  println("")
  println("usage: moon run cmd/main -- <image>")
  println("")
  println("Prints the container, its volumes, and for each volume the record")
  println("counts it records. An image may be a bare container or a whole-disk")
  println("image with a GPT in front; the container is located either way.")
}

///|
fn run(path : String) -> Unit raise Error {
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
  let mut i = 0
  while i < container.fs_oids.length() {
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
      }
      Err(msg) => println("volume \{i}: \{msg}")
    }
    i = i + 1
  }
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
  run(opts.path) catch {
    e => println("apfsquarry: \{e.to_string()}")
  }
}
