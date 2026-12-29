"""Linux load driver only. Proxies and TLS target remain separate processes."""

import base64
import concurrent.futures as cf
import hashlib
import http.client
import json
import os
import resource
import secrets
import socket
import ssl
import subprocess as sp
import sys
import threading
import time
from pathlib import Path
from urllib.parse import urlsplit

clock = time.perf_counter
target = "127.0.0.1"
env = os.environ
password = Path(env["BENCH_PASSWORD_FILE"]).read_text().strip()
ip, port = env["BENCH_SERVER"].rsplit(":", 1)
tls = ssl.create_default_context(cafile="cert.pem")
hz = os.sysconf("SC_CLK_TCK")
lock = threading.Lock()


def usage(p):
    path = Path("/proc") / str(p.pid)
    fields = (path / "stat").read_text().split()
    peak = int((path / "status").read_text().split("VmHWM:")[1].split()[0])
    return (int(fields[13]) + int(fields[14])) / hz, peak


def udp(p):
    fds = Path("/proc") / str(p.pid) / "fd"
    try:
        links = {os.readlink(f) for f in fds.iterdir() if f.is_symlink()}
    except OSError:
        return set()
    return {
        a[9]
        for table in ("udp", "udp6")
        for row in (Path("/proc") / str(p.pid) / "net" / table)
        .read_text()
        .splitlines()[1:]
        if (a := row.split()) and "socket:[" + a[9] + "]" in links
    }


def launch(name):
    token = secrets.token_hex(18)
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        listen = s.getsockname()[1]
    go = name == "mihomo"
    store = Path("db-" + str(os.getpid()))
    if go:
        store.mkdir(exist_ok=True)
    cmd = ["./mihomo", "-d", str(store.absolute()), "-f", "-"] if go else ["./relay"]
    start = clock()
    p = sp.Popen(
        cmd,
        stdin=sp.PIPE,
        stdout=sp.DEVNULL if go else sp.PIPE,
        stderr=sp.DEVNULL,
        text=True,
    )
    try:
        if go:
            cfg = {
                "port": listen,
                "allow-lan": False,
                "bind-address": "127.0.0.1",
                "mode": "rule",
                "log-level": "silent",
                "authentication": ["v:" + token],
                "ipv6": False,
                "proxies": [
                    {
                        "name": "jp",
                        "type": "hysteria2",
                        "server": ip,
                        "port": int(port),
                        "sni": env["BENCH_SNI"],
                        "password": password,
                    }
                ],
                "rules": ["IP-CIDR,127.0.0.1/32,jp", "MATCH,REJECT"],
            }
            p.stdin.write(json.dumps(cfg))
            p.stdin.close()
            for i in range(300):
                if p.poll() is not None:
                    raise RuntimeError("start")
                try:
                    socket.create_connection(("127.0.0.1", listen), 0.1).close()
                    break
                except OSError:
                    time.sleep(0.01)
            else:
                raise RuntimeError("listen")
        else:
            # First endpoint is handed directly to the first request.
            p.stdin.write("next\n")
            p.stdin.flush()
            p.first = p.stdout.readline().strip()
            if not p.first:
                raise RuntimeError("relay")
        p.millis = (clock() - start) * 1000
        time.sleep(0.1)  # The proxy may accept sockets before rule dispatch starts.
        p.endpoint = "http://v:" + token + "@127.0.0.1:" + str(listen) if go else None
        return p
    except BaseException:
        p.kill()
        p.wait()
        raise


def request(p, barrier, connection_type=http.client.HTTPSConnection):
    barrier.wait(20)
    t = clock()
    c = None
    try:
        if p.endpoint:
            url = p.endpoint
        else:
            with lock:
                if p.first:
                    url, p.first = p.first, None
                else:
                    p.stdin.write("next\n")
                    p.stdin.flush()
                    url = p.stdout.readline().strip()
        u = urlsplit(url)
        assert u.hostname == "127.0.0.1"
        auth = base64.b64encode(("v:" + u.password).encode()).decode()
        c = connection_type(u.hostname, u.port, timeout=15, context=tls)
        c.set_tunnel(
            target,
            443,
            {"Proxy-Authorization": "Basic " + auth, "Host": target + ":443"},
        )
        c.request("GET", "/favicon.ico", headers={"Connection": "keep-alive"})
        r = c.getresponse()
        first = clock()
        data = r.read()
        if (
            r.status != 200
            or len(data) != 9515
            or hashlib.sha256(data).hexdigest()[:16]
            != hashlib.sha256(b"A" * 9515).hexdigest()[:16]
        ):
            raise ValueError("response")
        return [
            round((clock() - t) * 1000, 3),
            round((first - t) * 1000, 3),
            hashlib.sha256(data).hexdigest()[:16],
        ]
    except (OSError, http.client.HTTPException, ValueError) as e:
        return [round((clock() - t) * 1000, 3), None, type(e).__name__]
    finally:
        if c:
            c.close()


def run(name, width, waves, warm):
    before = resource.getrusage(resource.RUSAGE_CHILDREN)
    p = launch(name)
    done = threading.Event()
    ids = set()
    peak = 0

    def observe():
        nonlocal peak
        while not done.wait(0.1):
            current = udp(p)
            ids.update(current)
            peak = max(peak, len(current))

    monitor = threading.Thread(target=observe)
    try:
        with cf.ThreadPoolExecutor(max_workers=width) as pool:
            if warm:
                result = request(p, threading.Barrier(1))
                if result[1] is None:
                    print("warmup failed", name, result[2], file=sys.stderr)
                monitor.start()
            rows = []
            elapsed = 0
            u0 = usage(p)[0] if warm else 0
            for _ in range(waves):
                b = threading.Barrier(width)
                start = clock()
                fs = [pool.submit(request, p, b) for _ in range(width)]
                batch = [f.result() for f in fs]
                elapsed += clock() - start
                rows.extend(batch)
                if warm:
                    time.sleep(0.05)
            done.set()
            if warm:
                monitor.join()
            cpu, rss = usage(p)
            if not warm:
                p.kill()
                p.wait()
                after = resource.getrusage(resource.RUSAGE_CHILDREN)
                cpu = (
                    after.ru_utime + after.ru_stime - before.ru_utime - before.ru_stime
                )
            print(
                json.dumps(
                    {
                        "name": name,
                        "width": width,
                        "warm": warm,
                        "ready": p.millis,
                        "elapsed": elapsed,
                        "cpu": cpu - u0,
                        "rss": rss,
                        "udp": len(ids),
                        "peak": peak,
                        "rows": rows,
                        "warmup": result if warm else None,
                    }
                ),
                flush=True,
            )
            if sum(r[1] is None for r in rows) > max(1, len(rows) * 0.8):
                raise RuntimeError("high failure rate")
    finally:
        done.set()
        if monitor.is_alive():
            monitor.join()
        p.terminate()
        try:
            p.wait(2)
        except sp.TimeoutExpired:
            p.kill()
            p.wait()


if __name__ == "__main__":
    for i in range(int(sys.argv[1])):
        for w in map(int, sys.argv[2:]):
            for name in ["relay", "mihomo"][:: 1 if i % 2 == 0 else -1]:
                run(
                    name,
                    max(w, 1),
                    max(1, int(env.get("SAMPLES", "32")) // w) if w else 1,
                    bool(w),
                )
