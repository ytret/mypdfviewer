#!/usr/bin/env python3
"""Launch a relocated bundle with a clean environment and isolated reading state.

Checks startup, version and loaded code paths, not visual rendering equivalence.
The temporary process is terminated after inspection; user sessions are untouched.
"""

import argparse
import json
import subprocess
import tempfile
import time

from pathlib import Path

PROBE_SECONDS = 3
DEVELOPMENT_PREFIXES = ("/nix/store/", "/opt/homebrew/", "/usr/local/")


def clean_environment():
    """Environment without Qt, DYLD, or Nix settings."""
    return {
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "HOME": str(Path.home()),
        "TMPDIR": tempfile.gettempdir(),
    }


def relocate(source, scratch):
    """Copy the bundle out of its build location; return the copy."""
    target = scratch / source.name
    subprocess.run(["/usr/bin/ditto", source.resolve(), target], check=True)

    return target


def read_version(executable, root, env):
    return subprocess.check_output([executable, "--version"], env=env, cwd=root, text=True).strip()


def start(executable, root, manual, env, log):
    return subprocess.Popen(
        [executable, "--state-dir", root / "state", manual.resolve()],
        env=env,
        cwd=root,
        stdout=log,
        stderr=subprocess.STDOUT,
    )


def loaded_paths(pid):
    listing = subprocess.check_output(
        ["/usr/sbin/lsof", "-a", "-p", str(pid), "-d", "txt", "-F", "n"], text=True
    )

    return [line[1:] for line in listing.splitlines() if line.startswith("n/")]


def development_paths(paths, source_bundle):
    """Loaded files that come from a toolchain prefix or the original bundle."""
    original = str(source_bundle.resolve().parent) + "/"

    return [path for path in paths if path.startswith(DEVELOPMENT_PREFIXES) or original in path]


def check_startup(process, log, bundle, source_bundle):
    """Wait out the probe window and confirm the copy runs on its own."""
    time.sleep(PROBE_SECONDS)

    if process.poll() is not None:
        log.seek(0)
        raise SystemExit("Relocated launch exited early: " + log.read())

    paths = loaded_paths(process.pid)

    bad = development_paths(paths, source_bundle)
    if bad:
        raise SystemExit("Development code loaded: " + "\n".join(bad))

    if not any(str(bundle) in path and "QtCore.framework" in path for path in paths):
        raise SystemExit("Could not verify the bundled QtCore was loaded")

    return paths


def write_report(report, version, bundle, env, paths, log):
    log.seek(0)
    report.write_text(
        json.dumps(
            {
                "version": version,
                "relocated_bundle": str(bundle),
                "environment": env,
                "survived_startup_seconds": PROBE_SECONDS,
                "loaded_code_paths": paths,
                "startup_log": log.read(),
                "visual_acceptance": "requires user testing",
            },
            indent=2,
        )
        + "\n"
    )


def stop(process):
    if process.poll() is not None:
        return

    process.terminate()
    try:
        process.wait(timeout=5)
    except subprocess.TimeoutExpired:
        process.kill()
        process.wait()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("bundle", type=Path)
    parser.add_argument("--manual", type=Path, required=True)
    parser.add_argument("--report", type=Path, required=True)
    args = parser.parse_args()

    env = clean_environment()

    with tempfile.TemporaryDirectory(prefix="mypdfviewer-relocated-") as scratch:
        root = Path(scratch)
        bundle = relocate(args.bundle, root)
        executable = bundle / "Contents/MacOS/mypdfviewer"

        version = read_version(executable, root, env)
        print(version, flush=True)

        with (root / "launch.log").open("w+") as log:
            process = start(executable, root, args.manual, env, log)
            try:
                paths = check_startup(process, log, bundle, args.bundle)
                write_report(args.report, version, bundle, env, paths, log)
                print(
                    "Relocated startup passed; bundled Qt loaded without development paths",
                    flush=True,
                )
            finally:
                stop(process)


if __name__ == "__main__":
    main()
