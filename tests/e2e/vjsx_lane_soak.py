"""Run a local VJSX lane recovery check and sample post-GC heap and process RSS."""
import argparse
import http.client
import json
import os
from pathlib import Path
import secrets
import socket
import subprocess
import tempfile
import time


def port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def get(number, path, token=None):
    conn = http.client.HTTPConnection("127.0.0.1", number, timeout=8)
    try:
        headers = {"Connection": "close"}
        if token:
            headers["x-vhttpd-admin-token"] = token
        conn.request("GET", path, headers=headers)
        response = conn.getresponse()
        return response.status, response.read()
    finally:
        conn.close()


def exercise(server, web, admin, token, seconds):
    def lane():
        status, body = get(admin, "/admin/http/executors", token)
        assert status == 200, (status, body[:200])
        loads = [item["load"] for item in json.loads(body)["instances"] if "app" in item["engine_ids"]]
        lanes = [row for load in loads for row in load.get("vjsx_lanes", [])]
        assert len(lanes) == 1, loads
        return lanes[0]

    def ok():
        status, body = get(web, "/ok")
        assert status == 200 and body == b"ok", (status, body[:200])

    for _ in range(300):
        if server.poll() is not None:
            raise RuntimeError("server exited during startup")
        try:
            ok()
            break
        except ConnectionRefusedError:
            time.sleep(0.1)
    else:
        raise TimeoutError("listener did not start")

    for _ in range(3):
        status, body = get(web, "/pending")
        assert status == 504, (status, body[:200])
    before = lane()
    assert before["promise_timeouts"] == 3 and before["backoff_remaining_ms"] > 0, before
    assert get(web, "/ok")[0] == 503
    time.sleep(before["backoff_remaining_ms"] / 1000 + 0.05)
    ok()
    recovered = lane()
    assert recovered["consecutive_failures"] == 0 and recovered["rebuilds"] == 3, recovered
    assert recovered["http_executions"] == 5, recovered
    assert recovered["http_execution_ns"] >= recovered["max_http_execution_ns"] > 0, recovered
    print("recovered", recovered, flush=True)

    start = time.monotonic()
    count = 0
    samples = []
    while True:
        for _ in range(256):
            ok()
            count += 1
            time.sleep(0.004)
        elapsed = time.monotonic() - start
        if samples and elapsed < samples[-1][0] + 10 and elapsed < seconds:
            continue
        metric = lane()
        assert metric["gc_runs"] == count // 256 and metric["failures"] == 3, metric
        assert metric["http_executions"] == count + 5, metric
        assert metric["memory_used_bytes"] > 0 and metric["runtime_starts"] == 4, metric
        rss = int(subprocess.check_output(["ps", "-p", str(server.pid), "-o", "rss="]))
        samples.append((elapsed, metric["memory_used_bytes"], rss))
        print(f"{elapsed:.1f}s requests={count} gc={metric['gc_runs']} "
              f"heap_bytes={samples[-1][1]} rss_kib={rss}", flush=True)
        if elapsed >= seconds:
            break
    print(f"heap_delta_bytes={samples[-1][1]-samples[0][1]} "
          f"rss_delta_kib={samples[-1][2]-samples[0][2]}")


def run(directory, seconds):
    web, admin = port(), port()
    while admin == web:
        admin = port()
    token = secrets.token_hex(16)
    entry = directory / "app.js"
    entry.write_text("""
globalThis.__vhttpd_handle = ctx => {
    if (ctx.path === "/pending") return new Promise(() => {});
    const data = Array.from({length: 128}, (_, i) => ({i, path: ctx.path}));
    return Promise.resolve(ctx.text(data.length === 128 ? "ok" : "bad"));
};
""")
    config = directory / "vhttpd.toml"
    config.write_text(f"""
version = 2
[server]
pid_file = "{directory}/server.pid"
[observability]
event_log = "{directory}/events.ndjson"
[control]
listener = "listener:admin"
token = "{token}"
[listeners.admin]
protocol = "http"
host = "127.0.0.1"
port = {admin}
[listeners.web]
protocol = "http"
host = "127.0.0.1"
port = {web}
[engines.app]
kind = "vjsx"
entry = "{entry}"
thread_count = 1
promise_timeout_ms = 80
[adapters.app]
kind = "http-handler"
engine = "engine:app"
[[pipelines]]
id = "app"
ingress = "listener:web"
match.paths = ["*"]
egress = "adapter:app"
""")
    with (directory / "server.log").open("w+") as log:
        server = subprocess.Popen([os.getenv("VHTTPD_BIN", "./vhttpd"), "--config", str(config)],
                                  stdout=log, stderr=subprocess.STDOUT)
        try:
            exercise(server, web, admin, token, seconds)
        except Exception:
            log.seek(0)
            print(log.read()[-1500:].replace(token, "***"))
            raise
        finally:
            server.terminate()
            try:
                server.wait(timeout=8)
            except subprocess.TimeoutExpired:
                server.kill()
                server.wait()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--seconds", type=int, default=120)
    with tempfile.TemporaryDirectory(prefix="vhttpd-lanes-") as temp:
        run(Path(temp), parser.parse_args().seconds)
