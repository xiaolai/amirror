"""Verify `send-text.pl ... get` using scrcpy GET_CLIPBOARD (type 8, copy_key=NONE)."""

import os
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
    args = sys.argv[8:]
    if args == ["get-state"]:
        print(os.environ.get("FIXTURE_STATE", "device"))
    elif args[:2] == ["forward", "tcp:0"]:
        print(os.environ["FIXTURE_PORT"])
    else:
        assert args[0] in {"push", "forward", "shell"}


class Control(socketserver.StreamRequestHandler):
    def handle(self):
        self.wfile.write(b"\0")
        kind = self.rfile.read(1)
        if not kind:
            return
        assert kind == b"\x08", f"Expected GET_CLIPBOARD (0x08), got {kind!r}"
        copy_key = self.rfile.read(1)
        assert copy_key == b"\x00", f"Expected copy_key=NONE (0x00), got {copy_key!r}"
        self.server.requests.append((kind[0], copy_key[0]))
        if self.server.raw_reply is not None:
            self.wfile.write(self.server.raw_reply)
        else:
            data = self.server.clipboard_value.encode("utf-8")
            self.wfile.write(struct.pack(">BI", 0, len(data)) + data)


def run_get(sender, adb, tmp, port, state="device"):
    env = {
        **os.environ,
        "TMPDIR": tmp,
        "FIXTURE_PORT": str(port),
        "FIXTURE_STATE": state,
    }
    return subprocess.run(
        ["/usr/bin/perl", sender, adb, "fixture", "5039", "get"],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        env=env,
        timeout=15,
    )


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
        server.requests = []
        server.clipboard_value = ""
        server.raw_reply = None
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        port = server.server_address[1]

        try:
            # 1. ASCII clipboard
            server.clipboard_value = "Secret-Token-12345"
            res = run_get(sender, adb, tmp, port)
            assert res.returncode == 0, res.stderr.decode()
            assert res.stdout == b"Secret-Token-12345", res.stdout
            assert b"Secret-Token-12345" not in res.stderr

            # 2. Multi-byte UTF-8 / CJK / emoji clipboard
            cjk = "你好世界 · Android 16 📋"
            server.clipboard_value = cjk
            res = run_get(sender, adb, tmp, port)
            assert res.returncode == 0, res.stderr.decode()
            assert res.stdout.decode("utf-8") == cjk
            assert res.stderr == b""

            # 3. Empty clipboard
            server.clipboard_value = ""
            res = run_get(sender, adb, tmp, port)
            assert res.returncode == 0, res.stderr.decode()
            assert res.stdout == b""

            # 4. Oversized / corrupt length header fails cleanly
            server.raw_reply = struct.pack(">BI", 0, 300_000)
            res = run_get(sender, adb, tmp, port)
            assert res.returncode != 0
            assert b"262130" in res.stderr
            server.raw_reply = None

            # 5. Disconnected device fails cleanly
            res = run_get(sender, adb, tmp, port, state="offline")
            assert res.returncode != 0
            assert b"Unlock and authorize" in res.stderr

            # Verify all 4 socket requests sent exact GET_CLIPBOARD (8, 0)
            assert server.requests == [(8, 0), (8, 0), (8, 0), (8, 0)], server.requests
        finally:
            server.shutdown()
    print("send-text.pl GET_CLIPBOARD smoke passed (5 cases).")


if __name__ == "__main__":
    if sys.argv[1:] and sys.argv[1] == "--fake-adb":
        fake_adb()
    else:
        smoke()
