#!/usr/bin/env python3
"""Build the macOS app from the current worktree and package it.

Configures and builds a Release binary with tests disabled, deploys Qt with the
pinned notice sources, ad-hoc signs the bundle, and verifies its dependencies.
Runs no tests, launches nothing, and never commits or tags Git.
"""

import argparse
from pathlib import Path
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parent.parent


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build-dir", type=Path, default=ROOT / "build-macos")
    parser.add_argument(
        "--output",
        type=Path,
        help="Bundle path; defaults to <build-dir>/My PDF Viewer.app",
    )
    parser.add_argument(
        "--notice-sources", type=Path, default=ROOT / "build-notice-sources"
    )
    parser.add_argument(
        "--qt-prefix", type=Path, help="CMAKE_PREFIX_PATH for the selected Qt toolchain"
    )
    parser.add_argument("--version", default="v3")
    parser.add_argument("--build-number", type=int, default=15)
    args = parser.parse_args()
    if args.build_number < 1:
        parser.error("Build number must be positive")
    if sys.platform != "darwin":
        parser.error("Packaging requires macOS")
    build = args.build_dir.resolve()
    notice_sources = args.notice_sources.resolve()
    if not notice_sources.is_dir():
        parser.error(
            f"Notice source directory does not exist: {notice_sources}; "
            "run scripts/prepare-notice-sources.py first"
        )
    bundle = (args.output or build / "My PDF Viewer.app").resolve()
    if bundle.exists():
        shutil.rmtree(bundle)

    def run(*command):
        print(f"{command[0]}: {' '.join(map(str, command[1:]))}", flush=True)
        subprocess.run(list(map(str, command)), cwd=ROOT, check=True)

    configure = [
        "cmake",
        "-S",
        ROOT,
        "-B",
        build,
        "-DCMAKE_BUILD_TYPE=Release",
        "-DBUILD_TESTING=OFF",
        f"-DMYPDFVIEWER_VERSION={args.version}",
        f"-DMYPDFVIEWER_BUILD_NUMBER={args.build_number}",
    ]
    if args.qt_prefix:
        configure.append(f"-DCMAKE_PREFIX_PATH={args.qt_prefix.resolve()}")
    run(*configure)
    run("cmake", "--build", build, "--parallel")
    run(ROOT / "scripts/package-macos.sh", build, bundle, notice_sources)
    print(f"App bundle: {bundle}")


if __name__ == "__main__":
    main()
