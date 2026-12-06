"""Exercise Paseo relay authentication through an actual Workbench runtime."""
import http.client
import os
from pathlib import Path
import shutil
import socket
import subprocess
import tempfile
import time
import unittest

from ws_client import UpgradeRejected, WebSocket, provision_paseo_password, verify_paseo


ROOT = Path(__file__).resolve().parents[2]
HOST = '127.0.0.1'


@unittest.skipUnless(os.environ.get('VHTTPD_BIN'), 'requires a built vhttpd')
class PaseoAuthTests(unittest.TestCase):
    def test_workbench_password_guards_upgrade_and_state(self):
        binary = str(Path(os.environ['VHTTPD_BIN']).resolve())
        with tempfile.TemporaryDirectory(prefix='paseo-auth-') as directory:
            work = Path(directory)
            component = work / 'paseo'
            component.mkdir()
            source = ROOT / 'examples/paseo-relay'
            for name in ['app.mts', 'app.json']:
                shutil.copy2(source / name, component / name)
            with socket.socket() as listener:
                listener.bind((HOST, 0))
                port = listener.getsockname()[1]
            fragment = (source / 'component.toml').read_text()
            (component / 'component.toml').write_text(fragment.replace('port = 19901', f'port = {port}'))
            config = work / 'vhttpd.toml'
            config.write_text('version = 2\ninclude = ["paseo/component.toml"]\n')

            def status(path, headers=None):
                connection = http.client.HTTPConnection(HOST, port, timeout=2)
                try:
                    connection.request('GET', path, headers=headers or {})
                    response = connection.getresponse()
                    response.read()
                    return response.status
                finally:
                    connection.close()

            def assert_upgrade_denied(path, password=None):
                with self.assertRaises(UpgradeRejected) as denied:
                    WebSocket(HOST, port, path, password=password)
                self.assertEqual(denied.exception.args, (403,))

            log_path = work / 'runtime.log'
            with log_path.open('wb') as log:
                with subprocess.Popen([binary, '--config', str(config)], cwd=work,
                                      stdout=log, stderr=log) as process:
                    try:
                        deadline = time.monotonic() + 20
                        while time.monotonic() < deadline and process.poll() is None:
                            try:
                                if status('/healthz') == 200:
                                    break
                            except OSError:
                                pass
                            time.sleep(.1)
                        else:
                            self.fail(log_path.read_text()[-6000:])

                        control = '/ws?serverId=auth-fixture&v=2&role=server'
                        assert_upgrade_denied(control, 'unconfigured')
                        password = provision_paseo_password([binary], config, component / 'app.json')
                        for path in [control, control + '&connectionId=data',
                                     '/ws?serverId=auth-fixture&v=2&role=client',
                                     '/ws?serverId=auth-fixture&v=1&role=server',
                                     '/ws?serverId=auth-fixture&v=1&role=client']:
                            assert_upgrade_denied(path)
                            assert_upgrade_denied(path, 'incorrect')
                        self.assertEqual(status('/state'), 403)
                        self.assertEqual(status('/state', {'Authorization': 'Bearer incorrect'}), 403)
                        self.assertEqual(status('/state', {'Authorization': 'Bearer ' + password}), 200)
                        self.assertTrue(verify_paseo(HOST, port, password=password)['bidirectional_binary'])
                        previous = password
                        password = provision_paseo_password([binary], config, component / 'app.json')
                        assert_upgrade_denied(control, previous)
                        self.assertTrue(verify_paseo(HOST, port, password=password)['bidirectional_text'])
                        self.assertNotIn(password, log_path.read_text())
                        self.assertNotIn(previous, log_path.read_text())
                    finally:
                        if process.poll() is None:
                            process.terminate()
                            try:
                                process.wait(timeout=10)
                            except subprocess.TimeoutExpired:
                                process.kill()
                                process.wait()


if __name__ == '__main__':
    unittest.main()
