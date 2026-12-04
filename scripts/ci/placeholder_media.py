#!/usr/bin/env python3
"""Write placeholder media so PR builds need no access to the private media repository.

PR workflows run code controlled by the PR author, so they must never receive the media App signing key. Only
release builds from protected refs check out the real media submodule.
"""
import base64
import struct
import sys
import zlib
from pathlib import Path


def png(width: int, height: int) -> bytes:
    def chunk(kind: bytes, data: bytes) -> bytes:
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

    rows = b"".join(b"\x00" + b"\x20\x40\x60" * width for _ in range(height))
    header = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b"")


GIF = base64.b64decode("R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7")

FILES = {
    "media/Logo/appicon.png": png(512, 512),
    "media/Logo/appbanner_GP_1280x720.png": png(1280, 720),
    "media/Video/Logo text in right.gif": GIF,
    "media/Video/Logo text in bottom.gif": GIF,
}


def main(root: Path) -> int:
    for relative, data in FILES.items():
        target = root / relative
        if target.exists():
            print(f"refusing to overwrite {relative}", file=sys.stderr)
            return 1
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(data)
        print(f"placeholder {relative}")
    return 0


if __name__ == "__main__":
    sys.exit(main(Path(sys.argv[1] if len(sys.argv) > 1 else ".")))
