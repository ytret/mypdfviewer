#!/usr/bin/env python3
"""Build, test and archive a standalone macOS release. Never tags Git."""

import argparse
import datetime
import hashlib
import json
import os
from pathlib import Path
import platform
import plistlib
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parent.parent


def capture(*command):
    return subprocess.check_output(command, cwd=ROOT, text=True).strip()


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build-dir", type=Path, default=ROOT / "build-v2")
    parser.add_argument("--output-dir", type=Path, default=ROOT / "build-release/v2")
    parser.add_argument("--notice-sources", type=Path, required=True)
    parser.add_argument(
        "--manual", type=Path, required=True, help="Readable copy of the supplied ARM manual"
    )
    parser.add_argument(
        "--qt-prefix", type=Path, help="CMAKE_PREFIX_PATH for the selected Qt toolchain"
    )
    parser.add_argument("--version", default="v2")
    parser.add_argument("--build-number", type=int, default=14)
    args = parser.parse_args()
    if args.build_number < 1:
        parser.error("Build number must be positive")
    if sys.platform != "darwin":
        parser.error("Release packaging requires macOS")
    manual = args.manual.resolve(strict=True)
    original_hash = sha256(manual)
    if not args.notice_sources.is_dir():
        parser.error("Notice source directory does not exist")
    build = args.build_dir.resolve()
    output = args.output_dir.resolve()
    output.mkdir(parents=True, exist_ok=False)
    logs = output / "logs"
    logs.mkdir()
    env = os.environ.copy()
    env["MYPDFVIEWER_TEST_PDF"] = str(manual)

    def run(name, command):
        print(f"{name}: {' '.join(map(str, command))}", flush=True)
        with (logs / (name + ".log")).open("w") as log:
            result = subprocess.run(
                list(map(str, command)), cwd=ROOT, env=env, stdout=log, stderr=subprocess.STDOUT
            )
        if result.returncode:
            raise SystemExit(f"{name} failed; see {logs / (name + '.log')}")

    configure = [
        "cmake",
        "-S",
        ROOT,
        "-B",
        build,
        "-DCMAKE_BUILD_TYPE=Release",
        "-DBUILD_TESTING=ON",
        "-DMYPDFVIEWER_ENABLE_INTERACTIVE_TESTS=ON",
        f"-DMYPDFVIEWER_VERSION={args.version}",
        f"-DMYPDFVIEWER_BUILD_NUMBER={args.build_number}",
    ]
    if args.qt_prefix:
        configure.append(f"-DCMAKE_PREFIX_PATH={args.qt_prefix.resolve()}")
    run("configure", configure)
    run("build", ["cmake", "--build", build, "--parallel"])
    run(
        "tests",
        ["ctest", "--test-dir", build, "--output-on-failure", "--output-junit", logs / "tests.xml"],
    )
    run(
        "large-document",
        [
            build / "adapter_test",
            "largeDocumentAcceptance",
            "largeDocumentLifecycle",
            "scrollingPixels",
            "fastInvertedScrolling",
            "invertedPageTransitions",
        ],
    )
    run(
        "sustained-scroll",
        [
            build / "adapter_test",
            "scrollingBetweenSwipes",
            "scrollingAcrossPageGap",
            "scrollingPastPrefetchedPages",
            "sustainedScrolling",
        ],
    )
    if sha256(manual) != original_hash:
        raise SystemExit("Source manual hash changed")
    bundle = output / "My PDF Viewer.app"
    run(
        "package", [ROOT / "scripts/package-macos.sh", build, bundle, args.notice_sources.resolve()]
    )
    run(
        "relocated-launch",
        [
            sys.executable,
            ROOT / "scripts/smoke-macos.py",
            bundle,
            "--manual",
            manual,
            "--report",
            output / "relocated-launch.json",
        ],
    )
    shutil.copyfile(ROOT / "docs/guides/release-checklist.md", output / "TESTING.md")
    info = plistlib.loads((bundle / "Contents/Info.plist").read_bytes())
    paths = capture("git", "ls-files", "--cached", "--others", "--exclude-standard", "-z").split(
        "\0"
    )
    source_hashes = {p: sha256(ROOT / p) for p in paths if p and (ROOT / p).is_file()}
    manifest = {
        "version": args.version,
        "created_utc": datetime.datetime.now(datetime.timezone.utc).isoformat(),
        "git_revision": capture("git", "rev-parse", "HEAD"),
        "git_status": capture("git", "status", "--porcelain"),
        "source_sha256": source_hashes,
        "host": platform.platform(),
        "architecture": platform.machine(),
        "cmake": capture("cmake", "--version").splitlines()[0],
        "bundle_info": info,
        "source_manual": {
            "name": manual.name,
            "sha256_before": original_hash,
            "sha256_after": sha256(manual),
        },
        "automated_checks": "passed; see logs/",
        "user_visual_acceptance": "pending",
        "bundle_sha256": {
            str(p.relative_to(bundle)): sha256(p)
            for p in sorted(bundle.rglob("*"))
            if p.is_file() and not p.is_symlink()
        },
    }
    (output / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
    archive = output / f"MyPDFViewer-{args.version}-macOS-{platform.machine()}.zip"
    run(
        "archive",
        ["/usr/bin/ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", bundle, archive],
    )
    (output / "SHA256SUMS").write_text(
        f"{sha256(archive)}  {archive.name}\n{sha256(output / 'manifest.json')}  manifest.json\n"
    )
    print(f"Packaged app: {bundle}\nArchive: {archive}")


if __name__ == "__main__":
    main()
