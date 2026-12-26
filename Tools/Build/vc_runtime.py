#!/usr/bin/env python3
"""Copies the Visual C++ files that the game needs out of Microsoft's installer, without running it.

Usage: vc_runtime.py <vc_redist.x64.exe> <folder>...

The launcher asks players to run that installer unless it finds these files, in the installer's own
version or newer, beside the game. Take them from the installer that Unreal ships: the compiler's own
are older, and the launcher refuses them.
"""

import os
import subprocess
import sys
import tempfile
from pathlib import Path

# msvcp140_2 is only for the launcher's check. onnxruntime needs msvcp140_1.
FILES = ["msvcp140.dll", "msvcp140_1.dll", "msvcp140_2.dll", "vcruntime140.dll", "vcruntime140_1.dll"]


def cabinets(data):
    """The cabinet files inside an installer. Each starts with its signature and holds its own size."""
    at = 0
    while (at := data.find(b"MSCF\0\0\0\0", at)) >= 0:
        size = int.from_bytes(data[at + 8:at + 12], "little")
        if 36 < size <= len(data) - at:
            yield data[at:at + size]
            at += size
        else:
            at += 4


def unpack(cabinet, folder):
    # Windows' own tar reads cabinets. Git Bash puts another tar first on PATH.
    tar = Path(os.environ["SystemRoot"], "System32/tar.exe") if os.name == "nt" else "tar"
    folder.mkdir()
    source = folder.with_suffix(".cab")
    source.write_bytes(cabinet)
    subprocess.run([tar, "-xf", source, "-C", folder], check=True)
    return sorted(folder.iterdir())


def main():
    installer, *targets = map(Path, sys.argv[1:])
    if not targets:
        sys.exit(__doc__)
    found = {}
    with tempfile.TemporaryDirectory() as work:
        for i, outer in enumerate(cabinets(installer.read_bytes())):
            for j, part in enumerate(unpack(outer, Path(work, f"{i}"))):
                data = part.read_bytes()
                if data[:4] != b"MSCF":
                    continue
                for file in unpack(data, Path(work, f"{i}-{j}")):
                    name = file.name.lower().removesuffix("_amd64")
                    if name in FILES and name != file.name.lower():
                        found[name] = file.read_bytes()
    if missing := set(FILES) - set(found):
        sys.exit(f"{installer} does not hold {', '.join(sorted(missing))}")
    for target in targets:
        for name, data in found.items():
            (target / name).write_bytes(data)


if __name__ == "__main__":
    main()
