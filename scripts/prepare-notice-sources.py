#!/usr/bin/env python3
"""Fetch pinned source notices for the Homebrew Qt 6.12.0 release toolchain.

Other toolchains can provide their own matching SOURCE_DIRECTORY/PACKAGE trees
to collect-notices.py. Archives are verified before reading; PDFs are unrelated.
"""

import argparse
import hashlib
import json
from pathlib import Path
import tarfile
import urllib.request

ARCHIVES = {
    "qtbase": (
        "https://download.qt.io/official_releases/qt/6.12/6.12.0/submodules/qtbase-everywhere-src-6.12.0.tar.xz",
        "a951bd163c7b80fc6b8c88d7668fb56abf91c152373e13c10666763238131307",
    ),
    "glib": (
        "https://download.gnome.org/sources/glib/2.90/glib-2.90.1.tar.xz",
        "93c941aa17d5eb1d53fe838365f29a8b4e539c222a256d974ec8f30fc413e396",
    ),
    "freetype": (
        "https://download.savannah.gnu.org/releases/freetype/freetype-2.15.0.tar.xz",
        "93cd47eb719c325107f2d3cf087d06299e944c3b48a40b55537302304dea1dd5",
    ),
}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", type=Path)
    parser.add_argument("--cache-dir", type=Path)
    args = parser.parse_args()
    args.destination.mkdir(parents=True, exist_ok=True)
    cache = args.cache_dir or args.destination / "archives"
    cache.mkdir(parents=True, exist_ok=True)
    for name, (url, digest) in ARCHIVES.items():
        archive = cache / url.rsplit("/", 1)[-1]
        if not archive.exists():
            print(f"Downloading {url}", flush=True)
            with urllib.request.urlopen(url, timeout=60) as response:
                archive.write_bytes(response.read())
        if hashlib.sha256(archive.read_bytes()).hexdigest() != digest:
            raise SystemExit(f"SHA-256 mismatch: {archive}")
        copyrights = []
        with tarfile.open(archive) as tar:
            for member in tar:
                parts = Path(member.name).parts
                if not member.isfile() or len(parts) < 2:
                    continue
                relative = Path(*parts[1:])
                if ".." in relative.parts or relative.is_absolute():
                    raise SystemExit(f"Unsafe archive path: {member.name}")
                base = relative.name.lower()
                is_notice = (
                    base.startswith(("license", "copying", "copyright", "notice", "readme"))
                    or base in ("ftl.txt", "gplv2.txt", "qt_attribution.json")
                    or "LICENSES" in relative.parts
                )
                is_code = relative.suffix in (".h", ".c", ".cpp", ".mm", ".cc")
                if not is_notice and not is_code:
                    continue
                data = tar.extractfile(member).read()
                if is_notice:
                    dest = args.destination / name / relative
                    dest.parent.mkdir(parents=True, exist_ok=True)
                    dest.write_bytes(data)
                if is_code:
                    lines = [
                        line.strip()
                        for line in data.decode("utf-8", errors="replace").splitlines()
                        if "copyright" in line.lower() or "SPDX-License-Identifier:" in line
                    ]
                    if lines:
                        copyrights.append(str(relative) + "\n" + "\n".join(lines))
        (args.destination / name / "COPYRIGHTS.txt").write_text(
            "Source copyright/SPDX inventory (paths refer to the archive below).\n"
            + url
            + "\n\n"
            + "\n\n".join(copyrights)
            + "\n"
        )
        print(f"Verified and extracted {name} notices", flush=True)
    (args.destination / "source-archives.json").write_text(
        json.dumps(
            {name: {"url": url, "sha256": digest} for name, (url, digest) in ARCHIVES.items()},
            indent=2,
        )
        + "\n"
    )


if __name__ == "__main__":
    main()
