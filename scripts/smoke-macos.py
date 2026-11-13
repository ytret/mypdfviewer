#!/usr/bin/env python3
"""Launch a relocated bundle with a clean environment and isolated reading state.

Checks startup, version and loaded code paths, not visual rendering equivalence.
The temporary process is terminated after inspection; user sessions are untouched.
"""

import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("bundle", type=Path)
    parser.add_argument("--manual", type=Path, required=True)
    parser.add_argument("--report", type=Path, required=True)
    args = parser.parse_args()
    env = {
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "HOME": str(Path.home()),
        "TMPDIR": tempfile.gettempdir(),
    }
    with tempfile.TemporaryDirectory(prefix="mypdfviewer-relocated-") as scratch:
        root = Path(scratch)
        bundle = root / args.bundle.name
        subprocess.run(["/usr/bin/ditto", args.bundle.resolve(), bundle], check=True)
        executable = bundle / "Contents/MacOS/mypdfviewer"
        version = subprocess.check_output(
            [executable, "--version"], env=env, cwd=root, text=True
        ).strip()
        print(version, flush=True)
        with (root / "launch.log").open("w+") as log:
            process = subprocess.Popen(
                [executable, "--state-dir", root / "state", args.manual.resolve()],
                env=env,
                cwd=root,
                stdout=log,
                stderr=subprocess.STDOUT,
            )
            try:
                time.sleep(3)
                if process.poll() is not None:
                    log.seek(0)
                    raise SystemExit("Relocated launch exited early: " + log.read())
                loaded = subprocess.check_output(
                    ["/usr/sbin/lsof", "-a", "-p", str(process.pid), "-d", "txt", "-F", "n"],
                    text=True,
                )
                paths = [line[1:] for line in loaded.splitlines() if line.startswith("n/")]
                bad = [
                    p
                    for p in paths
                    if p.startswith(("/nix/store/", "/opt/homebrew/", "/usr/local/"))
                    or str(args.bundle.resolve().parent) + "/" in p
                ]
                if bad:
                    raise SystemExit("Development code loaded: " + "\n".join(bad))
                if not any(str(bundle) in p and "QtCore.framework" in p for p in paths):
                    raise SystemExit("Could not verify the bundled QtCore was loaded")
                log.seek(0)
                args.report.write_text(
                    json.dumps(
                        {
                            "version": version,
                            "relocated_bundle": str(bundle),
                            "environment": env,
                            "survived_startup_seconds": 3,
                            "loaded_code_paths": paths,
                            "startup_log": log.read(),
                            "visual_acceptance": "requires user testing",
                        },
                        indent=2,
                    )
                    + "\n"
                )
                print(
                    "Relocated startup passed; bundled Qt loaded without development paths",
                    flush=True,
                )
            finally:
                if process.poll() is None:
                    process.terminate()
                    try:
                        process.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        process.kill()
                        process.wait()


if __name__ == "__main__":
    main()
