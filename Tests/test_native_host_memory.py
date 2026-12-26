"""macOS: python3 Tests/test_native_host_memory.py

Exercise the persistent native messaging host over pipes without a browser.
Only the support directory is redirected in the temporary build. No downloads
or options actions are submitted, so SwiftDown and its HTTP bridge stay idle.
"""

import json
from pathlib import Path
import signal
import struct
import subprocess
import tempfile
import unittest


SOURCE = Path(__file__).resolve().parents[1] / "NativeHost" / "main.swift"


def frame(payload):
    if not isinstance(payload, bytes):
        payload = json.dumps(payload, ensure_ascii=False).encode("utf-8")
    return struct.pack("<I", len(payload)) + payload


def timed_out(*_):
    raise TimeoutError("Native host stopped responding")


class NativeHostTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        temporary = tempfile.TemporaryDirectory(prefix="SwiftDownTest-")
        cls.addClassCleanup(temporary.cleanup)
        root = Path(temporary.name)
        code = SOURCE.read_text(encoding="utf-8")
        home = "FileManager.default.homeDirectoryForCurrentUser"
        if code.count(home) != 1:
            raise RuntimeError("Cannot safely redirect the native host support directory")
        source = root / "main.swift"
        source.write_text(code.replace(home, "URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)"),
                          encoding="utf-8")
        cls.host = root / "testhost"
        subprocess.run(["swiftc", "-swift-version", "5", "-O", source, "-o", cls.host],
                       check=True, timeout=120)

    def setUp(self):
        home = self.host.parent / self._testMethodName
        self.proc = subprocess.Popen([self.host, home], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        self.addCleanup(self.close_host)
        previous = signal.signal(signal.SIGALRM, timed_out)
        self.addCleanup(signal.signal, signal.SIGALRM, previous)
        self.addCleanup(signal.alarm, 0)
        signal.alarm(120)

    def close_host(self):
        if self.proc.poll() is None:
            self.proc.kill()
        self.proc.wait(timeout=5)
        self.proc.stdin.close()
        self.proc.stdout.close()

    def send(self, payload):
        self.proc.stdin.write(frame(payload))
        self.proc.stdin.flush()

    def exchange(self, ident, kind, expected_error="", **payload):
        self.send(dict(payload, id=ident, type=kind))
        header = self.proc.stdout.read(4)
        self.assertEqual(len(header), 4, "Missing response header")
        size, = struct.unpack("<I", header)
        self.assertLessEqual(size, 1 << 20)
        response = json.loads(self.proc.stdout.read(size))
        self.assertEqual((response["id"], response["type"], response["error"]),
                         (ident, kind, expected_error))
        return response

    def shutdown(self):
        self.exchange("end", "shutdown")
        self.assertEqual(self.proc.wait(timeout=5), 0)
        self.assertEqual(self.proc.stdout.read(), b"")

    def test_protocol_and_recovery(self):
        self.send(b"bad-json")
        self.send(b"[]")
        self.send({"id": 0, "type": "network_request_notification"})
        self.assertIn("version", self.exchange("1", "handshake"))
        self.assertIn("strings", self.exchange(2, "ui_strings"))
        self.assertIn("browser", self.exchange(3, "query_settings")["settings"])
        settings = {"browser": {"menu": {"dllink": "0"}}, "locale": "测试"}
        self.exchange(4, "post_settings", post_settings=settings)
        self.assertEqual(self.exchange(5, "query_settings")["settings"], settings)
        self.assertFalse(self.exchange("6", "key_state")["pressed"])
        self.exchange(7, "create_downloads", "swiftdown_unavailable", create_downloads={"downloads": []})
        self.exchange(8, "fdm_json_task", json="{}")
        self.shutdown()

    def test_eof_during_packet(self):
        self.proc.stdin.write(frame(b"unfinished")[:-1])
        self.proc.stdin.close()
        self.assertEqual(self.proc.wait(timeout=5), 0)
        self.assertEqual(self.proc.stdout.read(), b"")

    def rss_kib(self):
        return int(subprocess.check_output(["ps", "-p", str(self.proc.pid), "-o", "rss="], timeout=5))

    def test_memory_plateaus(self):
        data = {"headers": ["test"] * 20, "text": "测试消息" * 6}
        for kind, count in (("network_request_notification", 50_000), ("video_sniffer", 10_000)):
            # Warm up both the JSON path and the more expensive per-message logging path.
            for i in range(500):
                self.exchange(i + 1, kind, data=data)
            warm = peak = self.rss_kib()
            for i in range(1, count + 1):
                self.exchange(i + 500, kind, data=data)
                if i % 2_500 == 0:
                    peak = max(peak, self.rss_kib())
                    self.assertLess(peak - warm, 24 * 1024, f"{kind} RSS grew after {i} messages (KiB)")
            print(f"{kind}: {count} messages, warm RSS {warm / 1024:.2f} MiB, peak {peak / 1024:.2f} MiB")
        self.shutdown()


if __name__ == "__main__":
    unittest.main(verbosity=2)
