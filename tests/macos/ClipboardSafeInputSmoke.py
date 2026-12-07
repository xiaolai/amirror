"""Verify clipboard-safe ASCII INJECT_TEXT and CJK clipboard save/restore in send-text.pl."""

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
from pathlib import Path


def fake_adb():
    root = Path(os.environ["FIXTURE_DIR"])
    args = sys.argv[8:]
    if args == ["get-state"]:
        print("device")
    elif args[:2] == ["forward", "tcp:0"]:
        print(os.environ["FIXTURE_PORT"])
    elif args[:2] == ["shell", "input"]:
        with (root / "events.log").open("a") as log:
            log.write("KEY:" + " ".join(args[2:]) + "\n")
    else:
        assert args[0] in {"push", "forward", "shell"}


class Control(socketserver.StreamRequestHandler):
    def handle(self):
        self.wfile.write(b"\0")
        self.server.connected.put(True)
        while kind := self.rfile.read(1):
            if kind == b"\x01":
                # SC_CONTROL_MSG_TYPE_INJECT_TEXT
                size = struct.unpack(">I", self.rfile.read(4))[0]
                text = self.rfile.read(size).decode("utf-8")
                self.server.injected.append(text)
            elif kind == b"\x09":
                sequence, paste, size = struct.unpack(">QBI", self.rfile.read(13))
                assert paste == 0
                value = self.rfile.read(size).decode("utf-8")
                self.server.clipboard_history.append(value)
                self.server.clipboard_value = value
                self.wfile.write(struct.pack(">BQ", 1, sequence))
            elif kind == b"\x08":
                assert self.rfile.read(1) == b"\0"
                data = self.server.clipboard_value.encode("utf-8")
                self.wfile.write(struct.pack(">BI", 0, len(data)) + data)
            else:
                raise AssertionError(f"Unexpected control message type: {kind!r}")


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
        server.clipboard_value = "User Saved Clipboard"
        server.clipboard_history = []
        server.injected = []
        server.connected = queue.Queue()
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()

        env = {**os.environ, "TMPDIR": tmp, "FIXTURE_DIR": tmp, "FIXTURE_PORT": str(server.server_address[1])}
        child = subprocess.Popen(
            ["/usr/bin/perl", sender, adb, "fixture", "5039", "ime", "0"],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env,
        )
        try:
            frames = [b"AHello direct ASCII!", "P你好世界".encode("utf-8")]
            payload = b"".join(struct.pack(">I", len(f)) + f for f in frames)
            stdout, stderr = child.communicate(input=payload, timeout=15)
            assert child.returncode == 0, stderr.decode()
            assert stdout == b"OK\nOK\n", stdout
            # 1. ASCII frame used direct INJECT_TEXT without touching clipboard!
            assert server.injected == ["Hello direct ASCII!"], server.injected
            # 2. CJK frame pasted "你好世界" and restored "User Saved Clipboard"!
            assert server.clipboard_history == ["你好世界", "User Saved Clipboard"], server.clipboard_history
            assert server.clipboard_value == "User Saved Clipboard"
            # 3. Only ONE paste keyevent (for CJK), ZERO for ASCII!
            events = (root / "events.log").read_text().splitlines()
            assert events == ["KEY:-d 0 keyevent 279"], events
        finally:
            server.shutdown()
    print("Clipboard-safe ASCII INJECT_TEXT and CJK clipboard save/restore passed.")


if __name__ == "__main__":
    if sys.argv[1:] and sys.argv[1] == "--fake-adb":
        fake_adb()
    else:
        smoke()
