#!/usr/bin/env python3
"""Generate a latest-only Sparkle appcast from a final, stapled aMirror ZIP."""

import argparse
import base64
from email.utils import formatdate
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile
from urllib.parse import urlsplit
import xml.etree.ElementTree as ET


ACCOUNT = "amirror-updates"
BUNDLE_IDENTIFIER = "local.adbmirror.mac"
DEVELOPER_ID_REQUIREMENT = (
    f'identifier "{BUNDLE_IDENTIFIER}" and anchor apple generic'
    ' and certificate 1[field.1.2.840.113635.100.6.2.6] exists'
    ' and certificate leaf[field.1.2.840.113635.100.6.1.13] exists'
    ' and certificate leaf[subject.OU] = "Y53RSUA3SM"'
)
SPARKLE_NAMESPACE = "http://www.andymatuschak.org/xml-namespaces/sparkle"
RELEASES_URL = "https://github.com/xiaolai/amirror/releases"
FEED_URL = "https://raw.githubusercontent.com/xiaolai/amirror/main/updates/appcast.xml"


def capture(*command):
    return subprocess.check_output(command, text=True).strip()


def read_release(archive):
    with tempfile.TemporaryDirectory(prefix="amirror-appcast-") as directory:
        subprocess.run(["ditto", "-x", "-k", archive, directory], check=True)
        app = Path(directory) / "aMirror.app"
        if not app.exists():
            legacy_app = Path(directory) / "amirror.app"
            if legacy_app.exists():
                app = legacy_app
        subprocess.run(["codesign", "--verify", "--deep", "--strict", "--all-architectures",
                        app], check=True)
        # Apply the publisher requirement to the app, whose nested tools have their own identities.
        subprocess.run(["codesign", "--verify", "--strict", "--all-architectures",
                        "-R", f"={DEVELOPER_ID_REQUIREMENT}", app], check=True)
        subprocess.run(["xcrun", "stapler", "validate", app], check=True)
        subprocess.run(["spctl", "--assess", "--type", "execute", "--ignore-cache", app],
                       check=True)
        with (app / "Contents" / "Info.plist").open("rb") as stream:
            metadata = plistlib.load(stream)

    if metadata.get("CFBundleIdentifier") != BUNDLE_IDENTIFIER:
        raise ValueError("The ZIP must contain the aMirror release app.")
    if metadata.get("SUFeedURL") != FEED_URL:
        raise ValueError("The release app must point to the aMirror appcast.")
    version = metadata["CFBundleShortVersionString"]
    build = metadata["CFBundleVersion"]
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        raise ValueError("The release version must have the form MAJOR.MINOR.PATCH.")
    if not re.fullmatch(r"[1-9][0-9]*", build):
        raise ValueError("The Sparkle build number must be a positive integer.")
    return version, build, metadata["SUPublicEDKey"]


def write_feed(output, version, build, length, signature, notes_url):
    ET.register_namespace("sparkle", SPARKLE_NAMESPACE)
    sparkle = "{" + SPARKLE_NAMESPACE + "}"
    rss = ET.Element("rss", version="2.0")
    channel = ET.SubElement(rss, "channel")
    ET.SubElement(channel, "title").text = "aMirror updates"
    ET.SubElement(channel, "link").text = RELEASES_URL
    ET.SubElement(channel, "description").text = "The latest aMirror release."
    item = ET.SubElement(channel, "item")
    ET.SubElement(item, "title").text = f"aMirror {version}"
    ET.SubElement(item, "link").text = f"{RELEASES_URL}/tag/v{version}"
    ET.SubElement(item, "pubDate").text = formatdate(usegmt=True)
    ET.SubElement(item, sparkle + "version").text = build
    ET.SubElement(item, sparkle + "shortVersionString").text = version
    if notes_url:
        ET.SubElement(item, sparkle + "releaseNotesLink").text = notes_url
    ET.SubElement(item, "enclosure", {
        "url": f"{RELEASES_URL}/download/v{version}/amirror-{version}.zip",
        "length": str(length),
        "type": "application/octet-stream",
        sparkle + "edSignature": signature,
    })
    ET.indent(rss, space="  ")
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".appcast-", dir=output.parent) as directory:
        temporary = Path(directory) / "appcast.xml"
        ET.ElementTree(rss).write(temporary, encoding="utf-8", xml_declaration=True)
        os.replace(temporary, output)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path, help="final ZIP containing the stapled app")
    parser.add_argument("output", type=Path, help="latest-only XML destination")
    parser.add_argument("--release-notes-url", help="optional HTTPS release notes")
    args = parser.parse_args()
    archive = args.archive.resolve()
    output = args.output.resolve()
    if not archive.is_file() or archive.suffix != ".zip" or output.suffix != ".xml":
        parser.error("Provide an existing .zip archive and an .xml output path.")

    try:
        if args.release_notes_url:
            notes = urlsplit(args.release_notes_url)
            if notes.scheme != "https" or not notes.hostname or notes.username is not None:
                raise ValueError("Release notes must have a public HTTPS URL.")

        # Validate and sign the same bytes even if a build replaces the input ZIP.
        with tempfile.TemporaryDirectory(prefix="amirror-update-") as directory:
            release_zip = Path(directory) / "release.zip"
            shutil.copyfile(archive, release_zip)
            version, build, public_key = read_release(release_zip)
            expected_name = f"amirror-{version}.zip"
            if args.archive.name != expected_name:
                raise ValueError(f"The archive must be named {expected_name} for the embedded version.")
            fetch = Path(__file__).with_name("sparkle-distribution.sh")
            tools = Path(capture("bash", fetch)) / "bin"
            if capture(tools / "generate_keys", "--account", ACCOUNT, "-p") != public_key:
                raise ValueError(f"The app's public key does not match Keychain account {ACCOUNT}.")
            sign = [tools / "sign_update", "--account", ACCOUNT]
            signature = capture(*sign, "-p", release_zip)
            if len(base64.b64decode(signature, validate=True)) != 64:
                raise ValueError("Sparkle did not produce a valid EdDSA signature.")
            subprocess.run([*sign, "--verify", release_zip, signature], check=True)
            write_feed(output, version, build, release_zip.stat().st_size, signature,
                       args.release_notes_url)
    except (KeyError, OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"Could not generate appcast: {error}\n")


if __name__ == "__main__":
    main()
