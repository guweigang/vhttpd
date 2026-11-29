"""Exercise Desktop's real curl path with a Windows system proxy and HTTPS CONNECT."""

import argparse
import contextlib
import ctypes
import os
from pathlib import Path
import shutil
import socket
import ssl
import subprocess
import tempfile
import threading


@contextlib.contextmanager
def system_proxy(address):
    import winreg

    names = ('ProxyEnable', 'ProxyServer', 'ProxyOverride')
    with winreg.CreateKey(winreg.HKEY_CURRENT_USER,
                          r'Software\Microsoft\Windows\CurrentVersion\Internet Settings') as key:
        previous = {}
        for name in names:
            try:
                previous[name] = winreg.QueryValueEx(key, name)
            except FileNotFoundError:
                previous[name] = None
        def notify():
            api = ctypes.WinDLL('wininet', use_last_error=True)
            for option in (39, 37):
                if not api.InternetSetOptionW(None, option, None, 0):
                    raise ctypes.WinError(ctypes.get_last_error())
        try:
            winreg.SetValueEx(key, 'ProxyServer', 0, winreg.REG_SZ, address)
            winreg.SetValueEx(key, 'ProxyOverride', 0, winreg.REG_SZ, 'localhost;127.*;<local>')
            winreg.SetValueEx(key, 'ProxyEnable', 0, winreg.REG_DWORD, 1)
            notify()
            yield
        finally:
            for name, value in previous.items():
                if value is None:
                    try:
                        winreg.DeleteValue(key, name)
                    except FileNotFoundError:
                        pass
                else:
                    data, kind = value
                    winreg.SetValueEx(key, name, 0, kind, data)
            notify()


def headers(connection):
    data = b''
    while b'\r\n\r\n' not in data:
        part = connection.recv(4096)
        if not part:
            raise AssertionError('connection closed before headers')
        data += part
        if len(data) > 32768:
            raise AssertionError('oversized fixture headers')
    return data


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('executable', type=Path)
    args = parser.parse_args()
    candidates = [shutil.which('openssl'),
                  str(Path(os.environ.get('ProgramFiles', 'C:/Program Files')) / 'Git/usr/bin/openssl.exe'),
                  str(Path(os.environ.get('OPENSSL_ROOT_DIR', '')) / 'tools/openssl/openssl.exe')]
    openssl = next((p for p in candidates if p and Path(p).is_file()), None)
    if openssl is None:
        raise RuntimeError('OpenSSL certificate fixture tool is missing')
    with tempfile.TemporaryDirectory(prefix='vhttpd-proxy-') as name:
        root = Path(name)
        cert, key = root / 'certificate.pem', root / 'key.pem'
        subprocess.run([openssl, 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1',
                        '-subj', '/CN=desktop-proxy.test', '-addext', 'subjectAltName=DNS:desktop-proxy.test',
                        '-keyout', key, '-out', cert], check=True, capture_output=True)
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.load_cert_chain(cert, key)
        for mode in ('system-proxy', 'environment-proxy'):
            errors = []
            received = []
            with socket.socket() as listener:
                listener.bind(('127.0.0.1', 0))
                listener.listen()
                listener.settimeout(15)
                address = f'127.0.0.1:{listener.getsockname()[1]}'
                def serve():
                    try:
                        with listener.accept()[0] as client:
                            client.settimeout(10)
                            request = headers(client)
                            assert request.split(b'\r\n')[0] == b'CONNECT desktop-proxy.test:443 HTTP/1.1', request
                            received.append('CONNECT')
                            client.sendall(b'HTTP/1.1 200 Connection established\r\n\r\n')
                            with tls.wrap_socket(client, server_side=True) as secure:
                                request = headers(secure)
                                assert request.startswith(b'GET /fixture HTTP/1.1\r\n'), request
                                received.append('GET')
                                secure.sendall(b'HTTP/1.1 200 OK\r\nContent-Length: 16\r\nConnection: close\r\n\r\nproxy-fixture-ok')
                    except Exception as error:
                        errors.append(repr(error))
                worker = threading.Thread(target=serve, daemon=True)
                worker.start()
                environment = {k: v for k, v in os.environ.items() if not k.lower().endswith('_proxy')}
                environment['VHTTPD_CURL_PROXY_TEST_CA'] = str(cert)
                if mode == 'environment-proxy':
                    environment['HTTPS_PROXY'] = 'http://' + address
                with system_proxy(address if mode == 'system-proxy' else '127.0.0.1:1'):
                    result = subprocess.run([args.executable.resolve()], env=environment,
                                            capture_output=True, text=True, timeout=30)
                worker.join(16)
                assert not worker.is_alive(), 'loopback proxy did not finish'
                assert not errors, errors
                assert result.returncode == 0, result.stdout + result.stderr
                assert received == ['CONNECT', 'GET'], received
                print(f'PASS {mode}: Desktop curl used the loopback proxy and verified HTTPS', flush=True)


if __name__ == '__main__':
    main()
