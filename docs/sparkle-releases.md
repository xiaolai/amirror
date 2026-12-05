# Sparkle release signing

amirror embeds Sparkle 2.10.1 from the checksum-pinned official distribution.
Use `bash packaging/sparkle-distribution.sh` to print the cached distribution
path. It contains `Sparkle.framework`, `bin/generate_keys`, and `bin/sign_update`.

The publisher's macOS login Keychain holds the EdDSA key under account
`amirror-updates`. The matching public key is committed as `SUPublicEDKey` in
`macos/Resources/Info.plist`. On the signing Mac, use
`bin/generate_keys --account amirror-updates -p` from the cached distribution
to look up the public key. Keep using this Keychain identity for subsequent
updates. Leave the private key in Keychain.

## Prepare a release

1. Update `CFBundleShortVersionString` and increment the integer
   `CFBundleVersion` in `macos/Resources/Info.plist`. Sparkle compares the
   build number when determining whether an update is newer.
2. Run `./build.sh dist` with the publisher's Developer ID Application
   identity in `ADB_MIRROR_SIGN_IDENTITY` and the notarytool Keychain profile
   in `ADB_MIRROR_NOTARY_PROFILE`. The build creates a universal app, signs
   Sparkle's nested code, submits the archive for notarization, staples the
   app, and creates the final `dist/amirror.zip`.
3. Give the final ZIP its release asset name, `amirror-VERSION.zip`, and
   generate the feed with Python 3.9 or later. For example:

   ```bash
   cp dist/amirror.zip dist/amirror-1.6.4.zip
   python3 packaging/generate-appcast.py dist/amirror-1.6.4.zip updates/appcast.xml \
     --release-notes-url https://github.com/xiaolai/amirror/releases/tag/v1.6.4
   ```

   The script checks the extracted app's signature and stapled ticket. It
   reads the version and build from that app, verifies the public key matches
   the Keychain account, and signs the ZIP bytes. The release notes URL is optional.
   Each run intentionally replaces the feed with a single entry for the new release.
4. When publishing, upload the exact signed ZIP to GitHub Releases under
   tag `vVERSION` and asset name `amirror-VERSION.zip`. Upload the asset
   before publishing `updates/appcast.xml` on the `main` branch. The app
   uses the raw GitHub URL for that file. Repacking the ZIP changes its EdDSA
   signature and requires generating a fresh feed.

[Sparkle publishing documentation](https://sparkle-project.org/documentation/publishing/)
