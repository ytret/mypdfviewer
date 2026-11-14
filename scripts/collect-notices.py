#!/usr/bin/env python3
"""Collect installed dependency notices plus missing texts from matching sources.

Source supplements live in SOURCE_DIRECTORY/PACKAGE (qtbase, glib, freetype,
etc.). Libraries are located beside Qt or in DEPENDENCY_LIBRARY_PATHS (colon
separated); nothing is downloaded and unknown dependencies stop packaging.
"""

import argparse
import json
import os
import shutil
import subprocess

from pathlib import Path

MAX_NOTICE_BYTES = 2_000_000
NOTICE_PREFIXES = ("license", "copying", "copyright", "notice", "readme")
NOTICE_NAMES = ("ftl.txt", "gplv2.txt", "qt_attribution.json")

# These installed packages omit full required license texts.
REQUIRED_SOURCE_TEXTS = {
    "qtbase": "LICENSES/LGPL-3.0-only.txt",
    "glib": "LICENSES/LGPL-2.1-or-later.txt",
    "freetype": "docs/FTL.TXT",
}

README_TEXT = (
    "My PDF Viewer dependency notices\n\n"
    "Qt is dynamically linked; its LGPL/GPL license texts and third-party\n"
    "attributions are in qtbase/. Dependency versions and binaries are listed\n"
    "in dependencies.json. Installed package recipes/SBOMs record source URLs\n"
    "and build patches where provided by the toolchain. Source supplements\n"
    "are unmodified notice files from matching upstream source archives.\n\n"
    "This software uses the FreeType Project (https://freetype.org).\n"
    "Qt: https://www.qt.io; sources: https://download.qt.io/archive/qt/\n"
    "GLib: https://download.gnome.org/sources/glib/\n"
    "FreeType: https://download.savannah.gnu.org/releases/freetype/\n\n"
    "This candidate is for personal testing. Public distribution, signing,\n"
    "notarization and an installer remain outside this release.\n"
)


def parse_args():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("bundle", type=Path)
    parser.add_argument("sources", type=Path)
    parser.add_argument("--qtpaths", default="qtpaths")

    return parser.parse_args()


def command_output(*args):
    return subprocess.check_output(args, text=True).strip()


def is_notice_file(relative):
    name = relative.name.lower()

    return name.startswith(NOTICE_PREFIXES) or name in NOTICE_NAMES or "LICENSES" in relative.parts


def notice_files(root):
    for path in root.rglob("*"):
        if not path.is_file() or path.is_symlink():
            continue

        relative = path.relative_to(root)
        if any(p.startswith(".") for p in relative.parts):
            continue
        if not is_notice_file(relative):
            continue
        if path.stat().st_size < MAX_NOTICE_BYTES:
            yield path


def dependency_search_paths(libraries):
    """Qt's library directory, extra prefixes, then Homebrew's keg-only opt."""
    paths = [libraries]
    paths += [
        Path(path) for path in os.environ.get("DEPENDENCY_LIBRARY_PATHS", "").split(":") if path
    ]
    # Homebrew's keg-only dependencies (notably ICU) are not linked into lib/.
    paths += sorted((libraries.parent / "opt").glob("*/lib"))

    return paths


def original_library(binary, search):
    for root in search:
        candidate = root / binary.name
        if candidate.exists():
            return candidate

    raise SystemExit(
        f"Cannot locate original dependency for {binary.name}; set DEPENDENCY_LIBRARY_PATHS"
    )


def package_prefix(original):
    """The Homebrew or Nix prefix that installed the library."""
    resolved = original.resolve()
    for candidate in (resolved, *resolved.parents):
        if (candidate / ".brew").is_dir() or candidate.parent == Path("/nix/store"):
            return candidate

    raise SystemExit(f"Cannot identify dependency prefix: {original}")


def package_name(prefix, formula):
    if formula:
        return formula.stem

    return prefix.name.split("-", 1)[-1].rsplit("-", 1)[0]


def bundled_packages(bundle, search):
    """Map each package name to its prefix, formula, and bundled binaries."""
    packages = {}

    for binary in sorted((bundle / "Contents/Frameworks").iterdir()):
        if binary.is_symlink():
            continue

        original = original_library(binary, search)
        prefix = package_prefix(original)
        formula = next(iter((prefix / ".brew").glob("*.rb")), None)
        package = packages.setdefault(
            package_name(prefix, formula),
            {"prefix": prefix, "binaries": [], "formula": formula},
        )
        package["binaries"].append(binary.name)

    return packages


def copy_notice_files(target, roots):
    """Copy notice files from each root, prefixed by the root's kind."""
    copied = []

    for kind, root in roots.items():
        if not root.is_dir():
            continue

        for path in notice_files(root):
            relative = Path(kind) / path.relative_to(root)
            destination = target / relative
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(path, destination)
            copied.append(str(relative))

    return copied


def check_source_version(name, package, sources):
    """Source supplements must come from the installed package version."""
    index = sources / "source-archives.json"
    if name not in REQUIRED_SOURCE_TEXTS or not package["formula"] or not index.exists():
        return

    url = json.loads(index.read_text())[name]["url"]
    version = package["prefix"].name.split("_", 1)[0]
    if "-" + version not in url:
        raise SystemExit(f"Source notices do not match installed {name} {version}")


def check_required_text(name, target, sources):
    required = REQUIRED_SOURCE_TEXTS.get(name)
    if required and not (target / "source" / required).is_file():
        raise SystemExit(f"Missing {name} source license: {sources / name / required}")


def check_license_found(name, copied, sources):
    for path in copied:
        relative = Path(path)
        if relative.name.lower().startswith(("license", "copying", "ftl")):
            return
        if "LICENSES" in relative.parts:
            return

    raise SystemExit(f"No license text found for {name}; supply {sources / name}")


def copy_package_metadata(package, target):
    """Installed recipe and SBOM record source URLs and build patches."""
    formula = package["formula"]
    if formula:
        shutil.copyfile(formula, target / formula.name)

    for path in package["prefix"].glob("**/*spdx*"):
        if not path.is_file():
            continue

        destination = target / "metadata" / path.relative_to(package["prefix"])
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(path, destination)


def collect_package(name, package, notices, sources):
    """Copy one package's notices and metadata; return its manifest entry."""
    target = notices / name
    copied = copy_notice_files(target, {"installed": package["prefix"], "source": sources / name})

    check_source_version(name, package, sources)
    check_required_text(name, target, sources)
    check_license_found(name, copied, sources)
    copy_package_metadata(package, target)

    return {
        "package": name,
        "installed_version": package["prefix"].name,
        "binaries": package["binaries"],
        "notices": copied,
    }


def write_notice_index(notices, manifest):
    (notices / "dependencies.json").write_text(json.dumps(manifest, indent=2) + "\n")


def copy_source_index(notices, sources):
    index = sources / "source-archives.json"
    if index.exists():
        shutil.copyfile(index, notices / index.name)


def main():
    args = parse_args()
    bundle = args.bundle.resolve()
    libraries = Path(command_output(args.qtpaths, "--query", "QT_INSTALL_LIBS"))
    search = dependency_search_paths(libraries)
    packages = bundled_packages(bundle, search)

    notices = bundle / "Contents/Resources/Notices"
    notices.mkdir(parents=True, exist_ok=False)

    manifest = [
        collect_package(name, package, notices, args.sources)
        for name, package in sorted(packages.items())
    ]
    write_notice_index(notices, manifest)
    copy_source_index(notices, args.sources)
    (notices / "README.txt").write_text(README_TEXT)

    print(f"Included dependency notices for {len(manifest)} packages")


if __name__ == "__main__":
    main()
