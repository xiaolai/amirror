"""Probe the packaged scrcpy-hosted client without a device or a window."""

import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile


ADB_PROBE = """#!/usr/bin/env python3
import json
import os
import stat
import subprocess
import sys

assert sys.argv[1:] == ["start-server"], sys.argv

# Upstream scrcpy redirects the child's stdin after fork. Inspect the
# waiting scrcpy parent as well to catch the socket being on fd 0 at fork.
listed = subprocess.check_output(
    ["/usr/sbin/lsof", "-a", "-p", str(os.getppid()), "-Fftn"], text=True,
)
descriptors = {}
for line in listed.splitlines():
    field, value = line[0], line[1:]
    if field == "f":
        descriptor = descriptors[value] = {}
    elif field in ("t", "n"):
        descriptor[field] = value
parent_sockets = sorted(
    int(fd) for fd, info in descriptors.items()
    if fd.isdigit() and info.get("t") == "unix"
)

sockets = []
for entry in os.listdir("/dev/fd"):
    fd = int(entry)
    try:
        if stat.S_ISSOCK(os.fstat(fd).st_mode):
            sockets.append(fd)
    except OSError:
        # The descriptor used to list /dev/fd can already be closed.
        pass
with open(os.environ["AMIRROR_STDIN_PROBE"], "w") as report:
    json.dump({
        "parent_null_stdin": descriptors["0"].get("n") == "/dev/null",
        "parent_sockets": parent_sockets,
        "null_stdin": os.path.samestat(os.fstat(0), os.stat("/dev/null")),
        "stdin_byte": os.read(0, 1).hex(),
        "sockets": sorted(sockets),
    }, report)
# Stop scrcpy before it does any more ADB work.
sys.exit(1)
"""


def main():
    if len(sys.argv) != 2:
        sys.exit(f"Usage: {sys.argv[0]} /path/to/scrcpy-hosted")
    client = Path(sys.argv[1]).resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="amirror-hosted-stdin-") as temp:
        folder = Path(temp)
        adb = folder / "adb-probe"
        adb.write_text(ADB_PROBE)
        adb.chmod(0o700)
        report = folder / "report.json"
        env = dict(
            os.environ, ADB=str(adb), AMIRROR_STDIN_PROBE=str(report),
            SDL_MAC_BACKGROUND_APP="1",
        )

        for hosted in (False, True):
            if hosted:
                env["AMIRROR_HOST_VIEWER"] = "1"
            else:
                env.pop("AMIRROR_HOST_VIEWER", None)
            peer, stdin = socket.socketpair()
            with peer, stdin:
                peer.sendall(b"x")
                result = subprocess.run(
                    [client, "--list-encoders"], stdin=stdin, env=env,
                    capture_output=True, text=True, timeout=10,
                )
            mode = "Hosted" if hosted else "Regular"
            assert report.is_file(), f"{mode}: ADB probe did not run\n{result.stderr}"
            assert result.returncode != 0, f"{mode}: expected fake ADB to stop startup"
            observed = json.loads(report.read_text())
            report.unlink()
            assert observed["null_stdin"] and observed["stdin_byte"] == "", observed
            assert observed["sockets"] == [], observed
            parent_sockets = observed["parent_sockets"]
            assert observed["parent_null_stdin"] == hosted, f"{mode}: {observed}"
            if hosted:
                assert len(parent_sockets) == 1 and parent_sockets[0] > 2, observed
            else:
                assert parent_sockets == [0], observed
            print(f"{mode} ADB stdin verified: {observed}")


if __name__ == "__main__":
    main()
