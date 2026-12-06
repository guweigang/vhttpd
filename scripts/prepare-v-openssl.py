"""Stage a private OpenSSL module with vhttpd's server context hook."""

import hashlib
import pathlib
import shutil
import subprocess
import tempfile

root = pathlib.Path(__file__).resolve().parents[1]
compiler = shutil.which("v")
if compiler is None:
    raise SystemExit("V compiler not found")
source = pathlib.Path(compiler).resolve().parent / "vlib" / "net" / "openssl"
if not source.is_dir():
    raise SystemExit(f"V OpenSSL module not found: {source}")
patch = root / "scripts" / "patches" / "v-openssl-server-context.patch"
files = sorted(p for p in source.glob("*.v") if "_test." not in p.name)
digest = hashlib.sha256(patch.read_bytes())
for file in files:
    digest.update(file.name.encode())
    digest.update(file.read_bytes())
cache = root / "tmp" / "v-openssl"
cache.mkdir(parents=True, exist_ok=True)
overlay = cache / digest.hexdigest()[:20]
if not overlay.is_dir():
    with tempfile.TemporaryDirectory(dir=cache) as work:
        directory = pathlib.Path(work) / "module"
        target = directory / "net" / "openssl"
        target.mkdir(parents=True)
        for file in files:
            shutil.copyfile(file, target / file.name)
        if "server_context_setup ?fn" not in (source / "ssl_connection.c.v").read_text():
            subprocess.run(["git", "apply", "--unsafe-paths", str(patch)], cwd=directory, check=True)
        try:
            directory.rename(overlay)
        except OSError:
            if not overlay.is_dir():
                raise
print(overlay)
