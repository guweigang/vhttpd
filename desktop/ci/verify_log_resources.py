#!/usr/bin/env python3
"""Run the instrumented Workbench with two isolated projects."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
import time


def verify(executable, output):
    output.mkdir(parents=True)
    projects = []
    for index in range(2):
        path = output / f"fixture-{index}"
        path.mkdir()
        config = path / "vhttpd.toml"
        config.write_text('version = 2\n', encoding="utf-8")
        projects.append(dict(name=f"Log Fixture {index}", workdir=str(path), config_path=str(config)))
    (output / "projects.json").write_text(json.dumps(projects), encoding="utf-8")
    (output / "language.json").write_text('{"language":"en"}', encoding="utf-8")
    env = dict(os.environ, VHTTPD_DESKTOP_DATA_DIR=str(output),
               VHTTPD_DESKTOP_REGISTRY=str(output / "projects.json"),
               VHTTPD_WORKBENCH_LOG_REGRESSION=str(output))
    with (output / "workbench.log").open("w", encoding="utf-8") as log:
        process = subprocess.Popen([str(executable)], cwd=executable.parent, env=env,
                                   stdout=log, stderr=subprocess.STDOUT)
        try:
            if sys.platform == "win32":
                deadline = time.monotonic() + 25
                while not (output / "drag-ready").exists():
                    if process.poll() is not None or time.monotonic() > deadline:
                        raise RuntimeError("Workbench never displayed the native live log")
                    time.sleep(0.1)
                subprocess.run(["pwsh", "-NoProfile", "-File",
                                str(Path(__file__).with_name("verify_windows_log_drag.ps1")),
                                "-ProcessId", str(process.pid), "-OutputDirectory", str(output)],
                               check=True, timeout=25)
            if process.wait(timeout=100) != 0 or not (output / "passed").is_file():
                raise RuntimeError("Workbench log resource regression failed")
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()
            print((output / "workbench.log").read_text(encoding="utf-8", errors="replace"))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("executable", type=Path)
    parser.add_argument("output", type=Path)
    options = parser.parse_args()
    verify(options.executable.resolve(), options.output.resolve())
