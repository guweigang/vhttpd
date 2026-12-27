import concurrent.futures
import http.client
import socket
import subprocess
import sys
import time
import os
from pathlib import Path
from tempfile import TemporaryDirectory

scratch = TemporaryDirectory(prefix="vhttpd-background-dispatch-")
fixture = Path(scratch.name)/"reactor"
if len(sys.argv)>1:
    fixture = Path(sys.argv[1]).resolve()
else:
    repo = Path(__file__).resolve().parents[2]
    overlay = subprocess.check_output(
        [sys.executable, repo/"scripts/prepare-v-upload.py"], text=True
    ).strip()
    subprocess.run(["v", "-nocache", "-w", "-gc", "boehm", "-d", "use_bundled_libgc",
                    "-path", f"{overlay}|@vlib|@vmodules", "-o", fixture,
                    Path(__file__).parent/"fixtures/http_background_dispatch.v"],
                   env={**os.environ, "V_C_ERROR_BUG_REPORT_DISABLED": "1"}, check=True)
log_path=Path(scratch.name)/"reactor.log"

with socket.socket() as probe:
    probe.bind(("127.0.0.1", 0))
    port=probe.getsockname()[1]
with log_path.open("wb") as log:
    process=subprocess.Popen([fixture,str(port)],stdout=log,stderr=log)

def connect():
    return socket.create_connection(("127.0.0.1",port),timeout=3)

def response(stream):
    line=stream.readline()
    assert line.startswith(b"HTTP/1.1 "),line
    status=int(line.split()[1])
    headers=http.client.parse_headers(stream)
    return status,stream.read(int(headers["content-length"]))

fast=b"GET /fast HTTP/1.1\r\nHost: localhost\r\n\r\n"
def slow(body):
    return (b"POST /slow HTTP/1.1\r\nHost: localhost\r\nContent-Length: "+
            str(len(body)).encode()+b"\r\n\r\n"+body)

try:
    for _ in range(80):
        if process.poll() is not None:
            raise RuntimeError(log_path.read_text())
        try:
            with connect(): break
        except OSError: time.sleep(.05)
    # One I/O worker. A separate connection must remain responsive while the
    # first app job is sleeping. Pipelined replies must remain in wire order.
    with connect() as pending, pending.makefile("rb") as stream:
        pending.sendall(fast+slow(b"first")+fast+slow(b"second"))
        time.sleep(.08)
        clock=time.monotonic()
        with connect() as other, other.makefile("rb") as peer:
            other.sendall(fast)
            assert response(peer)==(200,b"fast")
        delta=time.monotonic()-clock
        assert delta<.24,delta
        assert [response(stream) for _ in range(4)]==[
            (200,b"fast"),(200,b"first"),(200,b"fast"),(200,b"second")]
        pending.sendall(fast)
        assert response(stream)==(200,b"fast")
    def flood(i):
        with connect() as conn,conn.makefile("rb") as stream:
            payload=str(i).encode()
            conn.sendall(slow(payload))
            status,body=response(stream)
            if status==200: assert body==payload
            else: assert status==503
            return status
    with concurrent.futures.ThreadPoolExecutor(max_workers=70) as executor:
        batch=list(executor.map(flood,range(70)))
        assert 200 in batch and 503 in batch,batch
    with connect() as abandoned:abandoned.sendall(slow(b"abandoned"))
    for _ in range(4):
        with connect() as next_conn,next_conn.makefile("rb") as peer:
            next_conn.sendall(fast)
            assert response(peer)==(200,b"fast")
    time.sleep(.5)
    assert process.poll() is None
    print(f"Separate connection {delta*1000:.1f} ms during a 450 ms handler. Pipeline order and keep-alive passed. Overload {batch.count(503)} controlled 503s. Disconnect passed.")
finally:
    process.terminate()
    process.wait(timeout=5)
