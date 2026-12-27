"""Check the compiler actually invoked, as well as its adjacent V library."""
import re
import shutil
import subprocess
import sys
from pathlib import Path


def check(compiler, pin_file):
    pins = re.findall(r"(?m)^\s*(?:V_REF:\s*|V_COMMIT=)([0-9a-f]{40})\s*$",
                      Path(pin_file).read_text())
    if len(pins) != 1:
        raise SystemExit(f"Missing or ambiguous V pin in {pin_file}")
    expected = pins[0]
    binary = shutil.which(compiler)
    if not binary:
        raise SystemExit(f"V compiler not found: {compiler}")
    binary = Path(binary).resolve()
    root = binary.parent
    git = ["git", "-C", str(root)]
    head = subprocess.check_output(git + ["rev-parse", "HEAD"], text=True).strip()
    version = subprocess.check_output([str(binary), "version"], text=True).strip()
    rev = version.split()[-1]
    if (head != expected or not re.fullmatch(r"[0-9a-f]{7,40}", rev)
            or not expected.startswith(rev) or not (root / "vlib").is_dir()):
        raise SystemExit(f"Expected V {expected}, found {version} at {binary}, HEAD {head}")
    subprocess.run(git + ["diff", "--exit-code", "--quiet", "HEAD", "--", "vlib", "cmd/v"], check=True)
    print(f"Verified {version} ({head}) at {binary}")


if __name__ == "__main__":
    check(*sys.argv[1:])
