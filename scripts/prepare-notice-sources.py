#!/usr/bin/env python3
"""Fetch pinned source notices for the Homebrew Qt 6.12.0 release toolchain.

Other toolchains can provide their own matching SOURCE_DIRECTORY/PACKAGE trees
to collect-notices.py. Archives are verified before reading; PDFs are unrelated.
"""

import argparse
import hashlib
import json
import tarfile
import urllib.request

from pathlib import Path

ARCHIVES = {
    "qtbase": (
        "https://download.qt.io/official_releases/qt/6.12/6.12.0/submodules/qtbase-everywhere-src-"
        "6.12.0.tar.xz",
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

NOTICE_PREFIXES = ("license", "copying", "copyright", "notice", "readme")
NOTICE_NAMES = ("ftl.txt", "gplv2.txt", "qt_attribution.json")
CODE_SUFFIXES = (".h", ".c", ".cpp", ".mm", ".cc")


def download(url, archive):
    if archive.exists():
        return

    print(f"Downloading {url}", flush=True)
    with urllib.request.urlopen(url, timeout=60) as response:
        archive.write_bytes(response.read())


def verify(archive, digest):
    if hashlib.sha256(archive.read_bytes()).hexdigest() != digest:
        raise SystemExit(f"SHA-256 mismatch: {archive}")


def is_notice(path):
    return (
        path.name.lower().startswith(NOTICE_PREFIXES)
        or path.name.lower() in NOTICE_NAMES
        or "LICENSES" in path.parts
    )


def is_code(path):
    return path.suffix in CODE_SUFFIXES


def copyright_entry(path, data):
    lines = [
        line.strip()
        for line in data.decode("utf-8", errors="replace").splitlines()
        if "copyright" in line.lower() or "SPDX-License-Identifier:" in line
    ]
    if not lines:
        return None

    return str(path) + "\n" + "\n".join(lines)


def extract(name, archive, destination):
    """Copy one archive's notice files; return its copyright/SPDX entries."""
    entries = []

    with tarfile.open(archive) as tar:
        for member in tar:
            parts = Path(member.name).parts
            if not member.isfile() or len(parts) < 2:
                continue

            # Archives hold a single top-level directory; drop it.
            relative = Path(*parts[1:])
            if ".." in relative.parts or relative.is_absolute():
                raise SystemExit(f"Unsafe archive path: {member.name}")

            notice = is_notice(relative)
            code = is_code(relative)
            if not notice and not code:
                continue

            data = tar.extractfile(member).read()

            if notice:
                target = destination / name / relative
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_bytes(data)

            if code:
                entry = copyright_entry(relative, data)
                if entry:
                    entries.append(entry)

    return entries


def write_copyrights(name, url, entries, destination):
    header = "Source copyright/SPDX inventory (paths refer to the archive below)."
    text = header + "\n" + url + "\n\n" + "\n\n".join(entries) + "\n"

    (destination / name / "COPYRIGHTS.txt").write_text(text)


def write_archive_index(destination):
    index = {name: {"url": url, "sha256": digest} for name, (url, digest) in ARCHIVES.items()}
    (destination / "source-archives.json").write_text(json.dumps(index, indent=2) + "\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", type=Path)
    parser.add_argument("--cache-dir", type=Path)
    args = parser.parse_args()

    destination = args.destination
    destination.mkdir(parents=True, exist_ok=True)

    cache = args.cache_dir or destination / "archives"
    cache.mkdir(parents=True, exist_ok=True)

    for name, (url, digest) in ARCHIVES.items():
        archive = cache / url.rsplit("/", 1)[-1]

        download(url, archive)
        verify(archive, digest)
        entries = extract(name, archive, destination)
        write_copyrights(name, url, entries, destination)

        print(f"Verified and extracted {name} notices", flush=True)

    write_archive_index(destination)


if __name__ == "__main__":
    main()
