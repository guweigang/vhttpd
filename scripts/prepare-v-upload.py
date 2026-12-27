"""Stage private V modules for streaming proxy request bodies."""

import hashlib
import pathlib
import shutil
import subprocess
import tempfile

root = pathlib.Path(__file__).resolve().parents[1]
compiler = shutil.which("v")
if compiler is None:
    raise SystemExit("V compiler not found")
source = pathlib.Path(compiler).resolve().parent / "vlib"
if not source.is_dir():
    raise SystemExit(f"V library not found: {source}")
patches = [root / "scripts" / "patches" / name for name in ("v-upload.patch", "v-http-workers.patch", "v-http-background-dispatch.patch")]
files = sorted(
    p for module in ("net/http", "fasthttp", "veb")
    for p in (source / module).glob("*")
    if p.is_file() and "_test." not in p.name
)
digest = hashlib.sha256()
for patch in patches:
    digest.update(patch.read_bytes())
for file in files:
    digest.update(str(file.relative_to(source)).encode())
    digest.update(file.read_bytes())
cache = root / "tmp" / "v-upload"
cache.mkdir(parents=True, exist_ok=True)
overlay = cache / digest.hexdigest()[:20]
if not overlay.is_dir():
    with tempfile.TemporaryDirectory(dir=cache) as work:
        directory = pathlib.Path(work) / "module"
        for file in files:
            target = directory / file.relative_to(source)
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(file, target)
        for patch in patches:
            subprocess.run(["git", "apply", "--unsafe-paths", str(patch)], cwd=directory, check=True)
        try:
            directory.rename(overlay)
        except OSError:
            if not overlay.is_dir():
                raise
print(overlay)
