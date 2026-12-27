"""Reject file-backed builds even when the build machine still has the sources."""
from pathlib import Path
import sys


def verify(binary, root, sdk):
    image = binary.read_bytes()
    assets = [root / 'src/inproc_vjsx_http_facade.js',
              root / 'src/app_meta/credential_templates.json',
              root / 'src/app_meta/dns_providers.json',
              sdk / 'web/js/fetch.js']
    for asset in assets:
        payload = asset.read_bytes()
        if not payload or payload not in image:
            raise SystemExit(f'Runtime asset missing from {binary}: {asset}')


if __name__ == '__main__':
    verify(Path(sys.argv[1]), Path(__file__).resolve().parents[2], Path(sys.argv[2]))
    print('Verified embedded vhttpd and VJSX runtime assets')
