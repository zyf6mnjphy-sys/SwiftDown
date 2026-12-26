"""Run SwiftDown's download engine against a loopback-only range server."""

import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import time
import unittest
import uuid


ROOT = Path(__file__).resolve().parents[1]
DATA = hashlib.shake_128(b"SwiftDown").digest(2 * 1024 * 1024 + 17)
PREFIX = 32768


class RangeHandler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def reject(self):
        self.server.rejected_at = time.monotonic()
        self.send_response(429)
        self.send_header("Retry-After", "60" if self.path == "/queue" else "1")
        self.end_headers()

    def do_GET(self):
        server = self.server
        header = self.headers.get("Range")
        with server.lock:
            server.requests.append((header, time.monotonic()))
            number = len(server.requests)
        if self.path == "/probe" and number == 1:
            # A different download claims this name before the throttled task starts writing.
            server.partial.write_bytes(b"other task")
        if self.path == "/always" or (self.path in ("/probe", "/pause", "/queue") and number == 1):
            return self.reject()
        if self.path == "/forbidden":
            self.send_response(403)
            self.end_headers()
            return

        start, end = (map(int, header[6:].split("-")) if header else (0, len(DATA) - 1))
        initial = self.path == "/parallel" and number in (2, 3)
        if initial and start > 0:
            # Wait for the sibling's partial response to reach disk before throttling it.
            with server.partial.open("rb", buffering=0) as file:
                deadline = time.monotonic() + 3
                while file.read(PREFIX) != DATA[:PREFIX] and time.monotonic() < deadline:
                    time.sleep(0.01)
                    file.seek(0)
            return self.reject()

        if self.path == "/legacy" or (self.path == "/parallel" and number > 3):
            server.retried.set()
            # Hold the response open long enough to expose concurrent range requests.
            time.sleep(0.1)
            with server.lock:
                if number != len(server.requests):
                    server.overlap = True

        self.send_response(206 if header else 200)
        if header:
            self.send_header("Content-Range", f"bytes {start}-{end}/{len(DATA)}")
        self.send_header("Content-Length", str(end - start + 1))
        self.end_headers()
        if initial:
            self.wfile.write(DATA[:PREFIX])
            server.retried.wait(5)
        else:
            self.wfile.write(DATA[start:end + 1])


class RateLimitTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        temp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(temp.cleanup)
        cls.harness = Path(temp.name) / "harness"
        subprocess.run(["swiftc", "-swift-version", "5", ROOT / "Sources/Models.swift",
                        ROOT / "Sources/DownloadDeduplicator.swift", ROOT / "Sources/DownloadEngine.swift",
                        ROOT / "Tests/RateLimitHarness.swift",
                        "-o", cls.harness], check=True, timeout=120)

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name).resolve()
        server = self.server = ThreadingHTTPServer(("127.0.0.1", 0), RangeHandler)
        self.addCleanup(server.server_close)
        server.lock = threading.Lock()
        server.requests = []
        server.retried = threading.Event()
        server.overlap = False
        server.partial = self.home / "file.bin.swdownload"
        self.base = f"http://127.0.0.1:{server.server_port}/"
        threading.Thread(target=server.serve_forever, args=(0.05,), daemon=True).start()
        self.addCleanup(server.shutdown)
        self.addCleanup(server.retried.set)

    def run_engine(self, mode, expected="completed"):
        env = dict(os.environ, HOME=str(self.home), CFFIXED_USER_HOME=str(self.home))
        result = subprocess.check_output([self.harness, self.home, self.base + mode, mode],
                                         env=env, text=True, timeout=12)
        self.assertEqual(result.strip(), expected)
        if expected == "completed":
            filename = "next.bin" if mode == "queue" else "file.bin"
            self.assertTrue((self.home / filename).read_bytes() == DATA, "File contents differ")
            self.assertFalse(self.server.overlap, "Retries must use one range at a time")
        return [header for header, _ in self.server.requests]

    def test_probe_waits_for_retry_after(self):
        headers = self.run_engine("probe")
        self.assertEqual(headers, ["bytes=0-0", None])
        self.assertEqual(self.server.partial.read_bytes(), b"other task")
        self.assertGreaterEqual(self.server.requests[1][1] - self.server.rejected_at, 0.95)

    def test_http_date_and_fallback_backoff(self):
        self.assertEqual(self.run_engine("deadlines", "5\n10\n20\n40\n60"), [])

    def test_persistent_rate_limit_stops_after_four_retries(self):
        headers = self.run_engine("always", "服务器限流 (HTTP 429)，请稍后重试")
        self.assertEqual(headers, ["bytes=0-0"] + [None] * 4)
        self.assertFalse((self.home / "file.bin").exists())

    def test_other_http_errors_are_not_retried(self):
        self.assertEqual(self.run_engine("forbidden", "HTTP 错误 403"), ["bytes=0-0", None])

    def test_waiting_releases_download_slot(self):
        headers = self.run_engine("queue")
        self.assertEqual(headers[:2], ["bytes=0-0", "bytes=0-0"])
        self.assertEqual(len(headers), 4)  # The second task still gets its two ranges.

    def test_parallel_download_resumes_partial_range_serially(self):
        headers = self.run_engine("parallel")
        half = len(DATA) // 2
        self.assertEqual(headers[3:], [f"bytes={PREFIX}-{half - 1}", f"bytes={half}-{len(DATA) - 1}"])
        self.assertGreaterEqual(self.server.requests[3][1] - self.server.rejected_at, 0.95)

    def test_pause_cancels_pending_retry(self):
        self.assertEqual(self.run_engine("pause", "paused"), ["bytes=0-0"])

    def test_retry_legacy_failure_keeps_eight_segment_offsets(self):
        segments, expected = [], []
        size = len(DATA) // 8
        with self.server.partial.open("wb") as file:
            for index in range(8):
                start = index * size
                end = len(DATA) - 1 if index == 7 else start + size - 1
                # Segment 1 reached disk before its completion callback.
                count = size if index < 2 else index * 101
                file.seek(start)
                file.write(DATA[start:start + count])
                segments.append(dict(index=index, startByte=start, endByte=end,
                                     downloadedBytes=count, completed=index == 0))
                if count < size:
                    expected.append(f"bytes={start + count}-{end}")
        task = dict(id=str(uuid.uuid4()), url=self.base + "legacy", filename="file.bin",
                    destinationDirectory=str(self.home), tempFilePath=str(self.server.partial),
                    totalBytes=len(DATA), downloadedBytes=sum(s["downloadedBytes"] for s in segments),
                    supportsRanges=True, segmentCount=8, segments=segments, status="failed",
                    errorMessage="HTTP 错误 429", createdAt=0)
        (self.home / "tasks.json").write_text(json.dumps([task]))
        self.assertEqual(self.run_engine("legacy"), expected)


if __name__ == "__main__":
    unittest.main(verbosity=2)
