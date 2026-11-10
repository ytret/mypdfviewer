#!/usr/bin/env python3
"""Reject Mach-O dependencies/rpaths outside the bundle and macOS itself."""

import pathlib
import subprocess
import sys

clean = "--clean" in sys.argv[1:]
bundle = pathlib.Path(sys.argv[-1]).resolve()
errors = []
count = 0
for path in bundle.rglob("*"):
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
                if value.startswith("/"):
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
if not count:
    errors.append("No Mach-O binaries found")
if not (bundle / "Contents/PlugIns/platforms/libqcocoa.dylib").exists():
    errors.append("Cocoa platform plugin missing")
if errors:
    sys.exit("\n".join(errors))
print(f"Verified {count} Mach-O files: bundle-local or system dependencies only")
