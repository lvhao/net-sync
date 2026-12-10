#!/usr/bin/env python3
"""T2 流式 PUT/GET 回归测试（只用标准库）。

编译 tests/SwiftHarness 起真实服务，覆盖：
- 大 body 边收边写、哈希与源一致（AC-14）
- 断连/短 body 不碰目标文件、不残留 .netsync-tmp（AC-17）
- GET 大文件跨 1MiB 块边界的 Content-Length 与字节（AC-15）
- 缺 Content-Length 411、超限 413、CL=0 空文件（AC-16/18/20）
- 连续两次 PUT 同路径最终以第二次为准，后台哈希不会写脏缓存（AC-19）

    python3 tests/test_streaming.py -v

可选慢测（2×64MiB PUT+GET + RSS 上限）：

    NETSYNC_SLOW_TESTS=1 python3 tests/test_streaming.py -v
"""

import hashlib
import http.client
import json
import os
import random
import shutil
import socket
import subprocess
import tempfile
import threading
import time
import unittest
import urllib.parse
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MACAPP = ROOT / "macapp"
TOKEN = "test-token"
FOLDER_ID = "f1"
BIN = None  # module-level compiled harness


def build_harness():
    global BIN
    if BIN and Path(BIN).exists():
        return BIN
    out = Path(tempfile.mkdtemp(prefix="netsync-harness-bin-")) / "harness"
    sources = [
        MACAPP / "app.swift",
        MACAPP / "server.swift",
        MACAPP / "syncpath.swift",
        MACAPP / "hashcache.swift",
        ROOT / "tests" / "SwiftHarness" / "main.swift",
    ]
    subprocess.run(
        ["swiftc", "-O", *[str(p) for p in sources], "-o", str(out)],
        check=True,
    )
    BIN = str(out)
    return BIN


def free_port():
    # 避开系统 ephemeral 端口段（49152+）：那里随时可能被出站连接占用，
    # 测试里连续起停服务时会偶发 bind 失败。
    for _ in range(100):
        port = random.SystemRandom().randrange(20000, 40000)
        try:
            with socket.socket() as s:
                s.bind(("127.0.0.1", port))
            return port
        except OSError:
            continue
    raise RuntimeError("no free test port")


class Server:
    def __init__(self, extra_env=None):
        last = None
        for _ in range(5):
            self.dir = Path(tempfile.mkdtemp(prefix="netsync-t2-"))
            self.root = self.dir / "root"
            self.state = self.dir / "state"
            self.root.mkdir()
            self.state.mkdir()
            self.port = free_port()
            env = os.environ.copy()
            env.update({
                "NETSYNC_STATE_DIR": str(self.state),
                "NETSYNC_TEST_FOLDER": str(self.root),
                "NETSYNC_TEST_PORT": str(self.port),
                "NETSYNC_TEST_TOKEN": TOKEN,
                "NETSYNC_TEST_FOLDER_ID": FOLDER_ID,
            })
            if extra_env:
                env.update(extra_env)
            self.proc = subprocess.Popen(
                [build_harness()], env=env, stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT, text=True)
            line = self.proc.stdout.readline().strip()
            if line != f"READY {self.port}":
                last = f"startup: {line!r}"
                self.stop()
                continue
            # NWListener.start 是异步的；READY 之后极短时间内可能还没 listen，
            # 端口也可能在检查后又被别人抢走，所以用真实连接确认。
            deadline = time.time() + 3
            while time.time() < deadline:
                try:
                    socket.create_connection(("127.0.0.1", self.port), timeout=0.5).close()
                    return
                except OSError:
                    time.sleep(0.02)
            last = self.proc.stdout.read() or "listener never accepted"
            self.stop()
        raise RuntimeError(f"harness failed to listen: {last}")

    def rss_kb(self):
        out = subprocess.run(
            ["ps", "-o", "rss=", "-p", str(self.proc.pid)],
            capture_output=True, text=True).stdout.strip()
        return int(out) if out else 0

    def stop(self):
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait(timeout=5)
        try:
            self.proc.stdout.close()
        except Exception:
            pass
        shutil.rmtree(self.dir, ignore_errors=True)


def put_head(rel, length=None, extra=None):
    lines = [
        f"PUT /api/file?folder={FOLDER_ID}&p={urllib.parse.quote(rel)} HTTP/1.1",
        "Host: 127.0.0.1",
        f"X-Sync-Token: {TOKEN}",
        "X-Device-Id: test",
        "X-Mtime: 1700000000000",
        "Connection: close",
    ]
    if length is not None:
        lines.append(f"Content-Length: {length}")
    for k, v in (extra or {}).items():
        lines.append(f"{k}: {v}")
    return ("\r\n".join(lines) + "\r\n\r\n").encode()


def read_response(sock_or_file):
    f = sock_or_file if hasattr(sock_or_file, "readline") else sock_or_file.makefile("rb")
    status_line = f.readline().decode("latin1").strip()
    status = int(status_line.split()[1]) if status_line else 0
    headers = {}
    while True:
        line = f.readline()
        if line in (b"\r\n", b"\n", b""):
            break
        k, _, v = line.decode("latin1").partition(":")
        headers[k.strip().lower()] = v.strip()
    body = f.read() if "content-length" in headers else b""
    return status, headers, body


def put(server, rel, data, chunk=262144):
    with socket.create_connection(("127.0.0.1", server.port), timeout=30) as s:
        s.sendall(put_head(rel, len(data)))
        for i in range(0, len(data), chunk):
            s.sendall(data[i:i + chunk])
        return read_response(s)


def get(server, rel):
    c = http.client.HTTPConnection("127.0.0.1", server.port, timeout=60)
    c.request("GET", f"/api/file?folder={FOLDER_ID}&p={urllib.parse.quote(rel)}",
              headers={"X-Sync-Token": TOKEN})
    r = c.getresponse()
    body = r.read()
    cl = r.getheader("Content-Length")
    c.close()
    return r.status, cl, body


def manifest(server):
    c = http.client.HTTPConnection("127.0.0.1", server.port, timeout=60)
    c.request("GET", f"/api/manifest?folder={FOLDER_ID}",
              headers={"X-Sync-Token": TOKEN, "X-Device-Id": "test"})
    r = c.getresponse()
    payload = json.loads(r.read())
    c.close()
    assert r.status == 200, payload
    return {item["p"]: item for item in payload["files"]}


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def no_tmp(server):
    return not list(server.root.rglob("*.netsync-tmp"))


def tmp_count(server):
    return len(list(server.root.rglob("*.netsync-tmp")))


def send_body(sock, data, chunk=64 * 1024, delay=0.001):
    for i in range(0, len(data), chunk):
        sock.sendall(data[i:i + chunk])
        if delay:
            time.sleep(delay)


class StreamingTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        build_harness()

    def setUp(self):
        self.server = Server()

    def tearDown(self):
        self.server.stop()

    def test_put_large_body_streamed_and_hashed(self):
        """AC-14：8MiB body 分块发送，落盘/HASH/临时文件都对。"""
        data = random.Random(7).randbytes(8 * 1024 * 1024 + 123)
        status, _, body = put(self.server, "big.bin", data)
        self.assertEqual(status, 200, body)
        path = self.server.root / "big.bin"
        self.assertEqual(path.read_bytes(), data)
        self.assertTrue(no_tmp(self.server))
        m = manifest(self.server)["big.bin"]
        self.assertEqual(m["s"], len(data))
        self.assertEqual(m["h"], sha256(data))
        self.assertLess(abs(m["m"] - 1700000000000), 2000)

    def test_put_disconnect_keeps_target_and_removes_tmp(self):
        """AC-17：半截断连后目标不变，临时文件被删。"""
        old = b"old content"
        self.assertEqual(put(self.server, "keep.bin", old)[0], 200)
        new = b"x" * (4 * 1024 * 1024)
        with socket.create_connection(("127.0.0.1", self.server.port), timeout=10) as s:
            s.sendall(put_head("keep.bin", len(new)))
            s.sendall(new[:1024 * 1024])
        deadline = time.time() + 3
        while time.time() < deadline and not no_tmp(self.server):
            time.sleep(0.02)
        time.sleep(0.1)
        self.assertEqual((self.server.root / "keep.bin").read_bytes(), old)
        self.assertTrue(no_tmp(self.server), "断连后残留了 .netsync-tmp")
        self.assertEqual(manifest(self.server)["keep.bin"]["h"], sha256(old))

    def test_put_short_body_rejected_and_target_unchanged(self):
        """AC-17：FIN 早于 Content-Length → 400，目标不变。"""
        old = b"old"
        self.assertEqual(put(self.server, "short.bin", old)[0], 200)
        with socket.create_connection(("127.0.0.1", self.server.port), timeout=10) as s:
            s.sendall(put_head("short.bin", 4096))
            s.sendall(b"z" * 1024)
            s.shutdown(socket.SHUT_WR)
            status, _, _ = read_response(s)
        self.assertEqual(status, 400)
        self.assertEqual((self.server.root / "short.bin").read_bytes(), old)
        self.assertTrue(no_tmp(self.server))

    def test_concurrent_put_same_path_keeps_one_complete_body(self):
        """AC-22：同路径两个并发 PUT 互不破坏，最终文件等于完整的一方。"""
        a = b"A" * (4 * 1024 * 1024)
        b = b"B" * (5 * 1024 * 1024)
        statuses = {}
        barrier = threading.Barrier(2)

        def upload(name, data):
            with socket.create_connection(("127.0.0.1", self.server.port), timeout=30) as s:
                s.sendall(put_head("race.bin", len(data)))
                barrier.wait(timeout=10)
                send_body(s, data)
                statuses[name] = read_response(s)[0]

        threads = [threading.Thread(target=upload, args=(name, data))
                   for name, data in (("a", a), ("b", b))]
        for t in threads:
            t.start()
        for t in threads:
            t.join(timeout=30)
            self.assertFalse(t.is_alive(), "并发 PUT 线程未结束")

        self.assertEqual(statuses, {"a": 200, "b": 200})
        final = (self.server.root / "race.bin").read_bytes()
        self.assertIn(final, (a, b), "并发 PUT 产生了混合/截断内容")
        self.assertTrue(no_tmp(self.server), "并发 PUT 后残留临时文件")
        self.assertEqual(manifest(self.server)["race.bin"]["h"], sha256(final))

    def test_aborting_one_concurrent_put_keeps_the_other(self):
        """AC-22：中止一个上传不能删掉另一个的临时文件或破坏其结果。"""
        a = b"A" * (8 * 1024 * 1024)
        b = b"B" * (8 * 1024 * 1024)
        a_sock = socket.create_connection(("127.0.0.1", self.server.port), timeout=30)
        b_sock = None
        try:
            a_sock.sendall(put_head("race2.bin", len(a)))
            a_sock.sendall(a[:1024 * 1024])
            self._wait_tmp(1)

            b_sock = socket.create_connection(("127.0.0.1", self.server.port), timeout=30)
            b_sock.sendall(put_head("race2.bin", len(b)))
            b_sock.sendall(b[:1024 * 1024])
            # 等 B 的头/首块被串行队列处理并打开临时文件。
            time.sleep(0.3)
            before = tmp_count(self.server)
            self.assertGreaterEqual(before, 1, "上传未创建临时文件")

            # 让第一个上传带着未收满的 body 断开；它只能清理自己的临时文件。
            a_sock.close()
            deadline = time.time() + 3
            while time.time() < deadline and tmp_count(self.server) >= before:
                time.sleep(0.02)
            self.assertLess(tmp_count(self.server), before, "中止的上传没有清理自己的临时文件")

            send_body(b_sock, b[1024 * 1024:], delay=0)
            status, _, body = read_response(b_sock)
            self.assertEqual(status, 200, body)
            self.assertEqual((self.server.root / "race2.bin").read_bytes(), b)
            self.assertTrue(no_tmp(self.server))
        finally:
            a_sock.close()
            if b_sock is not None:
                b_sock.close()

    def _wait_tmp(self, count):
        deadline = time.time() + 3
        while time.time() < deadline and tmp_count(self.server) < count:
            time.sleep(0.02)
        self.assertGreaterEqual(tmp_count(self.server), count, "上传未创建临时文件")

    def test_get_crosses_chunk_boundary(self):
        """AC-15：3MiB+偏移的文件，GET 的 CL 和字节完全一致。"""
        data = random.Random(11).randbytes(3 * 1024 * 1024 + 12345)
        self.assertEqual(put(self.server, "get.bin", data)[0], 200)
        status, cl, body = get(self.server, "get.bin")
        self.assertEqual(status, 200)
        self.assertEqual(int(cl), len(data))
        self.assertEqual(body, data)

    def test_get_empty_file(self):
        """AC-20/GET：CL=0 的空文件。"""
        self.assertEqual(put(self.server, "empty.bin", b"")[0], 200)
        self.assertTrue((self.server.root / "empty.bin").exists())
        self.assertTrue(no_tmp(self.server))
        status, cl, body = get(self.server, "empty.bin")
        self.assertEqual((status, int(cl), body), (200, 0, b""))
        self.assertEqual(manifest(self.server)["empty.bin"]["h"], sha256(b""))

    def test_second_put_wins_and_hash_not_stale(self):
        """AC-19：连续 PUT 同路径，最终内容和哈希都以第二次为准。"""
        a = random.Random(3).randbytes(2 * 1024 * 1024)
        b = random.Random(4).randbytes(3 * 1024 * 1024)
        self.assertEqual(put(self.server, "same.bin", a)[0], 200)
        self.assertEqual(put(self.server, "same.bin", b)[0], 200)
        self.assertEqual((self.server.root / "same.bin").read_bytes(), b)
        self.assertTrue(no_tmp(self.server))
        m = manifest(self.server)["same.bin"]
        self.assertEqual((m["s"], m["h"]), (len(b), sha256(b)))

    def test_missing_content_length_411(self):
        """AC-16：PUT 缺 Content-Length → 411，且不建目标文件。"""
        with socket.create_connection(("127.0.0.1", self.server.port), timeout=10) as s:
            s.sendall(put_head("nolen.bin", None))
            status, _, _ = read_response(s)
        self.assertEqual(status, 411)
        self.assertFalse((self.server.root / "nolen.bin").exists())
        self.assertTrue(no_tmp(self.server))


class BodyLimitTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        build_harness()

    def setUp(self):
        self.server = Server({"NETSYNC_MAX_BODY_BYTES": "1048576"})

    def tearDown(self):
        self.server.stop()

    def test_body_too_large_413_before_write(self):
        """AC-18：超过 NETSYNC_MAX_BODY_BYTES → 413，不创建临时文件。"""
        with socket.create_connection(("127.0.0.1", self.server.port), timeout=10) as s:
            # 只发 head，不跟着发 body；413 必须在校验长度后立即返回
            s.sendall(put_head("too.bin", 2 * 1024 * 1024))
            status, _, _ = read_response(s)
        self.assertEqual(status, 413)
        self.assertFalse((self.server.root / "too.bin").exists())
        self.assertTrue(no_tmp(self.server))


@unittest.skipUnless(os.environ.get("NETSYNC_SLOW_TESTS"), "set NETSYNC_SLOW_TESTS=1")
class RssTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        build_harness()

    def test_rss_after_put_get_round(self):
        """5×1GiB 在本机太慢；用 2×64MiB 验证 RSS 不随传输量线性增长。"""
        server = Server()
        try:
            base = server.rss_kb()
            data = random.Random(5).randbytes(64 * 1024 * 1024)
            for i in range(2):
                self.assertEqual(put(server, f"rss{i}.bin", data)[0], 200)
                status, cl, body = get(server, f"rss{i}.bin")
                self.assertEqual((status, int(cl)), (200, len(data)))
                self.assertEqual(hashlib.sha256(body).digest(), hashlib.sha256(data).digest())
            end = server.rss_kb()
            self.assertLess(end, 64 * 1024, f"RSS {end}KB after round")
            self.assertLess(end - base, 48 * 1024, f"RSS grew {end - base}KB")
        finally:
            server.stop()


if __name__ == "__main__":
    unittest.main(verbosity=2)
