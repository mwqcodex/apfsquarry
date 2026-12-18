#!/usr/bin/env python3
"""Derive two fixtures from `populated.raw` that macOS would never write.

Both exist to reach a check the pristine images cannot:

  two_slots.raw        a container whose second `nx_fs_oid` slot is occupied,
                       so a reader that stops after one slot is caught
  wrong_block_size.raw a container whose `nx_block_size` says 512 while the
                       image is 4096-byte blocks, so the reader's disagreement
                       check is reached rather than the checksum failing first

Neither is a hand-built APFS image. They are real macOS bytes with one field
changed, and the block's Fletcher-64 checksum is recomputed so the only thing
wrong is the thing under test. A crafted fixture with a stale checksum would
be rejected before the interesting check, and the test would pass for the
wrong reason - which is the failure mode this whole exercise is about.

Run via `make_fixtures.sh`; takes the fixtures directory as its only argument.
"""

import struct
import sys
from pathlib import Path

BLOCK = 4096
MOD = 0xFFFFFFFF


def state(words, init=(0, 0)):
    """Fletcher-64 state after folding `words`, reduced mod 2^32-1."""
    s1, s2 = init
    for w in words:
        s1 = (s1 + w) % MOD
        s2 = (s2 + s1) % MOD
    return s1, s2


def fix_block_checksum(block: bytearray) -> bytearray:
    """Rewrite a block's checksum so the block verifies.

    APFS wants the whole block - checksum words included - to fold to zero,
    with the checksum words folded in last. With the body's state at (B1, B2)
    and the two checksum words c0, c1, folding them gives:

        s1 = B1 + c0,  s2 = B2 + s1,  then  s1 + c1,  s2 + (s1 + c1)

    For the result to be zero, the second accumulator has to land on zero
    first: B2 + (B1 + c0) = 0 gives c0 = -(B1 + B2), and then the first
    accumulator needs B1 + c0 + c1 = 0, which with that c0 gives c1 = B2.

    So the stored checksum is (c1, c0) = (B2, -(B1 + B2)) mod 2^32-1 - not
    the "hash it and compare" relationship most checksums have, which is the
    thing this whole file exists to work around.
    """
    block[0:8] = b"\x00" * 8
    words = list(struct.unpack("<%dI" % (len(block) // 4), bytes(block)))
    b1, b2 = state(words[2:])
    c0 = (-b2 - b1) % MOD
    c1 = b2 % MOD
    struct.pack_into("<II", block, 0, c0, c1)
    return block


def verify(block: bytearray) -> bool:
    words = list(struct.unpack("<%dI" % (len(block) // 4), bytes(block)))
    return state(words[0:2], state(words[2:])) == (0, 0)


def container_base(image: bytes) -> int:
    """Byte offset of the container superblock (NXSB) in the image."""
    for off in range(0, len(image) - BLOCK + 1, BLOCK):
        if image[off + 32 : off + 36] == b"NXSB":
            return off
    raise SystemExit("no NXSB found in the source image")


# Offset of `nx_fs_oid[0]` inside `nx_superblock_t`, counting from the start
# of the object. Verified against the byte layout the reader uses.
NX_FS_OID_OFFSET = 184
# Offset of `nx_block_size`, right after the 32-byte header and the magic.
NX_BLOCK_SIZE_OFFSET = 36


def make_two_slots(src: Path, out: Path) -> None:
    image = bytearray(src.read_bytes())
    base = container_base(image)
    oid0 = struct.unpack_from("<Q", image, base + NX_FS_OID_OFFSET)[0]
    if oid0 == 0:
        raise SystemExit("the source container has no volume in slot 0")
    # Fill the next slot with the same oid. The test only asks that both slots
    # are collected; naming the same volume keeps the fixture honest about
    # what it is - one volume, two occupied slots.
    struct.pack_into("<Q", image, base + NX_FS_OID_OFFSET + 8, oid0)
    block = bytearray(image[base : base + BLOCK])
    image[base : base + BLOCK] = fix_block_checksum(block)
    if not verify(bytearray(image[base : base + BLOCK])):
        raise SystemExit("two_slots: checksum did not come out valid")
    out.write_bytes(bytes(image))
    print(f"wrote {out.name} ({len(image)} bytes)")


def make_wrong_block_size(src: Path, out: Path) -> None:
    image = bytearray(src.read_bytes())
    base = container_base(image)
    struct.pack_into("<I", image, base + NX_BLOCK_SIZE_OFFSET, 512)
    block = bytearray(image[base : base + BLOCK])
    image[base : base + BLOCK] = fix_block_checksum(block)
    if not verify(bytearray(image[base : base + BLOCK])):
        raise SystemExit("wrong_block_size: checksum did not come out valid")
    out.write_bytes(bytes(image))
    print(f"wrote {out.name} ({len(image)} bytes)")


def main() -> None:
    if len(sys.argv) != 2:
        raise SystemExit("usage: make_crafted.py <fixtures-dir>")
    out_dir = Path(sys.argv[1])
    src = out_dir / "populated.raw"
    if not src.exists():
        raise SystemExit(f"{src} is missing; run make_populated first")
    make_two_slots(src, out_dir / "two_slots.raw")
    make_wrong_block_size(src, out_dir / "wrong_block_size.raw")


if __name__ == "__main__":
    main()