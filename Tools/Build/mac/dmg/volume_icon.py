"""Draws the disk image's icon: the game's round badge on Apple's picture of a drive, over its arrow.

Usage: volume_icon.py <badge.png> <output.icns>. Needs Pillow; dmg.sh supplies it.
The drive comes from the Mac that builds, so Apple's art stays out of the repository.
"""
import subprocess
import sys
import tempfile
from pathlib import Path

from PIL import Image

DRIVE = "/System/Library/Extensions/IOStorageFamily.kext/Contents/Resources/Removable.icns"
BADGE = Path(sys.argv[1])
CENTER, WIDTH = (0.5, 0.45), 0.52  # of the whole picture; the badge covers the arrow and clears the drive's front

icon = Image.open(DRIVE).convert("RGBA").resize((1024, 1024), Image.LANCZOS)
size = round(1024 * WIDTH)
badge = Image.open(BADGE).convert("RGBA").resize((size, size), Image.LANCZOS)
icon.alpha_composite(badge, tuple(round(1024 * c - size / 2) for c in CENTER))
with tempfile.TemporaryDirectory() as folder:
    iconset = Path(folder) / "volume.iconset"
    iconset.mkdir()
    for points in (16, 32, 128, 256, 512):
        for scale, suffix in ((1, ""), (2, "@2x")):
            icon.resize((points * scale,) * 2, Image.LANCZOS).save(iconset / f"icon_{points}x{points}{suffix}.png")
    subprocess.run(["iconutil", "-c", "icns", "-o", sys.argv[2], str(iconset)], check=True)
