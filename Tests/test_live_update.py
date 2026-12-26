"""macOS: python3 Tests/test_live_update.py

Exercise only the bundle installer. Both apps, their signed native hosts and
the entire installation destination are disposable test fixtures.
"""

import json
import os
from pathlib import Path
import plistlib
import select
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
INSTALLER = ROOT / "Scripts" / "install-bundle.sh"
HOST = Path("Contents/MacOS/swiftdown-native-host")

# A tiny persistent native messaging host. Each request is a JSON integer.
# Compile the version into the executable so the old process cannot accidentally
# report the new version by reopening a file at the installation path.
HOST_CODE = r"""
#include <stdint.h>
#include <stdio.h>
int main(void) {
    uint32_t size;
    char request[32], reply[96];
    while (fread(&size, sizeof size, 1, stdin) == 1) {
        if (size >= sizeof request || fread(request, 1, size, stdin) != size) return 1;
        request[size] = 0;
        size = snprintf(reply, sizeof reply, "{\"version\":%d,\"id\":%s}", VERSION, request);
        fwrite(&size, sizeof size, 1, stdout);
        fwrite(reply, 1, size, stdout);
        if (fflush(stdout) != 0) return 1;
    }
    return 0;
}
"""


@unittest.skipUnless(sys.platform == "darwin", "requires macOS code signing and directory exchange")
class LiveUpdateTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="SwiftDown update ")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.env = dict(os.environ, HOME=str(self.root), CFFIXED_USER_HOME=str(self.root),
                        TMPDIR=str(self.root), CLANG_MODULE_CACHE_PATH=str(self.root / "modules"))
        self.target = self.root / "Test Apps" / "SwiftDown.app"
        self.make_app(self.target, 1)

    def command(self, *args, check=True, **kwargs):
        return subprocess.run(args, cwd=self.root, env=self.env, check=check,
                              timeout=60, text=True, **kwargs)

    def make_app(self, app, version, bundle_id="com.personal.swiftdown"):
        host = app / HOST
        host.parent.mkdir(parents=True)
        info = plistlib.loads((ROOT / "Resources/Info.plist").read_bytes())
        info.update(CFBundleVersion=str(version), CFBundleIdentifier=bundle_id)
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
        self.command("clang", "-x", "c", f"-DVERSION={version}", "-", "-o", host, input=HOST_CODE)
        shutil.copy2(host, host.with_name("SwiftDown"))
        self.command("codesign", "--force", "--deep", "--sign", "-", app)
        self.command("codesign", "--verify", "--deep", "--strict", app)

    def connect(self):
        proc = subprocess.Popen([self.target / HOST], cwd=self.root, env=self.env,
                                stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0)
        def close_host():
            with proc:
                proc.kill()

        self.addCleanup(close_host)
        return proc

    def exchange(self, proc, version, ident):
        def read_exact(count):
            data = bytearray()
            while len(data) < count:
                self.assertTrue(select.select([proc.stdout], [], [], 5)[0], "Host timed out")
                chunk = proc.stdout.read(count - len(data))
                self.assertTrue(chunk, "Host disconnected")
                data.extend(chunk)
            return data

        payload = json.dumps(ident).encode()
        proc.stdin.write(struct.pack("<I", len(payload)) + payload)
        size, = struct.unpack("<I", read_exact(4))
        self.assertLess(size, 1024)
        self.assertEqual(json.loads(read_exact(size)), {"version": version, "id": ident})

    def test_existing_pipe_survives_and_new_connections_use_update(self):
        source = self.root / "Build" / "SwiftDown.app"
        self.make_app(source, 2)
        old = self.connect()
        self.exchange(old, 1, 100)
        self.command("/bin/bash", INSTALLER, source, self.target)
        self.command("codesign", "--verify", "--deep", "--strict", self.target)
        self.exchange(old, 1, 101)
        self.exchange(self.connect(), 2, 102)
        self.exchange(old, 1, 103)

    def test_damaged_update_leaves_installation_intact(self):
        source = self.root / "Damaged" / "SwiftDown.app"
        self.make_app(source, 2)
        (source / HOST).write_bytes(b"truncated")
        installed = self.target.stat().st_ino
        old = self.connect()
        self.exchange(old, 1, 200)
        result = self.command("/bin/bash", INSTALLER, source, self.target, check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.target.stat().st_ino, installed)
        self.command("codesign", "--verify", "--deep", "--strict", self.target)
        self.exchange(old, 1, 201)
        self.exchange(self.connect(), 1, 202)

    def test_signed_bundle_with_unrelated_id_is_protected(self):
        other = self.root / "Other Apps" / "SwiftDown.app"
        self.make_app(other, 2, bundle_id="local.test.unrelated")
        for source, target in [(self.target, other), (other, self.target)]:
            with self.subTest(target=target):
                installed = target.stat().st_ino
                result = self.command("/bin/bash", INSTALLER, source, target, check=False)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(target.stat().st_ino, installed)
                self.command("codesign", "--verify", "--deep", "--strict", target)


if __name__ == "__main__":
    unittest.main(verbosity=2)
