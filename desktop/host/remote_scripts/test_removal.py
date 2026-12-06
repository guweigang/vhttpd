"""Disposable Linux fixtures for managed removals; never contact a real server."""
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import sys
import time
import unittest
from unittest.mock import patch


def load(name):
    spec = importlib.util.spec_from_file_location(name, Path(__file__).with_name(name + '.py'))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class RemovalTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = Path(self.tmp.name).resolve()
        self.home_patch = patch.object(Path, 'home', return_value=self.home)
        self.home_patch.start()
        self.root = self.home / '.local/share/vhttpd-workbench'
        self.identity = 'sha256-' + 'a' * 64
        self.runtime = self.root / 'runtimes' / self.identity
        self.runtime.mkdir(parents=True)
        (self.runtime / 'vhttpd').write_text('fixture')
        self.project = self.root / 'instances/demo'
        self.project.mkdir(parents=True)
        (self.project / '.desktop-instance-id').write_text('a' * 24)
        (self.project / '.desktop-runtime-id').write_text(self.identity)
        (self.project / 'vhttpd.toml').write_text('include=["app.toml"]')
        (self.project / 'app.toml').write_text('PRIVATE CONFIG')
        (self.project / 'customer-data').write_text('PRESERVE')

    def tearDown(self):
        self.home_patch.stop()
        self.tmp.cleanup()

    def test_archive_preserves_entire_project_and_releases_runtime(self):
        runtime = load('remove_runtime')
        with self.assertRaises(ValueError):
            runtime.run({'id': self.identity})
        lifecycle = load('instance_lifecycle')
        result = lifecycle.run({'action': 'archive', 'name': 'demo', 'id': 'a' * 24,
                                'runtime_id': self.identity, 'binary': str(self.runtime / 'vhttpd')})
        archive = Path(result['archive'])
        self.assertFalse(self.project.exists())
        self.assertEqual((archive / 'customer-data').read_text(), 'PRESERVE')
        self.assertEqual((archive / 'app.toml').read_text(), 'PRIVATE CONFIG')
        self.assertFalse((archive / '.desktop-runtime-lock').exists())
        package = runtime.run({'id': self.identity})
        self.assertFalse(self.runtime.exists())
        self.assertTrue((Path(package['archive']) / 'vhttpd').is_file())

    def test_identity_changes_symlinks_and_operation_locks_block_removal(self):
        lifecycle = load('instance_lifecycle')
        req = {'action': 'archive', 'name': 'demo', 'id': 'b' * 24,
               'runtime_id': self.identity, 'binary': str(self.runtime / 'vhttpd')}
        with self.assertRaises(ValueError):
            lifecycle.run(req)
        self.assertTrue(self.project.exists())
        (self.project / '.desktop-runtime-lock').mkdir()
        with self.assertRaisesRegex(ValueError, 'instance_operation_locked'):
            lifecycle.run(dict(req, id='a' * 24))
        runtime = load('remove_runtime')
        with self.assertRaises(ValueError):
            runtime.run({'id': '../runtime'})
        (self.project / '.desktop-runtime-id').unlink()
        (self.project / '.desktop-runtime-id').symlink_to(self.project / 'customer-data')
        with self.assertRaises(ValueError):
            runtime.run({'id': self.identity})
        self.assertTrue(self.runtime.exists())

    def test_script_reports_only_public_failure_codes(self):
        script = Path(__file__).with_name('instance_lifecycle.py')
        req = {'action': 'archive', 'name': 'demo', 'id': 'b' * 24,
               'runtime_id': self.identity, 'binary': str(self.runtime / 'vhttpd')}
        result = subprocess.run([sys.executable, str(script)], input=json.dumps(req),
                                env={**os.environ, 'HOME': str(self.home)}, text=True, capture_output=True)
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stderr.strip(), 'VHTTPD_ERROR:managed_instance_identity_changed')
        self.assertTrue(self.project.exists())
        lifecycle = load('instance_lifecycle')
        self.assertEqual(lifecycle.public_error_code(ValueError('private detail')), 'instance_probe_failed')

    @unittest.skipUnless(sys.platform == 'linux' and hasattr(os, 'pidfd_open'), 'Linux pidfd verification')
    def test_running_instance_is_stopped_before_archive(self):
        source = self.home / 'fixture.c'
        source.write_text('#include <unistd.h>\nint main(void) {for (;;) pause();}\n')
        subprocess.run(['cc', str(source), '-o', str(self.runtime / 'vhttpd')], check=True)
        process = subprocess.Popen([str(self.runtime / 'vhttpd'), '--config', str(self.project / 'vhttpd.toml')], cwd=self.project)
        try:
            until = time.monotonic() + 3
            while os.readlink(Path('/proc') / str(process.pid) / 'exe') != str(self.runtime / 'vhttpd'):
                if time.monotonic() > until:
                    self.fail('fixture did not exec')
                time.sleep(.01)
            lifecycle = load('instance_lifecycle')
            result = lifecycle.run({'action':'archive', 'name':'demo', 'id':'a'*24,
                                    'runtime_id':self.identity, 'binary':str(self.runtime / 'vhttpd')})
            process.wait(timeout=3)
            self.assertEqual(result['state'], 'archived')
            self.assertFalse(self.project.exists())
        finally:
            if process.poll() is None:
                process.terminate()
                process.wait()

    @unittest.skipUnless(sys.platform == 'linux', 'Linux process inspection')
    def test_unbound_but_running_package_cannot_be_removed(self):
        source = self.home / 'fixture.c'
        source.write_text('#include <unistd.h>\nint main(void) {for (;;) pause();}\n')
        subprocess.run(['cc',str(source),'-o',str(self.runtime / 'vhttpd')],check=True)
        (self.project / '.desktop-runtime-id').write_text('sha256-'+'b'*64)
        process = subprocess.Popen([str(self.runtime/'vhttpd')],cwd=self.home)
        try:
            until=time.monotonic()+3
            while os.readlink(Path('/proc')/str(process.pid)/'exe') != str(self.runtime/'vhttpd'):
                if time.monotonic()>until:
                    self.fail('fixture did not exec')
                time.sleep(.01)
            with self.assertRaisesRegex(ValueError,'runtime_used_by_process'):
                load('remove_runtime').run({'id':self.identity})
            self.assertTrue(self.runtime.exists())
        finally:
            process.terminate()
            process.wait()


if __name__ == '__main__':
    unittest.main()
