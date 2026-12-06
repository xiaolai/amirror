"""Compile the production RFB client and exercise its wire protocol over loopback."""

import socket
import struct
import subprocess
import tempfile
from contextlib import suppress
from pathlib import Path
from time import monotonic


TEST_DIR = Path(__file__).resolve().parent
ROOT = TEST_DIR.parents[1]
VERSION = b"RFB 003.008\n"
CHALLENGE = bytes(range(16))
# Independently generated with OpenSSL DES-ECB using the bit-reversed fixture password.
RESPONSE = bytes.fromhex("a4136c2d9f54c0fd3fec638694356cd4")
PIXEL_FORMAT = struct.pack(">BBBBHHHBBB3x", 32, 24, 0, 1, 255, 255, 255, 16, 8, 0)
TIMEOUT = 10


def read(wire, size):
    data = wire.read(size)
    assert len(data) == size, f"Expected {size} client bytes, received {len(data)}"
    return data


def negotiate(connection, wire, security_types):
    # Split the greeting across writes to exercise stream framing.
    connection.sendall(VERSION[:5])
    connection.sendall(VERSION[5:])
    assert read(wire, len(VERSION)) == VERSION
    connection.sendall(bytes([len(security_types), *security_types]))


def authenticate(connection, wire):
    negotiate(connection, wire, [1, 2])
    assert read(wire, 1) == b"\x02", "Client must prefer password authentication"
    connection.sendall(CHALLENGE)
    assert read(wire, len(RESPONSE)) == RESPONSE, "Incorrect VNC challenge response"


def expect_update_request(wire, incremental, width, height):
    assert struct.unpack(">BBHHHH", read(wire, 10)) == (3, incremental, 0, 0, width, height)


def rectangle(x, y, width, height, encoding, pixels=b""):
    return struct.pack(">HHHHi", x, y, width, height, encoding) + pixels


def send_update(connection, *rectangles):
    connection.sendall(struct.pack(">BxH", 0, len(rectangles)))
    for data in rectangles:
        connection.sendall(data)


def start_framebuffer(connection, wire):
    authenticate(connection, wire)
    connection.sendall(struct.pack(">I", 0))
    assert read(wire, 1) in (b"\x00", b"\x01")  # ClientInit shared flag.
    name = b"Loopback Android fixture"
    connection.sendall(struct.pack(">HH", 2, 2) + PIXEL_FORMAT + struct.pack(">I", len(name)) + name)
    assert read(wire, 20) == bytes(4) + PIXEL_FORMAT
    message_type, count = struct.unpack(">BxH", read(wire, 4))
    assert message_type == 2
    encodings = struct.unpack(f">{count}i", read(wire, count * 4))
    assert {0, -223}.issubset(encodings)

    expect_update_request(wire, 0, 2, 2)


def successful_session(connection, wire):
    start_framebuffer(connection, wire)
    empty_start = monotonic()
    send_update(connection)
    expect_update_request(wire, 0, 2, 2)
    assert monotonic() - empty_start >= 0.075, "Empty responses should delay the next update request"
    red, green, blue, white = (
        bytes.fromhex(color) for color in ("0000ff00", "00ff0000", "ff000000", "ffffff00")
    )
    send_update(connection, rectangle(0, 0, 2, 2, 0, red + green + blue + white))

    for mask, x, y in [(1, 0, 0), (0, 0, 0), (1, 0, 0), (1, 1, 1), (0, 1, 1)]:
        assert struct.unpack(">BBHH", read(wire, 6)) == (5, mask, x, y)
    for keysym in (0xFF0D, ord("A"), 0x01004E2D, 0x01006587):
        for pressed in (1, 0):
            assert struct.unpack(">BB2xI", read(wire, 8)) == (4, pressed, keysym)

    expect_update_request(wire, 1, 2, 2)
    send_update(connection, rectangle(1, 0, 1, 1, 0, white))
    assert struct.unpack(">BBHH", read(wire, 6)) == (5, 1, 1, 1)
    expect_update_request(wire, 1, 2, 2)
    send_update(connection, rectangle(0, 0, 3, 1, -223))
    assert struct.unpack(">BBHH", read(wire, 6)) == (5, 0, 1, 0), "Resize should release the active drag"
    expect_update_request(wire, 0, 3, 1)
    send_update(connection)
    expect_update_request(wire, 0, 3, 1)
    send_update(connection, rectangle(0, 0, 3, 1, 0, white + green + red))
    for mask in (1, 0):
        assert struct.unpack(">BBHH", read(wire, 6)) == (5, mask, 2, 0)
    assert wire.read(1) == b"", "Client should close the session"


def reject_none_only(connection, wire):
    negotiate(connection, wire, [1])
    assert wire.read(1) == b"", "Client must reject unauthenticated access"


def refuse_session(connection, wire):
    connection.sendall(VERSION)
    assert read(wire, len(VERSION)) == VERSION
    reason = b"Fixture server unavailable"
    connection.sendall(struct.pack(">BI", 0, len(reason)) + reason)
    with suppress(ConnectionResetError):
        assert wire.read(1) == b"", "Client should close when the server refuses the session"


def reject_password(connection, wire):
    authenticate(connection, wire)
    reason = b"Fixture authentication rejected"
    connection.sendall(struct.pack(">II", 1, len(reason)) + reason)
    # Closing before reading the optional failure text can reset the socket.
    with suppress(ConnectionResetError):
        assert wire.read(1) == b"", "Client must stop when the password is rejected"


def reject_invalid_rectangle(connection, wire):
    start_framebuffer(connection, wire)
    send_update(connection, rectangle(1, 0, 2, 1, 0))
    assert wire.read(1) == b"", "Client must reject the rectangle before trying to read its pixels"


def run_case(executable, mode, serve):
    with socket.create_server(("127.0.0.1", 0)) as listener:
        listener.settimeout(TIMEOUT)
        port = listener.getsockname()[1]
        client = subprocess.Popen([executable, str(port), mode])
        try:
            connection, _ = listener.accept()
            with connection:
                connection.settimeout(TIMEOUT)
                with connection.makefile("rb") as wire:
                    serve(connection, wire)
            assert client.wait(timeout=TIMEOUT) == 0, f"{mode} client failed"
        finally:
            if client.poll() is None:
                client.kill()
                client.wait()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="amirror-rfb-smoke-") as directory:
        executable = Path(directory) / "vnc-rfb-smoke"
        subprocess.run(
            [
                "xcrun", "swiftc", "-swift-version", "6", "-parse-as-library",
                ROOT / "macos/Host/VNC/RFBClient.swift", TEST_DIR / "VNCRFBSmoke.swift",
                "-o", executable,
            ],
            check=True,
        )
        run_case(executable, "success", successful_session)
        run_case(executable, "none-only", reject_none_only)
        run_case(executable, "server-refused", refuse_session)
        run_case(executable, "wrong-password", reject_password)
        run_case(executable, "invalid-rectangle", reject_invalid_rectangle)
    print("RFB authentication, framebuffer updates, empty updates, resize and drag release, rectangle bounds, pointer, and Unicode passed.")
