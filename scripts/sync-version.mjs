#!/usr/bin/env node
/**
 * Single version source-of-truth verifier/syncer for aMirror.
 * Reads root `VERSION` (semver X.Y.Z) and `BUILD_NUMBER` (positive integer).
 *
 * Flags:
 *   --check  Verify every platform version surface matches (exit 1 on any drift)
 *   --write  Update every platform version surface to match VERSION / BUILD_NUMBER
 */

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const checkOnly = process.argv.includes('--check');
const writeMode = process.argv.includes('--write');

if (checkOnly && writeMode) {
  console.error('Pass either --check or --write, not both.');
  process.exit(2);
}

const version = fs.readFileSync(path.join(root, 'VERSION'), 'utf8').trim();
const buildNumber = fs.readFileSync(path.join(root, 'BUILD_NUMBER'), 'utf8').trim();

if (!/^\d+\.\d+\.\d+$/.test(version)) {
  console.error(`Invalid VERSION '${version}' (expected X.Y.Z).`);
  process.exit(2);
}
if (!/^[1-9]\d*$/.test(buildNumber)) {
  console.error(`Invalid BUILD_NUMBER '${buildNumber}' (expected positive integer).`);
  process.exit(2);
}

const quadVersion = `${version}.0`;

const SPECS = [
  {
    file: 'apps/apple/Resources/Info.plist',
    label: 'CFBundleShortVersionString',
    pattern: /(<key>CFBundleShortVersionString<\/key>\s*<string>)([^<]+)(<\/string>)/,
    expected: version,
  },
  {
    file: 'apps/apple/Resources/Info.plist',
    label: 'CFBundleVersion',
    pattern: /(<key>CFBundleVersion<\/key>\s*<string>)([^<]+)(<\/string>)/,
    expected: buildNumber,
  },
  {
    file: 'android/app/build.gradle.kts',
    label: 'versionCode',
    pattern: /(\bversionCode\s*=\s*)(\d+)/,
    expected: buildNumber,
  },
  {
    file: 'android/app/build.gradle.kts',
    label: 'versionName',
    pattern: /(\bversionName\s*=\s*")([^"]+)(")/,
    expected: version,
  },
  {
    file: 'Cargo.toml',
    label: 'workspace.package.version',
    pattern: /(\[workspace\.package\][\s\S]*?\bversion\s*=\s*")([^"]+)(")/,
    expected: version,
  },
  {
    file: 'apps/linux/launcher/Cargo.toml',
    label: 'package.version',
    pattern: /(\[package\][\s\S]*?\bversion\s*=\s*")([^"]+)(")/,
    expected: version,
  },
  {
    file: 'apps/linux/gnome/Cargo.toml',
    label: 'package.version',
    pattern: /(\[package\][\s\S]*?\bversion\s*=\s*")([^"]+)(")/,
    expected: version,
  },
  {
    file: 'apps/linux/kde/CMakeLists.txt',
    label: 'project VERSION',
    pattern: /(project\(amirror_kde\s+VERSION\s+)([^\s)]+)(\s+LANGUAGES)/,
    expected: version,
  },
  {
    file: 'apps/windows/Amirror.Windows.csproj',
    label: 'Version',
    pattern: /(<Version>)([^<]+)(<\/Version>)/,
    expected: version,
  },
  {
    file: 'apps/windows/Amirror.Windows.csproj',
    label: 'AssemblyVersion',
    pattern: /(<AssemblyVersion>)([^<]+)(<\/AssemblyVersion>)/,
    expected: quadVersion,
  },
  {
    file: 'apps/windows/Amirror.Windows.csproj',
    label: 'FileVersion',
    pattern: /(<FileVersion>)([^<]+)(<\/FileVersion>)/,
    expected: quadVersion,
  },
  {
    file: 'apps/windows/Amirror.Windows.Core/Amirror.Windows.Core.csproj',
    label: 'Version',
    pattern: /(<Version>)([^<]+)(<\/Version>)/,
    expected: version,
  },
  {
    file: 'apps/windows/Amirror.Windows.Core/Amirror.Windows.Core.csproj',
    label: 'AssemblyVersion',
    pattern: /(<AssemblyVersion>)([^<]+)(<\/AssemblyVersion>)/,
    expected: quadVersion,
  },
  {
    file: 'apps/windows/Amirror.Windows.Core/Amirror.Windows.Core.csproj',
    label: 'FileVersion',
    pattern: /(<FileVersion>)([^<]+)(<\/FileVersion>)/,
    expected: quadVersion,
  },
  {
    file: 'apps/windows/app.manifest',
    label: 'assemblyIdentity.version',
    pattern: /(<assemblyIdentity\s+version=")([^"]+)(")/,
    expected: quadVersion,
  },
  {
    file: 'packaging/winget/Package.appxmanifest.template',
    label: 'Identity.Version',
    pattern: /(<Identity[\s\S]*?\bVersion=")([^"]+)(")/,
    expected: quadVersion,
  },
  {
    file: 'packaging/winget/xiaolai.aMirror.yaml',
    label: 'PackageVersion',
    pattern: /(\bPackageVersion:\s*)(\S+)/,
    expected: version,
  },
  {
    file: 'packaging/winget/xiaolai.aMirror.installer.yaml',
    label: 'PackageVersion',
    pattern: /(\bPackageVersion:\s*)(\S+)/,
    expected: version,
  },
  {
    file: 'packaging/winget/xiaolai.aMirror.installer.yaml',
    label: 'arm64 InstallerUrl',
    pattern: /(releases\/download\/v)([^/]+)(\/aMirror-[^/]+-arm64\.msix)/,
    expected: version,
    replaceFull: `releases/download/v${version}/aMirror-${version}-arm64.msix`,
  },
  {
    file: 'packaging/winget/xiaolai.aMirror.installer.yaml',
    label: 'x64 InstallerUrl',
    pattern: /(releases\/download\/v)([^/]+)(\/aMirror-[^/]+-x64\.msix)/,
    expected: version,
    replaceFull: `releases/download/v${version}/aMirror-${version}-x64.msix`,
  },
  {
    file: 'packaging/winget/xiaolai.aMirror.locale.en-US.yaml',
    label: 'PackageVersion',
    pattern: /(\bPackageVersion:\s*)(\S+)/,
    expected: version,
  },
];

let drift = 0;
const cache = new Map();

for (const spec of SPECS) {
  const fullPath = path.join(root, spec.file);
  if (!cache.has(fullPath)) {
    cache.set(fullPath, fs.readFileSync(fullPath, 'utf8'));
  }
  const content = cache.get(fullPath);
  const match = content.match(spec.pattern);
  if (!match) {
    console.error(`MISSING ${spec.file} (${spec.label})`);
    drift++;
    continue;
  }
  const actual = match[2];
  const fullExpected = spec.replaceFull ?? `${match[1]}${spec.expected}${match[3] ?? ''}`;
  if (match[0] !== fullExpected || actual !== spec.expected) {
    if (writeMode) {
      cache.set(fullPath, content.replace(spec.pattern, fullExpected));
      console.log(`SYNC ${spec.file} (${spec.label}): ${actual} -> ${spec.expected}`);
    } else {
      console.error(`DRIFT ${spec.file} (${spec.label}): actual='${actual}' expected='${spec.expected}'`);
      drift++;
    }
  }
}

if (writeMode) {
  for (const [fullPath, content] of cache.entries()) {
    const orig = fs.readFileSync(fullPath, 'utf8');
    if (content !== orig) {
      fs.writeFileSync(fullPath, content, 'utf8');
    }
  }
  if (drift > 0) process.exit(1);
  console.log(`OK sync-version.mjs --write (VERSION=${version}, BUILD_NUMBER=${buildNumber})`);
} else {
  if (drift > 0) {
    console.error(`FAIL sync-version.mjs --check (${drift} drift/missing entries)`);
    process.exit(1);
  }
  console.log(`PASS sync-version.mjs --check (VERSION=${version}, BUILD_NUMBER=${buildNumber}, ${SPECS.length} surfaces)`);
}
