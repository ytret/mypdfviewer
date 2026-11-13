#!/usr/bin/env python3
"""Reject Mach-O dependencies/rpaths outside the bundle and macOS itself."""

import pathlib
import json
import plistlib
import subprocess
import sys

clean = "--clean" in sys.argv[1:]
release = "--release" in sys.argv[1:]
bundle = pathlib.Path(sys.argv[-1]).resolve()
errors = []
count = 0
for path in bundle.rglob("*"):
    if path.is_symlink() and (not path.exists() or not path.resolve().is_relative_to(bundle)):
        errors.append(f"{path.relative_to(bundle)}: broken or external symlink")
    if not path.is_file() or path.is_symlink():
        continue
    kind = subprocess.check_output(["/usr/bin/file", "-b", str(path)], text=True)
    if "Mach-O" not in kind:
        continue
    count += 1
    commands = subprocess.check_output(["/usr/bin/otool", "-l", str(path)], text=True)
    if clean:
        # Some macdeployqt versions leave development rpaths and library IDs.
        # All runtime dependencies are checked below after removing them.
        if "cmd LC_ID_DYLIB" in commands:
            frameworks = bundle / "Contents/Frameworks"
            identity = (
                "@rpath/" + str(path.relative_to(frameworks))
                if path.is_relative_to(frameworks)
                else "@loader_path/" + path.name
            )
            subprocess.run(["/usr/bin/install_name_tool", "-id", identity, str(path)], check=True)
        load_lines = commands.splitlines()
        for i, line in enumerate(load_lines):
            if line.strip() == "cmd LC_RPATH":
                value = load_lines[i + 2].strip().removeprefix("path ").split(" (offset", 1)[0]
                # Deployment tools can also leave relative paths that escape
                # the bundle (not just absolute build/toolchain paths).
                internal = False
                for prefix, root in (
                    ("@loader_path/", path.parent),
                    ("@executable_path/", bundle / "Contents/MacOS"),
                ):
                    if value.startswith(prefix):
                        internal = (root / value[len(prefix) :]).resolve().is_relative_to(bundle)
                if not internal:
                    subprocess.run(
                        ["/usr/bin/install_name_tool", "-delete_rpath", value, str(path)],
                        check=True,
                    )
    linked = subprocess.check_output(["/usr/bin/otool", "-L", str(path)], text=True)
    for line in linked.splitlines()[1:]:
        dependency = line.strip().split(" (", 1)[0]
        if not dependency.startswith(
            ("@rpath/", "@loader_path/", "@executable_path/", "/System/Library/", "/usr/lib/")
        ):
            errors.append(f"{path.relative_to(bundle)}: external dependency {dependency}")
        roots = {
            "@rpath/": bundle / "Contents/Frameworks",
            "@loader_path/": path.parent,
            "@executable_path/": bundle / "Contents/MacOS",
        }
        for prefix, root in roots.items():
            if dependency.startswith(prefix):
                target = root / dependency[len(prefix) :]
                if not target.exists() or not target.resolve().is_relative_to(bundle):
                    errors.append(f"{path.relative_to(bundle)}: unresolved dependency {dependency}")
    commands = subprocess.check_output(["/usr/bin/otool", "-l", str(path)], text=True)
    lines = commands.splitlines()
    for i, line in enumerate(lines):
        if line.strip() == "cmd LC_RPATH":
            value = lines[i + 2].strip().removeprefix("path ").split(" (offset", 1)[0]
            if not value.startswith(("@loader_path/", "@executable_path/")):
                errors.append(f"{path.relative_to(bundle)}: external rpath {value}")
            else:
                root = (
                    path.parent if value.startswith("@loader_path/") else bundle / "Contents/MacOS"
                )
                target = root / value.split("/", 1)[1]
                if not target.resolve().is_relative_to(bundle):
                    errors.append(f"{path.relative_to(bundle)}: escaping rpath {value}")
if not count:
    errors.append("No Mach-O binaries found")
if not (bundle / "Contents/PlugIns/platforms/libqcocoa.dylib").exists():
    errors.append("Cocoa platform plugin missing")
if release:
    resources = bundle / "Contents/Resources"
    try:
        info = plistlib.loads((bundle / "Contents/Info.plist").read_bytes())
        if info.get("LSMinimumSystemVersion") != "15.0":
            errors.append("Expected macOS 15.0 deployment target")
        if not info.get("CFBundleShortVersionString") or not info.get("CFBundleGetInfoString"):
            errors.append("Release version metadata missing")
        notices = resources / "Notices"
        inventory = json.loads((notices / "dependencies.json").read_text())
        covered = {binary for package in inventory for binary in package["binaries"]}
        actual = {p.name for p in (bundle / "Contents/Frameworks").iterdir() if not p.is_symlink()}
        if covered != actual:
            errors.append("Dependency notice inventory does not match bundled libraries")
        for package in inventory:
            for notice in package["notices"]:
                if not (notices / package["package"] / notice).is_file():
                    errors.append(f"Missing notice: {package['package']}/{notice}")
        if not (notices / "qtbase/source/LICENSES/LGPL-3.0-only.txt").is_file():
            errors.append("Qt LGPL license missing")
        if not (resources / "qt.conf").is_file():
            errors.append("Bundled Qt plugin configuration missing")
        if not (bundle / "Contents/PlugIns/styles/libqmacstyle.dylib").is_file():
            errors.append("Native macOS Qt style plugin missing")
    except (OSError, ValueError, KeyError) as error:
        errors.append(f"Invalid release resources: {error}")
if errors:
    sys.exit("\n".join(errors))
print(f"Verified {count} Mach-O files: bundle-local or system dependencies only")
