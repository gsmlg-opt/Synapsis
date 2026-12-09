"""Run with python3 on macOS. Only a synthetic worker is launched, with no audio access."""
import os
from pathlib import Path
import platform
import plistlib
import signal
import struct
import subprocess
import tempfile
import time
import unittest


VOICE = Path(__file__).resolve().parents[3] / "priv" / "voice"


@unittest.skipUnless(platform.system() == "Darwin", "requires macOS LaunchServices")
class LauncherTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.directory = tempfile.TemporaryDirectory(prefix="synapsis-audio-test-")
        cls.addClassCleanup(cls.directory.cleanup)
        root = Path(cls.directory.name)
        cls.app = root / "Synthetic Worker Host.app"
        cls.tmp = root / "private FIFOs"
        cls.tmp.mkdir()
        mac = cls.app / "Contents" / "MacOS"
        mac.mkdir(parents=True)
        fb = root / "Fixture.swift"
        # This test bundle never calls AVFoundation's permission API.
        fb.write_text("@main struct Fixture { static func main() { launchMediaWorker { $0(true) } } }")
        (mac.parent / "Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": "org.gsmlg.synapsis.tests.media-launcher",
            "CFBundleName": "Synthetic Worker Host",
            "CFBundleExecutable": "fixture",
            "CFBundleVersion": "1",
            "CFBundlePackageType": "APPL",
            "LSUIElement": True,
        }))
        subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-D", "MACOS_AUDIO_LAUNCHER_TEST",
                        str(VOICE / "macos_audio.swift"), str(fb), "-o", str(mac / "fixture")],
                       check=True, timeout=90)
        subprocess.run(["/usr/bin/codesign", "-s", "-", str(cls.app)], check=True, timeout=20)

        worker = root / "runtime" / "bin" / "synapsis_host_audio"
        worker.parent.mkdir(parents=True)
        worker.write_text("""#!/usr/bin/python3
import os, struct, sys, time
assert sys.argv[1:4] == ['eval', 'Synapsis.Voice.AudioEndpoint.MediaWorker.run()', '--launcher-pid-file']
n, = struct.unpack('>I', sys.stdin.buffer.read(4))
body = sys.stdin.buffer.read(n)
sys.stdout.buffer.write(struct.pack('>I', len(body)) + body)
sys.stdout.buffer.flush()
if body == b'wait':
    time.sleep(60)
if body == b'fail':
    sys.exit(7)
""")
        worker.chmod(0o700)

    def start(self):
        return subprocess.Popen(["/bin/sh", str(VOICE / "macos_audio.sh"), str(self.app)],
                                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                env={**os.environ, "TMPDIR": str(self.tmp)})

    def test_final_packet_survives_half_closed_input(self):
        payload = bytes(range(256)) * 600
        packet = struct.pack(">I", len(payload)) + payload
        with self.start() as bridge:
            output, errors = bridge.communicate(packet, timeout=10)
        self.assertEqual((bridge.returncode, output), (0, packet), errors)
        self.assertEqual(list(self.tmp.iterdir()), [])

    def test_worker_is_reaped_if_signed_app_is_killed(self):
        with self.start() as bridge:
            bridge.stdin.write(b"\0\0\0\4wait")
            bridge.stdin.flush()
            deadline = time.monotonic() + 8
            while time.monotonic() < deadline:
                found = list(self.tmp.glob("synapsis-audio.*/worker.pid"))
                if found:
                    break
                time.sleep(0.02)
            self.assertTrue(found, "worker failed to start")
            worker = int(found[0].read_text())
            app = int(found[0].with_name("app.pid").read_text())
            os.kill(app, signal.SIGKILL)
            bridge.wait(timeout=5)
            with self.assertRaises(ProcessLookupError):
                os.kill(worker, 0)
        self.assertEqual(list(self.tmp.iterdir()), [])

    def test_worker_exit_status_reaches_the_port(self):
        with self.start() as bridge:
            packet = b"\0\0\0\4fail"
            output, errors = bridge.communicate(packet, timeout=10)
        self.assertEqual((bridge.returncode, output), (7, packet), errors)


if __name__ == "__main__":
    unittest.main()
