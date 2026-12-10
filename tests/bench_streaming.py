#!/usr/bin/env python3
"""T2 流式 PUT/GET 压测（同机 loopback）。

    python3 tests/bench_streaming.py --runs 5
    python3 tests/bench_streaming.py --runs 5 --size-mb 1 --small

默认生成 1GiB 源文件，跑 5 轮 PUT + 5 轮 GET，打印中位数/极值与 RSS。
GET 边读边算 SHA-256，不把整文件放进内存。
"""

import argparse
import hashlib
import os
import statistics
import sys
import tempfile
import threading
import time
import urllib.parse
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_streaming import (  # noqa: E402
    FOLDER_ID, TOKEN, Server, get, put, put_head, read_response,
)


class RssSampler(threading.Thread):
    def __init__(self, pid):
        super().__init__(daemon=True)
        self.pid = pid
        self.peak = 0
        self.stop = False

    def run(self):
        while not self.stop:
            self.peak = max(self.peak, self.rss_kb())
            time.sleep(0.01)

    def rss_kb(self):
        import subprocess
        out = subprocess.run(["ps", "-o", "rss=", "-p", str(self.pid)],
                             capture_output=True, text=True).stdout.strip()
        return int(out) if out else 0


def put_file(server, rel, path, chunk=1 << 20):
    size = os.path.getsize(path)
    with socket_conn(server) as s:
        s.sendall(put_head(rel, size))
        with open(path, "rb") as f:
            while True:
                block = f.read(chunk)
                if not block:
                    break
                s.sendall(block)
        return read_response(s)


def socket_conn(server):
    import socket
    return socket.create_connection(("127.0.0.1", server.port), timeout=600)


def get_stream(server, rel, chunk=1 << 20):
    import http.client
    c = http.client.HTTPConnection("127.0.0.1", server.port, timeout=600)
    c.request("GET", f"/api/file?folder={FOLDER_ID}&p={urllib.parse.quote(rel)}",
              headers={"X-Sync-Token": TOKEN})
    r = c.getresponse()
    h = hashlib.sha256()
    n = 0
    while True:
        block = r.read(chunk)
        if not block:
            break
        n += len(block)
        h.update(block)
    cl = r.getheader("Content-Length")
    c.close()
    return r.status, n, int(cl or -1), h.hexdigest()


def make_source(path, size):
    block = os.urandom(1 << 20)
    with open(path, "wb") as f:
        left = size
        while left > 0:
            n = min(left, len(block))
            f.write(block[:n])
            left -= n


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--runs", type=int, default=5)
    ap.add_argument("--size-mb", type=int, default=1024)
    ap.add_argument("--small", action="store_true", help="额外测 200×32KiB PUT")
    args = ap.parse_args()

    size = args.size_mb * (1 << 20)
    work = Path(tempfile.mkdtemp(prefix="netsync-bench-"))
    src = work / "src.bin"
    print(f"generating {args.size_mb}MiB source ...", flush=True)
    make_source(src, size)
    want = hashlib.sha256()
    with open(src, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            want.update(block)
    want = want.hexdigest()

    server = Server()
    try:
        base = server.rss_kb()
        print(f"base RSS {base/1024:.1f} MB, source {size/2**20:.0f}MiB", flush=True)
        puts, gets, peaks = [], [], []
        for i in range(args.runs):
            sampler = RssSampler(server.proc.pid)
            sampler.start()
            t0 = time.perf_counter()
            status, _, body = put_file(server, "bench/1g.bin", src)
            dt = time.perf_counter() - t0
            sampler.stop = True
            sampler.join()
            assert status == 200, body
            puts.append(dt)
            peaks.append(sampler.peak)
            print(f"PUT {i+1}: {dt:.3f}s {size/dt/1e6:.0f} MB/s "
                  f"peakRSS {sampler.peak/1024:.1f}MB", flush=True)
        for i in range(args.runs):
            sampler = RssSampler(server.proc.pid)
            sampler.start()
            t0 = time.perf_counter()
            status, n, cl, h = get_stream(server, "bench/1g.bin")
            dt = time.perf_counter() - t0
            sampler.stop = True
            sampler.join()
            ok = (status == 200 and n == size and cl == size and h == want)
            assert ok, (status, n, cl, h == want)
            gets.append(dt)
            peaks.append(sampler.peak)
            print(f"GET {i+1}: {dt:.3f}s {size/dt/1e6:.0f} MB/s "
                  f"len {n} CL {cl} sha_ok {h == want} peakRSS {sampler.peak/1024:.1f}MB",
                  flush=True)

        print(f"median PUT {statistics.median(puts):.3f}s "
              f"min {min(puts):.3f} max {max(puts):.3f}")
        print(f"median GET {statistics.median(gets):.3f}s "
              f"min {min(gets):.3f} max {max(gets):.3f}")

        if args.small:
            data = os.urandom(32 * 1024)
            t0 = time.perf_counter()
            for i in range(200):
                assert put(server, f"small/{i}.bin", data)[0] == 200
            dt = time.perf_counter() - t0
            print(f"200 x 32KiB PUT in {dt:.3f}s = {200/dt:.0f} files/s")

        print(f"peak RSS {max(peaks)/1024:.1f} MB, "
              f"end RSS {server.rss_kb()/1024:.1f} MB, base {base/1024:.1f} MB")
    finally:
        server.stop()


if __name__ == "__main__":
    main()
