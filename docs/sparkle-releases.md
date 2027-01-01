# Sparkle release signing

aMirror embeds Sparkle 2.10.1 from the checksum-pinned official distribution.
Use `bash packaging/sparkle-distribution.sh` to print the cached distribution
path. It contains `Sparkle.framework`, `bin/generate_keys`, and `bin/sign_update`.

The publisher's macOS login Keychain holds the EdDSA key under account
`amirror-updates`. The matching public key is committed as `SUPublicEDKey` in
`apps/apple/Resources/Info.plist`. On the signing Mac, use
`bin/generate_keys --account amirror-updates -p` from the cached distribution
to look up the public key. Keep using this Keychain identity for subsequent
updates. Leave the private key in Keychain.

## Prepare a release

1. Update `CFBundleShortVersionString` and increment the integer
   `CFBundleVersion` in `apps/apple/Resources/Info.plist`. Sparkle compares the
   build number when determining whether an update is newer.
2. Run `scripts/package-macos.sh` with `Developer ID Application: XIAOLAI LI (G5AR6VCNMA)`
   in `ADB_MIRROR_SIGN_IDENTITY` and your Apple `notarytool` Keychain profile
   (`<your-notarytool-profile>`) in `ADB_MIRROR_NOTARY_PROFILE`.
   `scripts/package-macos.sh` rejects specific disallowed legacy signing
   identities unless `AMIRROR_ALLOW_NON_XIAOLAI_SIGNING=1` is explicitly set;
   `packaging/generate-appcast.py` enforces the publisher team separately.
   `scripts/package-macos.sh`
   embeds `Sparkle.framework` conditionally (from `SPARKLE_FRAMEWORK_PATH` or
   `packaging/sparkle-distribution.sh`): ad-hoc local builds warn and continue
   without Sparkle if unavailable, while `AMIRROR_REQUIRE_SPARKLE=1` fails
   closed and is set automatically whenever `ADB_MIRROR_SIGN_IDENTITY` or
   notarization flags are supplied. The build creates a
   universal app, signs Sparkle's nested code, submits the archive for
   notarization, staples the app, and creates the final `dist/amirror.zip` and
   `dist/SHA256SUMS.txt`.
3. Stage the final ZIP under the asset name `amirror-VERSION.zip` and generate
   the feed with Python 3.9 or later. Run the shell blocks in order in the same
   Bash session from the repository root. Stop if any check fails.

   ```bash
   set -euo pipefail
   version=1.8.8
   tag="v$version"
   asset="amirror-$version.zip"
   stage=$(mktemp -d)
   archive="$stage/$asset"
   asset_url="https://github.com/xiaolai/amirror/releases/download/$tag/$asset"
   feed_url="https://raw.githubusercontent.com/xiaolai/amirror/main/updates/appcast.xml"
   cp dist/amirror.zip "$archive"
   cp dist/amirror.apk "$stage/amirror-$version.apk"
   python3 packaging/generate-appcast.py "$archive" "$stage/appcast.xml" \
     --release-notes-url "https://github.com/xiaolai/amirror/releases/tag/$tag"
   checksum=$(shasum -a 256 < "$archive")
   sha256=${checksum%% *}
   (cd "$stage" && shasum -a 256 "$asset" "amirror-$version.apk" > SHA256SUMS.txt)
   ```

   The generator verifies the extracted app and nested code, checks the Apple
   Developer ID Application certificate and team, validates the stapled ticket,
   and requires Gatekeeper approval. It checks that the archive name matches
   the embedded version and that the app's Sparkle public key matches the
   Keychain account. It signs and verifies the ZIP bytes and writes a
   single-entry appcast. The release notes URL is optional. Keep the staged ZIP
   and the generated XML together through publication. Repacking changes the
   signed bytes.

## Publish in order

1. Push `vVERSION` for the source commit used to build the ZIP. Create a public
   GitHub Release with the staged ZIP and leave the previous release marked
   Latest. Download the actual public asset without GitHub credentials and
   compare its SHA-256 with the staged ZIP before publishing the feed.

   ```bash
   gh release create "$tag" "$archive" "$stage/amirror-$version.apk" "$stage/SHA256SUMS.txt" \
     --repo xiaolai/amirror --verify-tag --latest=false --generate-notes
   curl -q --fail --silent --show-error --location "$asset_url" -o "$stage/public.zip"
   public_checksum=$(shasum -a 256 < "$stage/public.zip")
   test "${public_checksum%% *}" = "$sha256"
   ```

2. Copy the staged `appcast.xml` to `updates/appcast.xml`. Commit that file
   and publish the commit on `amirror`'s `main` branch. Fetch the raw URL
   embedded in the app. Verify that it serves the
   generated XML and that its enclosure points to the verified public ZIP and
   gives the downloaded byte length. The exact XML comparison also checks the
   EdDSA signature that the generator verified for those ZIP bytes.

   ```bash
   curl -q --fail --silent --show-error "$feed_url" -o "$stage/public.xml"
   cmp "$stage/appcast.xml" "$stage/public.xml"
   python3 - "$stage/public.xml" "$asset_url" "$stage/public.zip" <<'PY'
   from pathlib import Path
   import sys
   import xml.etree.ElementTree as ET

   feed, url, archive = sys.argv[1:]
   items = ET.parse(feed).findall("./channel/item")
   enclosures = items[0].findall("enclosure") if len(items) == 1 else []
   if len(enclosures) != 1:
       sys.exit("Expected exactly one appcast item and enclosure.")
   enclosure = enclosures[0]
   if enclosure.get("url") != url or enclosure.get("length") != str(Path(archive).stat().st_size):
       sys.exit("Public appcast enclosure URL or length does not match the verified ZIP.")
   PY
   ```

   If the raw URL still serves the previous feed, wait for it to refresh and
   repeat the public checks before proceeding.

3. After both public checks pass, mark this tag Latest. Confirm the public
   GitHub API used by direct installs reports the same tag as the appcast.

   ```bash
   gh release edit "$tag" --repo xiaolai/amirror --latest
   curl -q --fail --silent --show-error https://api.github.com/repos/xiaolai/amirror/releases/latest |
     python3 -c 'import json, sys; release = json.load(sys.stdin); sys.exit(
         0 if release["tag_name"] == sys.argv[1] and not release["draft"]
         and not release["prerelease"] else "GitHub Latest has not advanced to the verified tag.")' "$tag"
   ```

4. Update `Casks/amirror.rb` in `xiaolai/homebrew-tap` to the same `version`
   and the verified `sha256`, and publish the cask. Keep the literal
   `url "https://github.com/xiaolai/amirror/releases/download/v#{version}/amirror-#{version}.zip"`
   and `app "aMirror.app"` stanzas. Confirm the public cask served from
   `https://raw.githubusercontent.com/xiaolai/homebrew-tap/HEAD/Casks/amirror.rb`
   has that version, URL template, and checksum.

Publish one release at a time. If a check fails, fix the failed step and
repeat its public verification before advancing Latest or Homebrew.

## Include the Android Helper

For releases that include the unified Android APK on the Mac, attach
`amirror-VERSION.apk` to the same GitHub Release as `amirror-VERSION.zip` and
`SHA256SUMS.txt`.
Build both artifacts from the tagged source in the same `scripts/package-macos.sh` run. Before tagging, update `VERSION` and `BUILD_NUMBER`, run
`node scripts/sync-version.mjs --write`, and confirm with
`node scripts/sync-version.mjs --check` so `versionName` and `versionCode` in
`android/app/build.gradle.kts` match the macOS release version and build number.

On the signing Mac, set `ADB_MIRROR_ANDROID_SIGNING_DIR` to the persistent
production signing directory and confirm that it contains the expected
`signing.p12` and `password` files. The build creates an identity when the
keystore is missing, so check both files before starting a release build.
Keep an encrypted backup of the identity for future Android updates. Run
`apksigner verify --print-certs` on the staged APK and check the signer SHA-256
against the production certificate fingerprint. For the first release, record
the fingerprint after verifying it against the production keystore.

Stage `dist/amirror.apk` under the versioned asset name `amirror-VERSION.apk`,
regenerate `$stage/SHA256SUMS.txt` using the versioned filenames (note that
`scripts/package-macos.sh` emits `dist/SHA256SUMS.txt` with unversioned
`amirror.zip` / `amirror.apk` names), and include all three files in the same
`gh release create` invocation (recap of Step 1 in **Publish in order** above —
do not run a second time for the same tag):

```sh
cp dist/amirror.apk "$stage/amirror-$version.apk"
(cd "$stage" && shasum -a 256 "amirror-$version.zip" "amirror-$version.apk" > SHA256SUMS.txt)
gh release create "$tag" "$archive" "$stage/amirror-$version.apk" "$stage/SHA256SUMS.txt" \
  --repo xiaolai/amirror --verify-tag --latest=false --generate-notes
```

Download all assets anonymously and verify `shasum -a 256 -c SHA256SUMS.txt`.
Check that the published APK installs and pairs with the same-tag Mac app. For
an APK update, also verify installation over the previous public APK. Sparkle
and Homebrew continue to reference the macOS ZIP.

## Retain two GitHub Releases

Keep the two most recently published GitHub Releases in `xiaolai/amirror`,
ordered by publication time. After the public Sparkle appcast, GitHub Latest,
and Homebrew cask checks above pass, confirm the appcast and cask downloads
point to releases in that pair. Then delete older published GitHub Releases
and their assets, preserve their Git tags, and confirm that the two newest
published releases remain.

[Sparkle publishing documentation](https://sparkle-project.org/documentation/publishing/)
