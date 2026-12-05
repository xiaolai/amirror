"""Exercise the bundled text sender with fake ADB and a loopback control socket."""

import os
import queue
import shlex
import shutil
import socketserver
import struct
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path


def fake_adb():
    root = Path(os.environ["FIXTURE_DIR"])
    name = os.environ["FIXTURE_NAME"]
    args = sys.argv[8:]  # Script, flag, six ADB target arguments.
    if args == ["get-state"]:
        print("device")
    elif args[:2] == ["forward", "tcp:0"]:
        print(os.environ["FIXTURE_PORT"])
    elif args[:2] == ["shell", "input"]:
        display = {"main": "7", "panel": "7", "standalone": "12"}.get(name)
        expected = ["-d", display] if display else []
        assert args[2:] == expected + ["keyevent", "279"]
        if name == "main":
            (root / "pasting").touch()
            deadline = time.monotonic() + 6
            while not (root / "release").exists():
                assert time.monotonic() < deadline
                time.sleep(0.01)
        assert (root / "clipboard").read_text() == name
    else:
        assert args[0] in {"push", "forward", "shell"}


class Control(socketserver.StreamRequestHandler):
    def handle(self):
        self.wfile.write(b"\0")
        self.server.connected.put(True)
        while kind := self.rfile.read(1):
            if kind == b"\x09":
                sequence, paste, size = struct.unpack(">QBI", self.rfile.read(13))
                assert paste == 0
                self.server.clipboard.write_bytes(self.rfile.read(size))
                self.wfile.write(struct.pack(">BQ", 1, sequence))
            else:
                assert kind == b"\x08" and self.rfile.read(1) == b"\0"
                data = self.server.clipboard.read_bytes()
                self.wfile.write(struct.pack(">BI", 0, len(data)) + data)


def smoke():
    source = Path(__file__).resolve().parents[2] / "macos/Resources/send-text.pl"
    with tempfile.TemporaryDirectory() as tmp, socketserver.ThreadingTCPServer(("127.0.0.1", 0), Control) as server:
        root = Path(tmp)
        sender = shutil.copy(source, root)
        (root / "scrcpy").mkdir()
        (root / "scrcpy/scrcpy-server").touch()
        adb = root / "adb"
        adb.write_text(f'#!/bin/sh\nexec {shlex.quote(sys.executable)} {shlex.quote(__file__)} --fake-adb "$@"\n')
        adb.chmod(0o700)
        server.clipboard = root / "clipboard"
        server.connected = queue.Queue()
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()

        def start(name, display=None):
            args = ["paste"] if display is None else ["ime", str(display)]
            env = {**os.environ, "TMPDIR": tmp, "FIXTURE_DIR": tmp, "FIXTURE_NAME": name,
                   "FIXTURE_PORT": str(server.server_address[1])}
            child = subprocess.Popen(
                ["/usr/bin/perl", sender, adb, "fixture", "5039", *args],
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env,
            )
            children.append(child)
            body = name.encode()
            if display is not None:
                body = struct.pack(">I", len(body) + 1) + b"T" + body
            child.stdin.write(body)
            child.stdin.close()
            child.stdin = None

        children = []
        try:
            start("main", 7)
            server.connected.get(timeout=5)
            deadline = time.monotonic() + 5
            while not (root / "pasting").exists():
                if children[0].poll() is not None:
                    raise AssertionError(children[0].stderr.read().decode())
                assert time.monotonic() < deadline
                time.sleep(0.01)
            start("panel", 7)
            start("standalone", 12)
            start("send-text")
            for _ in range(3):
                server.connected.get(timeout=5)
            time.sleep(0.2)  # Give all overlapping sessions time to reach the clipboard lock.
            assert server.clipboard.read_text() == "main"
            (root / "release").touch()
            for index, child in enumerate(children):
                stdout, stderr = child.communicate(timeout=10)
                assert child.returncode == 0, stderr.decode()
                assert stdout == (b"OK\n" if index < 3 else b"")
        finally:
            for child in children:
                if child.poll() is None:
                    child.terminate()
                    child.communicate(timeout=10)
            server.shutdown()
    print("Full-device, panel, standalone and Send Text paste transactions share the clipboard lock.")


if __name__ == "__main__":
    if sys.argv[1:] and sys.argv[1] == "--fake-adb":
        fake_adb()
    else:
        smoke()
