#!/usr/bin/env python3
"""Write a 1024x1024 RGB PNG (solid dark teal) for a valid iOS AppIcon."""
import struct
import sys
import zlib
from pathlib import Path


def chunk(tag: bytes, data: bytes) -> bytes:
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)


def main() -> None:
    out = Path(sys.argv[1] if len(sys.argv) > 1 else "icon.png")
    out.parent.mkdir(parents=True, exist_ok=True)
    w = h = 1024
    row = b"\x00" + bytes([0x1B, 0x5E, 0x3B]) * w  # filter 0 + RGB
    raw = zlib.compress(row * h, 9)
    png = (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
        + chunk(b"IDAT", raw)
        + chunk(b"IEND", b"")
    )
    out.write_bytes(png)


if __name__ == "__main__":
    main()
