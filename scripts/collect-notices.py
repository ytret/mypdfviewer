#!/usr/bin/env python3
"""Collect installed dependency notices plus missing texts from matching sources.

Source supplements live in SOURCE_DIRECTORY/PACKAGE (qtbase, glib, freetype,
etc.). Libraries are located beside Qt or in DEPENDENCY_LIBRARY_PATHS (colon
separated); nothing is downloaded and unknown dependencies stop packaging.
"""

import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess


def output(*args):
    return subprocess.check_output(args, text=True).strip()


def notice_files(root):
    for path in root.rglob("*"):
        if not path.is_file() or path.is_symlink():
            continue
        relative = path.relative_to(root)
        if any(p.startswith(".") for p in relative.parts):
            continue
        name = path.name.lower()
        if (
            name.startswith(("license", "copying", "copyright", "notice", "readme"))
            or name in ("ftl.txt", "gplv2.txt", "qt_attribution.json")
            or "LICENSES" in relative.parts
        ):
            if path.stat().st_size < 2_000_000:
                yield path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("bundle", type=Path)
    parser.add_argument("sources", type=Path)
    parser.add_argument("--qtpaths", default="qtpaths")
    args = parser.parse_args()
    bundle = args.bundle.resolve()
    libraries = Path(output(args.qtpaths, "--query", "QT_INSTALL_LIBS"))
    search = [libraries] + [
        Path(p) for p in os.environ.get("DEPENDENCY_LIBRARY_PATHS", "").split(":") if p
    ]
    # Homebrew's keg-only dependencies (notably ICU) are not linked into lib/.
    search += sorted((libraries.parent / "opt").glob("*/lib"))
    destination = bundle / "Contents/Resources/Notices"
    destination.mkdir(parents=True, exist_ok=False)
    packages = {}
    for binary in sorted((bundle / "Contents/Frameworks").iterdir()):
        if binary.is_symlink():
            continue
        original = next((p / binary.name for p in search if (p / binary.name).exists()), None)
        if original is None:
            raise SystemExit(
                f"Cannot locate original dependency for {binary.name}; set DEPENDENCY_LIBRARY_PATHS"
            )
        resolved = original.resolve()
        prefix = next(
            (
                p
                for p in (resolved, *resolved.parents)
                if (p / ".brew").is_dir() or p.parent == Path("/nix/store")
            ),
            None,
        )
        if prefix is None:
            raise SystemExit(f"Cannot identify dependency prefix: {original}")
        formula = next(iter((prefix / ".brew").glob("*.rb")), None)
        name = formula.stem if formula else prefix.name.split("-", 1)[-1].rsplit("-", 1)[0]
        package = packages.setdefault(name, {"prefix": prefix, "binaries": [], "formula": formula})
        package["binaries"].append(binary.name)

    manifest = []
    for name, package in sorted(packages.items()):
        target = destination / name
        roots = {"installed": package["prefix"], "source": args.sources / name}
        copied = []
        for kind, root in roots.items():
            if not root.is_dir():
                continue
            for path in notice_files(root):
                relative = Path(kind) / path.relative_to(root)
                dest = target / relative
                dest.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(path, dest)
                copied.append(str(relative))
        # These installed packages omit full required license texts.
        required = {
            "qtbase": "LICENSES/LGPL-3.0-only.txt",
            "glib": "LICENSES/LGPL-2.1-or-later.txt",
            "freetype": "docs/FTL.TXT",
        }
        archive_manifest = args.sources / "source-archives.json"
        if name in required and package["formula"] and archive_manifest.exists():
            upstream = json.loads(archive_manifest.read_text())[name]["url"]
            version = package["prefix"].name.split("_", 1)[0]
            if "-" + version not in upstream:
                raise SystemExit(f"Source notices do not match installed {name} {version}")
        if name in required and not (target / "source" / required[name]).is_file():
            raise SystemExit(
                f"Missing {name} source license: {args.sources / name / required[name]}"
            )
        if not any(
            Path(p).name.lower().startswith(("license", "copying", "ftl"))
            or "LICENSES" in Path(p).parts
            for p in copied
        ):
            raise SystemExit(f"No license text found for {name}; supply {args.sources / name}")
        formula = package["formula"]
        if formula:
            shutil.copyfile(formula, target / formula.name)
        sbom_files = list(package["prefix"].glob("**/*spdx*"))
        for path in sbom_files:
            if path.is_file():
                dest = target / "metadata" / path.relative_to(package["prefix"])
                dest.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(path, dest)
        manifest.append(
            {
                "package": name,
                "installed_version": package["prefix"].name,
                "binaries": package["binaries"],
                "notices": copied,
            }
        )
    (destination / "dependencies.json").write_text(json.dumps(manifest, indent=2) + "\n")
    archive_manifest = args.sources / "source-archives.json"
    if archive_manifest.exists():
        shutil.copyfile(archive_manifest, destination / archive_manifest.name)
    (destination / "README.txt").write_text(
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
    print(f"Included dependency notices for {len(manifest)} packages")


if __name__ == "__main__":
    main()
