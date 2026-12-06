"""Archive only an unused, owned managed runtime. No recursive deletion."""
import json
import os
from pathlib import Path
import re
import sys
import time


def run(req):
    root = Path.home() / '.local/share/vhttpd-workbench'
    identity = req['id']
    if not re.fullmatch(r'sha256-[0-9a-f]{64}', identity):
        raise ValueError('only_managed_runtime_can_be_removed')
    package = root / 'runtimes' / identity
    for p in (root, root / 'runtimes', package):
        if p.is_symlink() or p.resolve() != p or not p.is_dir() or p.stat().st_uid != os.getuid():
            raise ValueError('unsafe_runtime_path')
    binary = package / 'vhttpd'
    if binary.is_symlink() or not binary.is_file():
        raise ValueError('unsafe_runtime_binary')
    for project in (root / 'instances').iterdir():
        if not project.is_dir():
            continue
        if project.is_symlink():
            raise ValueError('unsafe_instance_reference')
        binding = project / '.desktop-runtime-id'
        if binding.is_symlink():
            raise ValueError('unsafe_runtime_binding')
        if not binding.is_file() or binding.read_text().strip() == identity:
            raise ValueError('runtime_used_by_instance_or_unconfirmed_binding')
        if (project / '.desktop-runtime-lock').exists():
            raise ValueError('instance_operation_in_progress')
    for proc in Path('/proc').glob('[0-9]*'):
        try:
            executable = os.readlink(proc / 'exe').removesuffix(' (deleted)')
        except (FileNotFoundError, ProcessLookupError, PermissionError):
            continue
        if executable.startswith(str(package) + '/'):
            raise ValueError('runtime_used_by_process')
    destination = root / 'removed-runtimes'
    if destination.is_symlink():
        raise ValueError('unsafe_archive_root')
    destination.mkdir(mode=0o700, exist_ok=True)
    target = destination / (identity + '-' + str(time.time_ns()))
    package.rename(target)
    return {'archive': str(target)}


if __name__ == '__main__':
    try:
        print(json.dumps(run(json.load(sys.stdin))))
    except Exception as error:
        print(json.dumps({'error': str(error) if isinstance(error, ValueError) else 'runtime_archive_failed'}))
        sys.exit(1)
