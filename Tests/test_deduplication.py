"""Exercise SwiftDown with temporary homes, local-only transfers and a private bridge."""
from concurrent.futures import ThreadPoolExecutor
from http.client import HTTPConnection
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import select
import socket
import struct
import subprocess
import tempfile
import threading
import time
import unittest
from urllib.parse import urlsplit


ROOT = Path(__file__).resolve().parents[1]


class AssetServer(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        path = urlsplit(self.path).path
        if path in ("/one", "/two", "/short-a", "/short-b", "/archive-a.zip", "/archive-b.zip",
                    "/limited-one.zip", "/limited-two.zip"):
            if path.startswith("/limited"):
                target = "/limited-asset"
            elif path.startswith("/short"):
                target = "/raw"
            elif path.startswith("/archive"):
                target = "/archive"
            else:
                target = "/asset"
            self.send_response(302)
            self.send_header("Location", target + "?sig=" + path[1:])
            self.end_headers()
            return
        if path == "/bad":
            self.send_error(403)
            return
        body = b"SwiftDown"
        probe = self.headers.get("Range") == "bytes=0-0"
        if probe:
            self.server.probes.append(path)
            if path in self.server.probe_barriers:
                self.server.probe_barriers[path].wait(10)
        else:
            self.server.transfers.append(path)
        if (probe and path in ("/limited-asset", "/cooldown-redirect")) or path == "/cooldown-long":
            self.send_response(429)
            self.send_header("Retry-After", "60" if path == "/cooldown-long" else "1")
            self.end_headers()
            return
        if path == "/cooldown-redirect":
            self.send_response(302)
            self.send_header("Location", "/asset?sig=retry")
            self.end_headers()
            return
        if path in ("/raw", "/archive"):
            # Ignore Range and omit Content-Disposition. A probe that buffers
            # the entire response would block here before authorizing transfer.
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            if probe:
                self.wfile.write(body[:1])
                if path == "/raw":
                    self.server.started.wait(12)
            else:
                self.server.started.set()
                self.wfile.write(body)
            return
        self.send_response(206 if probe else 200)
        if probe:
            self.send_header("Content-Range", f"bytes 0-0/{len(body)}")
            body = body[:1]
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Content-Disposition", f'attachment; filename="{path[1:]}.bin"')
        self.end_headers()
        self.wfile.write(body)


class DeduplicationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        temp = tempfile.TemporaryDirectory(prefix="SwiftDownDedup-")
        cls.addClassCleanup(temp.cleanup)
        cls.root = Path(temp.name).resolve()
        cls.driver = cls.root / "driver"
        cls.host = cls.root / "host"
        sources = ROOT / "Sources"
        # Keep support files and the bridge local to the fixture. Never launch the installed app.
        engine = (sources / "DownloadEngine.swift").read_text()
        host = (ROOT / "NativeHost/main.swift").read_text()
        if engine.count("17823") != 1 or host.count("17823") != 1 or host.count('"/usr/bin/open"') != 1:
            raise RuntimeError("Check test isolation before running the bridge")
        home = "FileManager.default.homeDirectoryForCurrentUser"
        if engine.count(home) != 3 or host.count(home) != 1:
            raise RuntimeError("Cannot redirect support files safely")
        fixture = "URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)"
        engine = engine.replace(home, fixture)
        host = host.replace(home, fixture)
        (cls.root / "DownloadEngine.swift").write_text(engine.replace("17823", "UInt16(CommandLine.arguments[3])!"))
        host = host.replace("17823", r"\(CommandLine.arguments[1])").replace('"/usr/bin/open"', '"/usr/bin/false"')
        (cls.root / "main.swift").write_text(host)
        inputs = [p for p in sources.glob("*.swift") if p.name not in ("main.swift", "DownloadEngine.swift")]
        subprocess.run(["swiftc", "-swift-version", "5", *inputs, cls.root / "DownloadEngine.swift",
                        ROOT / "Tests/DeduplicationTests.swift", "-o", cls.driver], check=True, timeout=120)
        subprocess.run(["swiftc", "-swift-version", "5", cls.root / "main.swift", "-o", cls.host],
                       check=True, timeout=120)

    def setUp(self):
        self.home = self.root / self._testMethodName
        self.home.mkdir()
        self.env = dict(os.environ, HOME=str(self.home), CFFIXED_USER_HOME=str(self.home))

    def run_driver(self, *args):
        subprocess.run([self.driver, self.home, *args], env=self.env, cwd=self.home, timeout=30, check=True)

    def test_keys_states_and_destinations(self):
        self.run_driver("rules")

    def test_badge_pixels_in_light_and_dark_appearances(self):
        self.run_driver("icons")

    def test_empty_filenames_and_failed_retries(self):
        self.run_driver("filenames")

    def asset_server(self):
        server = ThreadingHTTPServer(("127.0.0.1", 0), AssetServer)
        self.addCleanup(server.server_close)
        server.probes, server.transfers = [], []
        server.probe_barriers = {}
        server.started = threading.Event()
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.shutdown)
        return server

    def test_redirect_race_and_unread_lifecycle(self):
        server = self.asset_server()
        server.probe_barriers = {path: threading.Barrier(2) for path in ("/asset", "/raw", "/archive")}
        self.run_driver("transfers", f"http://127.0.0.1:{server.server_port}")
        self.assertEqual(server.probes.count("/asset"), 2)
        self.assertEqual(server.probes.count("/raw"), 2)
        self.assertEqual(server.probes.count("/archive"), 2)
        self.assertEqual(server.transfers, ["/asset", "/other", "/other", "/raw", "/archive"])

    def test_redirected_429_probes_deduplicate_and_preserve_retry(self):
        server = self.asset_server()
        server.probe_barriers = {"/limited-asset": threading.Barrier(2)}
        self.run_driver("limited-redirects", f"http://127.0.0.1:{server.server_port}")
        self.assertEqual(server.probes, ["/limited-asset"] * 2)
        self.assertEqual(server.transfers, ["/limited-asset"])

    def test_direct_retry_redirect_skips_existing_completed_content(self):
        server = self.asset_server()
        self.run_driver("retry-redirect", f"http://127.0.0.1:{server.server_port}")
        self.assertEqual(server.probes, ["/asset", "/cooldown-redirect"])
        self.assertEqual(server.transfers, ["/asset", "/cooldown-redirect", "/asset"])

    def native_downloads(self, port, downloads):
        msg = {"id": 1, "type": "create_downloads", "create_downloads": {"downloads": downloads}}
        packet = json.dumps(msg).encode()
        reply = subprocess.run([self.host, str(port)], env=self.env, cwd=self.home,
                               input=struct.pack("<I", len(packet)) + packet, stdout=subprocess.PIPE,
                               check=True, timeout=15).stdout
        self.assertEqual(struct.unpack("<I", reply[:4])[0], len(reply) - 4)
        self.assertEqual(json.loads(reply[4:])["result"], "1")

    def test_native_batch_retries_after_rejected_submission(self):
        class Bridge(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                self.send_response(200)
                self.send_header("Content-Length", "11")
                self.end_headers()
                self.wfile.write(b'{"ok":true}')

            def do_POST(self):
                self.server.downloads.append(json.loads(self.rfile.read(int(self.headers["Content-Length"]))))
                accepted = len(self.server.downloads) > 1
                body = json.dumps({"ok": accepted}).encode()
                self.send_response(200 if accepted else 503)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        server = ThreadingHTTPServer(("127.0.0.1", 0), Bridge)
        server.downloads = []
        self.addCleanup(server.server_close)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.shutdown)
        url = "https://example.invalid/retry.zip?sig=secret"
        self.native_downloads(server.server_port, [
            {"url": " \n", "originalUrl": url, "suggestedName": " \t", "filename": " desired.bin "},
            {"url": url + "#retry", "suggestedName": " \n"},
            {"url": url + "#duplicate"},
        ])
        self.assertEqual(len(server.downloads), 2)
        self.assertEqual(server.downloads[0], {"url": url, "filename": "desired.bin"})
        self.assertEqual(server.downloads[1], {"url": url + "#retry"})
        log = (self.home / "Library/Application Support/SwiftDown/native-host.log").read_text()
        self.assertIn("POST /download HTTP 503", log)
        self.assertEqual(log.count("skipped batch duplicate"), 1)
        self.assertNotIn("secret", log)

    def start_bridge(self, mode="bridge"):
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        bridge = subprocess.Popen([self.driver, self.home, mode, str(port)], env=self.env,
                                  cwd=self.home, stdout=subprocess.PIPE)
        self.addCleanup(bridge.stdout.close)
        self.addCleanup(bridge.wait, timeout=5)
        self.addCleanup(bridge.kill)
        self.assertTrue(select.select([bridge.stdout], [], [], 15)[0])
        self.assertEqual(bridge.stdout.readline(), b"ready\n")

        def call(path, payload=None):
            conn = HTTPConnection("127.0.0.1", port, timeout=5)
            try:
                conn.request("POST" if payload else "GET", path, json.dumps(payload) if payload else None)
                response = conn.getresponse()
                self.assertEqual(response.status, 200)
                obj = json.loads(response.read())
                self.assertTrue(obj["ok"])
                return obj
            finally:
                conn.close()

        return port, call

    def test_concurrent_bridge_and_native_acceptance(self):
        port, call = self.start_bridge()
        url = "https://example.invalid/file?file=1&sig=secret"
        def submit(n):
            name = [None, "", " \t\n"][n % 3]
            return call("/download", {"url": f"{url}{n}#{n}", "filename": name})

        with ThreadPoolExecutor(max_workers=12) as pool:
            replies = list(pool.map(submit, range(36)))
        self.assertEqual(len({r["id"] for r in replies}), 1)
        self.assertEqual(sum(bool(r.get("skipped") and r.get("duplicate")) for r in replies), 35)
        self.assertEqual({r["filename"] for r in replies}, {"file"})
        self.native_downloads(port, [{"url": url}, {"url": url + "#again"}])
        log = (self.home / "Library/Application Support/SwiftDown/native-host.log").read_text()
        self.assertEqual(log.count("POST /download HTTP 200 skipped=true"), 1)
        self.assertIn("skipped batch duplicate", log)
        self.assertNotIn("secret", log)
        self.assertEqual(len(call("/tasks")["tasks"]), 1)

    def test_cooldown_bridge_and_native_duplicates_stay_accepted(self):
        server = self.asset_server()
        port, call = self.start_bridge("bridge-cooldown")
        url = f"http://127.0.0.1:{server.server_port}/cooldown-long?sig=secret"
        first = call("/download", {"url": url})
        deadline = time.monotonic() + 5
        while True:
            tasks = call("/tasks")["tasks"]
            if len(tasks) == 1 and tasks[0]["status"] == "queued":
                break
            self.assertLess(time.monotonic(), deadline, "Task did not enter 429 cooldown")
            time.sleep(0.01)
        with ThreadPoolExecutor(max_workers=12) as pool:
            replies = list(pool.map(lambda n: call("/download", {"url": f"{url}{n}#{n}"}), range(36)))
        self.assertTrue(all(r.get("skipped") and r.get("duplicate") and r["id"] == first["id"] for r in replies))
        self.native_downloads(port, [{"url": url}, {"url": url + "#again"}])
        self.assertEqual(len(call("/tasks")["tasks"]), 1)
        self.assertEqual(server.probes, ["/cooldown-long"])
        self.assertEqual(server.transfers, [])


if __name__ == "__main__":
    unittest.main(verbosity=2)
