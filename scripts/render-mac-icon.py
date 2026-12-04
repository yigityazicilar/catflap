#!/usr/bin/env python3
"""Render packaging/macos/Catflap.icns from the one canonical artwork.

The Mac app icon is the same cat-and-flap drawing as the Linux icon
(packaging/linux/icons/io.github.yigityazicilar.Catflap.svg); no second logo exists.
Each size is rendered with rsvg-convert and stored as PNG in the modern icns types, which
macOS reads directly. Run it again after the artwork changes and commit the result.

  scripts/render-mac-icon.py [--check]   --check fails when the committed file is stale
"""
import struct
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "packaging/linux/icons/io.github.yigityazicilar.Catflap.svg"
OUTPUT = ROOT / "packaging/macos/Catflap.icns"
# icns type -> pixel size. Retina variants reuse the next size up.
TYPES = [("icp4", 16), ("icp5", 32), ("ic11", 32), ("ic12", 64), ("ic07", 128),
         ("ic13", 256), ("ic08", 256), ("ic14", 512), ("ic09", 512), ("ic10", 1024)]


def render() -> bytes:
    pngs: dict[int, bytes] = {}
    with tempfile.TemporaryDirectory() as temp:
        for size in sorted({size for _, size in TYPES}):
            out = Path(temp) / f"{size}.png"
            subprocess.run(["rsvg-convert", "--keep-aspect-ratio", "-w", str(size), "-h", str(size),
                            "-o", str(out), str(SOURCE)], check=True)
            data = out.read_bytes()
            assert data[:8] == b"\x89PNG\r\n\x1a\n", "rsvg-convert did not write a PNG"
            pngs[size] = data
    body = b"".join(kind.encode() + struct.pack(">I", 8 + len(pngs[size])) + pngs[size] for kind, size in TYPES)
    return b"icns" + struct.pack(">I", 8 + len(body)) + body


def main() -> int:
    data = render()
    if "--check" in sys.argv[1:]:
        if not OUTPUT.exists() or OUTPUT.read_bytes() != data:
            print(f"{OUTPUT.relative_to(ROOT)} is stale; run scripts/render-mac-icon.py", file=sys.stderr)
            return 1
        return 0
    OUTPUT.write_bytes(data)
    print(f"wrote {OUTPUT.relative_to(ROOT)} ({len(data)} bytes)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
