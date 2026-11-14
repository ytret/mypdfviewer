#!/usr/bin/env python3
"""Reject Mach-O dependencies/rpaths outside the bundle and macOS itself."""

import argparse
import json
import pathlib
import plistlib
import subprocess
import sys

DEPENDENCY_PREFIXES = ("@rpath/", "@loader_path/", "@executable_path/")
RPATH_PREFIXES = ("@loader_path/", "@executable_path/")
SYSTEM_PREFIXES = ("/System/Library/", "/usr/lib/")


def parse_args():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("bundle", type=pathlib.Path)
    parser.add_argument(
        "--clean",
        action="store_true",
        help="normalize development library IDs and rpaths before checking",
    )
    parser.add_argument(
        "--release",
        action="store_true",
        help="also check version metadata, notices, and plugins",
    )

    return parser.parse_args()


def command_output(*args):
    return subprocess.check_output(args, text=True)


def load_commands(path):
    return command_output("/usr/bin/otool", "-l", str(path))


def linked_libraries(path):
    listing = command_output("/usr/bin/otool", "-L", str(path))

    return [line.strip().split(" (", 1)[0] for line in listing.splitlines()[1:]]


def rpath_values(commands):
    """Every LC_RPATH value in `otool -l` output."""
    lines = commands.splitlines()
    for index, line in enumerate(lines):
        if line.strip() != "cmd LC_RPATH":
            continue
        value = lines[index + 2].strip().removeprefix("path ")
        yield value.split(" (offset", 1)[0]


def dependency_roots(path, bundle):
    return {
        "@rpath/": bundle / "Contents/Frameworks",
        "@loader_path/": path.parent,
        "@executable_path/": bundle / "Contents/MacOS",
    }


def is_internal_rpath(value, path, bundle):
    """True when a relative rpath resolves inside the bundle."""
    for prefix in RPATH_PREFIXES:
        if not value.startswith(prefix):
            continue
        root = path.parent if prefix == "@loader_path/" else bundle / "Contents/MacOS"
        return (root / value[len(prefix) :]).resolve().is_relative_to(bundle)

    return False


def library_identity(path, bundle):
    frameworks = bundle / "Contents/Frameworks"
    if path.is_relative_to(frameworks):
        return "@rpath/" + str(path.relative_to(frameworks))

    return "@loader_path/" + path.name


def strip_development_metadata(path, commands, bundle):
    """Normalize the install name and drop rpaths that leave the bundle.

    Some macdeployqt versions leave development rpaths and library IDs behind;
    every runtime dependency is checked again after this pass.
    """
    if "cmd LC_ID_DYLIB" in commands:
        subprocess.run(
            ["/usr/bin/install_name_tool", "-id", library_identity(path, bundle), str(path)],
            check=True,
        )

    for value in rpath_values(commands):
        if is_internal_rpath(value, path, bundle):
            continue
        subprocess.run(
            ["/usr/bin/install_name_tool", "-delete_rpath", value, str(path)], check=True
        )


def dependency_errors(path, bundle):
    relative = path.relative_to(bundle)
    errors = []

    for dependency in linked_libraries(path):
        if not dependency.startswith(DEPENDENCY_PREFIXES + SYSTEM_PREFIXES):
            errors.append(f"{relative}: external dependency {dependency}")

        for prefix, root in dependency_roots(path, bundle).items():
            if not dependency.startswith(prefix):
                continue
            target = root / dependency[len(prefix) :]
            if not target.exists() or not target.resolve().is_relative_to(bundle):
                errors.append(f"{relative}: unresolved dependency {dependency}")

    return errors


def rpath_errors(path, bundle):
    relative = path.relative_to(bundle)
    errors = []

    for value in rpath_values(load_commands(path)):
        if not value.startswith(RPATH_PREFIXES):
            errors.append(f"{relative}: external rpath {value}")
        elif not is_internal_rpath(value, path, bundle):
            errors.append(f"{relative}: escaping rpath {value}")

    return errors


def release_errors(bundle):
    try:
        return release_resource_errors(bundle)
    except (OSError, ValueError, KeyError) as error:
        return [f"Invalid release resources: {error}"]


def release_resource_errors(bundle):
    resources = bundle / "Contents/Resources"
    notices = resources / "Notices"
    errors = []

    info = plistlib.loads((bundle / "Contents/Info.plist").read_bytes())
    if info.get("LSMinimumSystemVersion") != "15.0":
        errors.append("Expected macOS 15.0 deployment target")
    if not info.get("CFBundleShortVersionString") or not info.get("CFBundleGetInfoString"):
        errors.append("Release version metadata missing")

    errors += notice_errors(bundle, notices)
    errors += plugin_errors(bundle, resources)

    return errors


def notice_errors(bundle, notices):
    inventory = json.loads((notices / "dependencies.json").read_text())
    covered = {binary for package in inventory for binary in package["binaries"]}
    actual = {p.name for p in (bundle / "Contents/Frameworks").iterdir() if not p.is_symlink()}
    errors = []

    if covered != actual:
        errors.append("Dependency notice inventory does not match bundled libraries")

    for package in inventory:
        for notice in package["notices"]:
            if not (notices / package["package"] / notice).is_file():
                errors.append(f"Missing notice: {package['package']}/{notice}")

    if not (notices / "qtbase/source/LICENSES/LGPL-3.0-only.txt").is_file():
        errors.append("Qt LGPL license missing")

    return errors


def plugin_errors(bundle, resources):
    errors = []
    if not (resources / "qt.conf").is_file():
        errors.append("Bundled Qt plugin configuration missing")
    if not (bundle / "Contents/PlugIns/styles/libqmacstyle.dylib").is_file():
        errors.append("Native macOS Qt style plugin missing")

    return errors


def is_broken_symlink(path, bundle):
    if not path.is_symlink():
        return False

    return not path.exists() or not path.resolve().is_relative_to(bundle)


def main():
    args = parse_args()
    bundle = args.bundle.resolve()
    errors = []
    count = 0

    for path in bundle.rglob("*"):
        if is_broken_symlink(path, bundle):
            errors.append(f"{path.relative_to(bundle)}: broken or external symlink")
        if not path.is_file() or path.is_symlink():
            continue
        if "Mach-O" not in command_output("/usr/bin/file", "-b", str(path)):
            continue

        count += 1
        if args.clean:
            strip_development_metadata(path, load_commands(path), bundle)
        errors += dependency_errors(path, bundle)
        errors += rpath_errors(path, bundle)

    if not count:
        errors.append("No Mach-O binaries found")
    if not (bundle / "Contents/PlugIns/platforms/libqcocoa.dylib").exists():
        errors.append("Cocoa platform plugin missing")
    if args.release:
        errors += release_errors(bundle)

    if errors:
        sys.exit("\n".join(errors))

    print(f"Verified {count} Mach-O files: bundle-local or system dependencies only")


if __name__ == "__main__":
    main()
