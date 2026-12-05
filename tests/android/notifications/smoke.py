#!/usr/bin/env python3
"""Run against a fresh, dedicated emulator. Grant/revoke listener access through Android's UI."""
import argparse
import json
import re
import subprocess
import time
import uuid

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("phase", choices=("before-grant", "after-grant", "after-revoke"))
parser.add_argument("--adb", required=True)
parser.add_argument("--port", required=True, type=int)
parser.add_argument("--serial", required=True)
args = parser.parse_args()
assert args.port != 5037 and re.fullmatch(r"emulator-[0-9]+", args.serial), "isolated emulator required"
adb = [args.adb, "-H", "127.0.0.1", "-P", str(args.port), "-s", args.serial]
assert subprocess.check_output(adb + ["shell", "getprop", "ro.kernel.qemu"], text=True).strip() == "1"
assert subprocess.check_output(adb + ["shell", "id", "-u"], text=True).strip() == "2000"
user = subprocess.check_output(adb + ["shell", "am", "get-current-user"], text=True).strip()
assert user.isdecimal()

endpoint = "content://local.adbmirror.notifications/v2"
fixture_app = "local.adbmirror.notificationfixture"


def read(path):
    output = subprocess.check_output(adb + ["shell", "-n", "-T", "content", "read", "--uri",
                                            endpoint + "/" + path, "--user", user], timeout=10)
    return json.loads(output)


def fixture(operation, **extras):
    command = ["shell", "am", "broadcast", "--user", user, "-n", fixture_app + "/.Fixture",
               "--es", "operation", operation]
    for name, value in extras.items():
        command += ["--es", name, str(value)]
    output = subprocess.check_output(adb + command, timeout=20, text=True)
    assert "fixture_passed=true" in output, f"synthetic fixture failed: {operation}"


def reply(token):
    subprocess.run(adb + ["shell", "-T", "content", "write", "--uri",
                          f"{base}/reply/{session}/{token}", "--user", user],
                   input="synthetic reply ✓".encode(), check=True, timeout=10)


catalog = read("catalog")
instance = str(uuid.UUID(catalog["instance"]))
assert any(app["id"] == fixture_app for app in catalog["apps"])
session = str(uuid.uuid4())
base = endpoint + "/" + instance


def poll(app=fixture_app, replies=True):
    return read(f"{instance}/poll/{session}/{int(replies)}/{app}")


def event(reply_enabled):
    for _ in range(8):
        events = poll(replies=reply_enabled)["events"]
        if events:
            assert len(events) == 1 and events[0]["app"] == fixture_app
            assert events[0].keys() == {"app", "token", "reply", "audible"}
            assert isinstance(events[0]["audible"], bool)
            return events[0]
        time.sleep(.2)
    raise AssertionError("synthetic alert did not arrive")


def no_events(reason):
    for _ in range(5):
        status = poll()
        assert status["ready"] and not status["events"], reason
        time.sleep(.2)


if args.phase in {"before-grant", "after-revoke"}:
    fixture("denied")
    assert not catalog["access"] and not catalog["ready"]
    fixture("post", id=1, reply="yes")
    assert poll() == {"access": False, "ready": False, "events": []}
    print(f"PASS {args.phase}: ordinary app denied, Android grant required")
else:
    assert catalog["access"]
    fixture("denied")
    for _ in range(15):
        status = poll("-")
        if status["ready"]:
            break
        time.sleep(.3)
    else:
        raise AssertionError("Android notification listener did not bind")
    assert read("catalog")["ready"], "catalog should show that the notification listener is connected"

    fixture("post", id=2, reply="yes")
    assert not poll("-")["events"], "empty allowlist must block all alerts"
    assert not poll()["events"], "starting a session must not replay old alerts"
    fixture("post", id=3, secret="yes", reply="yes")
    assert not poll()["events"], "secret notifications must stay on Android"

    poll(replies=False)
    fixture("post", id=4, reply="yes")
    assert event(False)["reply"] is False

    poll()
    fixture("post", id=5)
    assert event(True)["reply"] is False

    fixture("post", id=6, reply="yes")
    supported = event(True)
    assert supported["reply"] is True
    token = supported["token"]
    recipient = read(f"{instance}/recipient/{session}/{token}")
    assert recipient == {"app": fixture_app, "title": "Synthetic conversation"}
    reply(token)
    for _ in range(8):
        result = read(f"{instance}/result/{session}/{token}")["status"]
        if result == "sent":
            break
        assert result == "pending"
        time.sleep(.2)
    else:
        raise AssertionError("Android did not confirm dispatch")
    fixture("ack")
    assert read(f"{instance}/recipient/{session}/{token}") == {}, "token must be single use"

    fixture("post", id=7, reply="yes")
    stale = event(True)["token"]
    fixture("cancel", id=7)
    assert read(f"{instance}/recipient/{session}/{stale}") == {}

    for number, mode in enumerate(("ongoing", "progress"), start=10):
        fixture("post", id=number, mode=mode, reply="yes")
        fixture("post", id=number, mode=mode, reply="yes")
    no_events("ongoing and progress posts must stay on Android")

    for number, mode in enumerate(("low", "silent", "group-silent"), start=12):
        fixture("post", id=number, mode=mode)
        assert event(True)["audible"] is False, f"{mode} must never request sound or a banner"

    fixture("post", id=15, mode="once", reply="yes")
    fixture("post", id=15, mode="once", reply="yes")
    # Both callbacks must reach the listener before draining the queue.
    time.sleep(.5)
    assert event(True)["reply"] is False, "keep the queued alert without its now-stale reply"
    fixture("post", id=15, mode="once", reply="yes")
    no_events("only-alert-once update after a poll must not produce a new alert")
    assert read(f"{instance}/pause/{session}") == {}
    assert not poll()["events"], "restarting the lease must not replay existing alerts"
    fixture("post", id=15, mode="once", reply="yes")
    no_events("only-alert-once update after a lease restart must not alert again")
    fixture("cancel", id=15)
    fixture("post", id=15, mode="once", reply="yes")
    first = event(True)
    assert first["reply"] is True, "a fresh post after removal may alert and offer a reply"
    fixture("post", id=15, mode="once", reply="yes")
    no_events("a repost's only-alert-once updates must also stay quiet")
    assert read(f"{instance}/recipient/{session}/{first['token']}") == {}, "updates invalidate reply tokens"

    assert read(f"{instance}/pause/{session}") == {}
    fixture("post", id=8, reply="yes")
    assert not poll()["events"], "paused bridge must not queue alerts"
    print("PASS grant, allowlist, privacy, replies, pause, quiet delivery, progress and only-alert-once")
