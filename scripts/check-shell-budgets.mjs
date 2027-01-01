#!/usr/bin/env node
/**
 * Zero-dependency shell production LOC budget guard for aMirror v2.
 * Excludes tests and Generated/generated/build/target/bin/obj directories.
 *
 * Flags:
 *   --json  Emit machine-readable JSON summary
 */

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const jsonOut = process.argv.includes('--json');

const SKIP_DIRS = new Set([
  'Generated',
  'generated',
  'Tests',
  'tests',
  'Amirror.Windows.Tests',
  'bin',
  'obj',
  'build',
  'target',
  '.build',
  '.git',
]);

const SHELL_SPECS = [
  {
    name: 'macos',
    dir: 'apps/apple/Sources',
    exts: new Set(['.swift']),
    baselineCap: 15338,
    targetCeiling: 7800,
  },
  {
    name: 'windows',
    dir: 'apps/windows',
    exts: new Set(['.cs', '.xaml']),
    baselineCap: 10975,
    targetCeiling: 6800,
  },
  {
    name: 'gnome',
    dir: 'apps/linux/gnome/src',
    exts: new Set(['.rs']),
    baselineCap: 6210,
    targetCeiling: 3250,
  },
  {
    name: 'kde',
    dir: 'apps/linux/kde',
    exts: new Set(['.cpp', '.hpp', '.qml']),
    baselineCap: 6952,
    targetCeiling: 4300,
  },
];

function isExcludedFile(filename) {
  return (
    filename === 'tests.rs' ||
    filename.startsWith('tst_') ||
    filename.endsWith('Tests.cs') ||
    filename.endsWith('Tests.swift')
  );
}

function countLines(filePath) {
  const text = fs.readFileSync(filePath, 'utf8');
  if (text.length === 0) return 0;
  const normalized = text.endsWith('\n') ? text.slice(0, -1) : text;
  return normalized.length === 0 ? 0 : normalized.split('\n').length;
}

function walk(baseDir, curDir, exts, out) {
  for (const entry of fs.readdirSync(curDir, { withFileTypes: true })) {
    if (SKIP_DIRS.has(entry.name)) continue;
    const full = path.join(curDir, entry.name);
    if (entry.isDirectory()) {
      walk(baseDir, full, exts, out);
    } else if (entry.isFile()) {
      if (isExcludedFile(entry.name)) continue;
      if (!exts.has(path.extname(entry.name).toLowerCase())) continue;
      out.push(full);
    }
  }
}

function main() {
  let failed = false;
  const shells = {};
  for (const spec of SHELL_SPECS) {
    const absDir = path.join(root, spec.dir);
    const files = [];
    walk(absDir, absDir, spec.exts, files);
    files.sort();
    let prodLoc = 0;
    for (const f of files) prodLoc += countLines(f);
    const ok = prodLoc <= spec.baselineCap;
    if (!ok) failed = true;
    shells[spec.name] = {
      dir: spec.dir,
      files: files.length,
      prod_loc: prodLoc,
      baseline_cap: spec.baselineCap,
      target_ceiling: spec.targetCeiling,
      headroom: spec.baselineCap - prodLoc,
      ok,
    };
  }

  const report = {
    schema_version: 1,
    ok: !failed,
    shells,
  };

  if (jsonOut) {
    console.log(JSON.stringify(report, null, 2));
  } else {
    console.log(failed ? 'FAIL check-shell-budgets' : 'PASS check-shell-budgets');
    for (const [name, s] of Object.entries(shells)) {
      const status = s.ok ? 'OK' : 'OVER';
      console.log(
        `  [${status}] ${name.padEnd(7)} prod_loc=${String(s.prod_loc).padStart(5)} / baseline_cap=${s.baseline_cap} (target=${s.target_ceiling}, files=${s.files}, headroom=${s.headroom})`
      );
    }
  }

  if (failed) process.exit(1);
}

main();
