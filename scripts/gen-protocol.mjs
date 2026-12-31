#!/usr/bin/env node
/**
 * Zero-dependency canonical protocol compiler for aMirror v2.
 * Reads `contracts/app_protocol.json` and emits deterministic, contract-SHA-bannered files:
 *   1. core/crates/amirror-core/src/generated_protocol.rs
 *   2. apps/apple/Sources/AmirrorCoreFFI/Generated/AmirrorProtocol.generated.swift
 *   3. apps/windows/Amirror.Windows.Core/Generated/AmirrorProtocol.generated.cs
 *   4. apps/linux/gnome/src/generated/protocol.rs
 *   5. apps/linux/kde/generated/amirror_protocol.hpp
 *
 * Flags:
 *   --write  Write all generated outputs (default)
 *   --check  Verify all generated outputs match byte-for-byte without writing
 */

import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const contractRel = 'contracts/app_protocol.json';
const contractAbs = path.join(root, contractRel);

function toPascal(name) {
  return String(name)
    .split(/[^a-zA-Z0-9]+/)
    .filter(Boolean)
    .map((p) => p[0].toUpperCase() + p.slice(1).toLowerCase())
    .join('');
}

function toCamel(name) {
  const p = toPascal(name);
  return p ? p[0].toLowerCase() + p.slice(1) : '';
}

function toUpperSnake(name) {
  return String(name)
    .replace(/[^a-zA-Z0-9]+/g, '_')
    .toUpperCase();
}

function validateContract(doc) {
  if (!doc || typeof doc !== 'object') {
    throw new Error('app_protocol.json must be a JSON object');
  }
  if (doc.schema_version !== 1) {
    throw new Error(`Expected schema_version=1, got ${JSON.stringify(doc.schema_version)}`);
  }
  const flags = doc.dirty_mask?.flags;
  if (!Array.isArray(flags) || flags.length === 0) {
    throw new Error('dirty_mask.flags must be a non-empty array');
  }
  let computedAll = 0n;
  const seenBits = new Set();
  const flagNames = new Set();
  for (const f of flags) {
    if (typeof f.name !== 'string' || !/^[A-Z][A-Z0-9_]*$/.test(f.name)) {
      throw new Error(`Invalid dirty flag name: ${JSON.stringify(f.name)}`);
    }
    if (!Number.isInteger(f.bit) || f.bit < 0 || f.bit > 62) {
      throw new Error(`Invalid dirty flag bit for ${f.name}: ${JSON.stringify(f.bit)}`);
    }
    const expectedVal = 1n << BigInt(f.bit);
    if (typeof f.value !== 'number' || !Number.isSafeInteger(f.value) || BigInt(f.value) !== expectedVal) {
      throw new Error(`dirty flag ${f.name} value=${f.value} does not match 1<<${f.bit} (${expectedVal})`);
    }
    if (seenBits.has(f.bit)) {
      throw new Error(`Duplicate dirty flag bit: ${f.bit}`);
    }
    if (flagNames.has(f.name)) {
      throw new Error(`Duplicate dirty flag name: ${f.name}`);
    }
    seenBits.add(f.bit);
    flagNames.add(f.name);
    computedAll |= expectedVal;
  }
  if (typeof doc.dirty_mask.all !== 'number' || !Number.isSafeInteger(doc.dirty_mask.all) || BigInt(doc.dirty_mask.all) !== computedAll) {
    throw new Error(`dirty_mask.all=${doc.dirty_mask.all} does not equal OR of flags (${computedAll})`);
  }

  const effects = doc.app_effects;
  if (!Array.isArray(effects) || effects.length === 0) {
    throw new Error('app_effects must be a non-empty array');
  }
  const seenEffects = new Set();
  for (const e of effects) {
    if (typeof e.variant !== 'string' || !/^[a-z][a-z0-9_]*$/.test(e.variant)) {
      throw new Error(`Invalid app_effects variant: ${JSON.stringify(e.variant)}`);
    }
    if (seenEffects.has(e.variant)) {
      throw new Error(`Duplicate app_effects variant: ${e.variant}`);
    }
    seenEffects.add(e.variant);
  }

  const headerFields = doc.snapshot_header?.fields;
  if (!Array.isArray(headerFields) || headerFields.length === 0) {
    throw new Error('snapshot_header.fields must be a non-empty array');
  }
  const requiredHeader = [
    'state_rev',
    'dirty_mask',
    'abi_version',
    'media_abi_version',
    'session_id',
    'adb_server_epoch',
    'suppress_auto_mirror',
  ];
  const presentHeader = new Set(headerFields.map((f) => f.name));
  for (const req of requiredHeader) {
    if (!presentHeader.has(req)) {
      throw new Error(`snapshot_header.fields missing required field: ${req}`);
    }
  }

  const ops = doc.dispatch_ops;
  if (!Array.isArray(ops) || ops.length === 0) {
    throw new Error('dispatch_ops must be a non-empty array');
  }
  const seenOps = new Set();
  for (const op of ops) {
    if (typeof op.op !== 'string' || !/^[a-z][a-z0-9_]*$/.test(op.op)) {
      throw new Error(`Invalid dispatch_ops op name: ${JSON.stringify(op.op)}`);
    }
    if (seenOps.has(op.op)) {
      throw new Error(`Duplicate dispatch op: ${op.op}`);
    }
    seenOps.add(op.op);
    if (!Array.isArray(op.dirty_mask)) {
      throw new Error(`Op ${op.op} dirty_mask must be an array`);
    }
    for (const df of op.dirty_mask) {
      if (!flagNames.has(df)) {
        throw new Error(`Op ${op.op} references unknown dirty flag: ${df}`);
      }
    }
  }
}

function rustType(t) {
  switch (t) {
    case 'u64': return 'u64';
    case 'u32': return 'u32';
    case 'bool': return 'bool';
    default: throw new Error(`Unsupported header type for Rust: ${t}`);
  }
}

function swiftType(t) {
  switch (t) {
    case 'u64': return 'UInt64';
    case 'u32': return 'UInt32';
    case 'bool': return 'Bool';
    default: throw new Error(`Unsupported header type for Swift: ${t}`);
  }
}

function csType(t) {
  switch (t) {
    case 'u64': return 'ulong';
    case 'u32': return 'uint';
    case 'bool': return 'bool';
    default: throw new Error(`Unsupported header type for C#: ${t}`);
  }
}

function cppType(t) {
  switch (t) {
    case 'u64': return 'std::uint64_t';
    case 'u32': return 'std::uint32_t';
    case 'bool': return 'bool';
    default: throw new Error(`Unsupported header type for C++: ${t}`);
  }
}

function emitRustCore(doc, digest) {
  const banner = `// GENERATED BY scripts/gen-protocol.mjs (contract_sha256:${digest}) — DO NOT EDIT`;
  const flags = doc.dirty_mask.flags;
  const allHex = `0x${doc.dirty_mask.all.toString(16).toUpperCase()}`;
  const effects = doc.app_effects;
  const fields = doc.snapshot_header.fields;
  const ops = doc.dispatch_ops;

  const lines = [
    banner,
    '',
    `pub const PROTOCOL_SCHEMA_VERSION: u32 = ${doc.schema_version};`,
    `pub const PROTOCOL_CONTRACT_SHA256: &str = "${digest}";`,
    '',
    ...flags.map((f) => `pub const DIRTY_${f.name}: u64 = 1u64 << ${f.bit};`),
    `pub const DIRTY_ALL: u64 = ${allHex};`,
    '',
    '#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, serde::Serialize, serde::Deserialize)]',
    '#[serde(rename_all = "snake_case")]',
    'pub enum AppEffectKind {',
    ...effects.map((e) => `    ${toPascal(e.variant)},`),
    '}',
    '',
    'impl AppEffectKind {',
    '    pub const ALL: &[Self] = &[',
    ...effects.map((e) => `        Self::${toPascal(e.variant)},`),
    '    ];',
    '',
    '    pub const fn as_str(self) -> &\'static str {',
    '        match self {',
    ...effects.map((e) => `            Self::${toPascal(e.variant)} => "${e.variant}",`),
    '        }',
    '    }',
    '}',
    '',
    '#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]',
    'pub struct SnapshotHeader {',
    ...fields.map((f) => `    pub ${f.name}: ${rustType(f.type)},`),
    '}',
    '',
    '#[derive(Clone, Copy, Debug, PartialEq, Eq)]',
    'pub struct DispatchOpDescriptor {',
    '    pub op: &\'static str,',
    '    pub namespace: &\'static str,',
    '    pub mutates: bool,',
    '    pub dirty_mask: u64,',
    '}',
    '',
    'pub mod ops {',
    ...ops.map((o) => `    pub const ${toUpperSnake(o.op)}: &str = "${o.op}";`),
    '}',
    '',
    'pub const DISPATCH_OPS: &[DispatchOpDescriptor] = &[',
    ...ops.map((o) => {
      const maskExpr = o.dirty_mask.length > 0
        ? o.dirty_mask.map((n) => `DIRTY_${n}`).join(' | ')
        : '0';
      return `    DispatchOpDescriptor { op: "${o.op}", namespace: "${o.namespace}", mutates: ${o.mutates}, dirty_mask: ${maskExpr} },`;
    }),
    '];',
    '',
    'pub fn dirty_mask_for_op(op: &str) -> u64 {',
    '    DISPATCH_OPS',
    '        .iter()',
    '        .find(|d| d.op == op)',
    '        .map(|d| d.dirty_mask)',
    '        .unwrap_or(0)',
    '}',
    '',
  ];
  return lines.join('\n');
}

function emitRustGnome(doc, digest) {
  const banner = `// GENERATED BY scripts/gen-protocol.mjs (contract_sha256:${digest}) — DO NOT EDIT`;
  const flags = doc.dirty_mask.flags;
  const allHex = `0x${doc.dirty_mask.all.toString(16).toUpperCase()}`;
  const effects = doc.app_effects;
  const fields = doc.snapshot_header.fields;
  const ops = doc.dispatch_ops;

  const lines = [
    banner,
    '',
    `pub const PROTOCOL_SCHEMA_VERSION: u32 = ${doc.schema_version};`,
    `pub const PROTOCOL_CONTRACT_SHA256: &str = "${digest}";`,
    '',
    ...flags.map((f) => `pub const DIRTY_${f.name}: u64 = 1u64 << ${f.bit};`),
    `pub const DIRTY_ALL: u64 = ${allHex};`,
    '',
    '#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]',
    'pub enum AppEffectKind {',
    ...effects.map((e) => `    ${toPascal(e.variant)},`),
    '}',
    '',
    'impl AppEffectKind {',
    '    pub const fn as_str(self) -> &\'static str {',
    '        match self {',
    ...effects.map((e) => `            Self::${toPascal(e.variant)} => "${e.variant}",`),
    '        }',
    '    }',
    '}',
    '',
    '#[derive(Clone, Copy, Debug, PartialEq, Eq)]',
    'pub struct SnapshotHeader {',
    ...fields.map((f) => `    pub ${f.name}: ${rustType(f.type)},`),
    '}',
    '',
    'pub mod ops {',
    ...ops.map((o) => `    pub const ${toUpperSnake(o.op)}: &str = "${o.op}";`),
    '}',
    '',
  ];
  return lines.join('\n');
}

function emitSwift(doc, digest) {
  const banner = `// GENERATED BY scripts/gen-protocol.mjs (contract_sha256:${digest}) — DO NOT EDIT`;
  const flags = doc.dirty_mask.flags;
  const allHex = `0x${doc.dirty_mask.all.toString(16).toUpperCase()}`;
  const effects = doc.app_effects;
  const fields = doc.snapshot_header.fields;
  const ops = doc.dispatch_ops;

  const lines = [
    banner,
    'import Foundation',
    '',
    'public enum AmirrorProtocolContract {',
    `    public static let schemaVersion: UInt32 = ${doc.schema_version}`,
    `    public static let contractSha256: String = "${digest}"`,
    '}',
    '',
    'public struct AmirrorDirtyMask: OptionSet, Sendable, Equatable, Hashable {',
    '    public let rawValue: UInt64',
    '    public init(rawValue: UInt64) { self.rawValue = rawValue }',
    '',
    ...flags.map((f) => `    public static let ${toCamel(f.name)} = AmirrorDirtyMask(rawValue: 1 << ${f.bit})`),
    `    public static let all = AmirrorDirtyMask(rawValue: ${allHex})`,
    '}',
    '',
    'public enum AmirrorAppEffectKind: String, CaseIterable, Codable, Sendable {',
    ...effects.map((e) => `    case ${toCamel(e.variant)} = "${e.variant}"`),
    '}',
    '',
    'public struct AmirrorSnapshotHeader: Codable, Sendable, Equatable {',
    ...fields.map((f) => `    public let ${toCamel(f.name)}: ${swiftType(f.type)}`),
    '',
    '    private enum CodingKeys: String, CodingKey {',
    ...fields.map((f) => `        case ${toCamel(f.name)} = "${f.name}"`),
    '    }',
    '',
    '    public init(',
    ...fields.map((f, idx) => `        ${toCamel(f.name)}: ${swiftType(f.type)}${idx + 1 < fields.length ? ',' : ''}`),
    '    ) {',
    ...fields.map((f) => `        self.${toCamel(f.name)} = ${toCamel(f.name)}`),
    '    }',
    '}',
    '',
    'public enum AmirrorDispatchOp {',
    ...ops.map((o) => `    public static let ${toCamel(o.op)}: String = "${o.op}"`),
    '}',
    '',
  ];
  return lines.join('\n');
}

function emitCSharp(doc, digest) {
  const banner = `// GENERATED BY scripts/gen-protocol.mjs (contract_sha256:${digest}) — DO NOT EDIT`;
  const flags = doc.dirty_mask.flags;
  const allHex = `0x${doc.dirty_mask.all.toString(16).toUpperCase()}`;
  const effects = doc.app_effects;
  const fields = doc.snapshot_header.fields;
  const ops = doc.dispatch_ops;

  const lines = [
    banner,
    'using System;',
    'using System.Text.Json.Serialization;',
    '',
    'namespace Spina.Generated;',
    '',
    'public static class AmirrorProtocolContract',
    '{',
    `    public const uint SchemaVersion = ${doc.schema_version}u;`,
    `    public const string ContractSha256 = "${digest}";`,
    '}',
    '',
    '[Flags]',
    'public enum AmirrorDirtyMask : ulong',
    '{',
    '    None = 0UL,',
    ...flags.map((f) => `    ${toPascal(f.name)} = 1UL << ${f.bit},`),
    `    All = ${allHex}UL,`,
    '}',
    '',
    'public enum AmirrorAppEffectKind',
    '{',
    ...effects.map((e) => `    ${toPascal(e.variant)},`),
    '}',
    '',
    'public sealed record AmirrorSnapshotHeader(',
    ...fields.map((f, idx) => {
      const comma = idx + 1 < fields.length ? ',' : '';
      return `    [property: JsonPropertyName("${f.name}")] ${csType(f.type)} ${toPascal(f.name)}${comma}`;
    }),
    ');',
    '',
    'public static class AmirrorDispatchOps',
    '{',
    ...ops.map((o) => `    public const string ${toPascal(o.op)} = "${o.op}";`),
    '}',
    '',
  ];
  return lines.join('\n');
}

function emitCpp(doc, digest) {
  const banner = `// GENERATED BY scripts/gen-protocol.mjs (contract_sha256:${digest}) — DO NOT EDIT`;
  const flags = doc.dirty_mask.flags;
  const allHex = `0x${doc.dirty_mask.all.toString(16).toUpperCase()}`;
  const effects = doc.app_effects;
  const fields = doc.snapshot_header.fields;
  const ops = doc.dispatch_ops;

  const lines = [
    banner,
    '#pragma once',
    '',
    '#include <cstdint>',
    '',
    'namespace amirror::protocol {',
    '',
    `inline constexpr std::uint32_t kSchemaVersion = ${doc.schema_version}u;`,
    `inline constexpr const char* kContractSha256 = "${digest}";`,
    '',
    'namespace dirty_mask {',
    ...flags.map((f) => `inline constexpr std::uint64_t k${toPascal(f.name)} = 1ULL << ${f.bit};`),
    `inline constexpr std::uint64_t kAll = ${allHex}ULL;`,
    '}  // namespace dirty_mask',
    '',
    'enum class AppEffectKind : std::uint32_t {',
    ...effects.map((e, idx) => `    ${toPascal(e.variant)} = ${idx},`),
    '};',
    '',
    'struct SnapshotHeader {',
    ...fields.map((f) => `    ${cppType(f.type)} ${f.name} = ${f.type === 'bool' ? 'false' : '0'};`),
    '};',
    '',
    'namespace ops {',
    ...ops.map((o) => `inline constexpr const char* k${toPascal(o.op)} = "${o.op}";`),
    '}  // namespace ops',
    '',
    '}  // namespace amirror::protocol',
    '',
  ];
  return lines.join('\n');
}

function main() {
  const args = process.argv.slice(2);
  const checkMode = args.includes('--check');
  const writeMode = args.includes('--write') || !checkMode;
  if (args.includes('--check') && args.includes('--write')) {
    throw new Error('Specify either --check or --write, not both');
  }

  const raw = fs.readFileSync(contractAbs, 'utf8');
  const doc = JSON.parse(raw);
  validateContract(doc);

  const digest = crypto.createHash('sha256').update(raw).digest('hex');

  const outputs = [
    ['core/crates/amirror-core/src/generated_protocol.rs', emitRustCore(doc, digest)],
    ['apps/apple/Sources/AmirrorCoreFFI/Generated/AmirrorProtocol.generated.swift', emitSwift(doc, digest)],
    ['apps/windows/Amirror.Windows.Core/Generated/AmirrorProtocol.generated.cs', emitCSharp(doc, digest)],
    ['apps/linux/gnome/src/generated/protocol.rs', emitRustGnome(doc, digest)],
    ['apps/linux/kde/generated/amirror_protocol.hpp', emitCpp(doc, digest)],
  ];

  let drifted = false;
  for (const [rel, content] of outputs) {
    const abs = path.join(root, rel);
    if (checkMode) {
      if (!fs.existsSync(abs)) {
        console.error(`MISSING ${rel}`);
        drifted = true;
        continue;
      }
      const existing = fs.readFileSync(abs, 'utf8');
      if (existing !== content) {
        console.error(`DRIFT ${rel}`);
        drifted = true;
      }
    } else if (writeMode) {
      fs.mkdirSync(path.dirname(abs), { recursive: true });
      fs.writeFileSync(abs, content, 'utf8');
      console.log(`WROTE ${rel} (${Buffer.byteLength(content, 'utf8')} bytes)`);
    }
  }

  if (checkMode) {
    if (drifted) {
      console.error('FAIL gen-protocol.mjs --check (run: node scripts/gen-protocol.mjs --write)');
      process.exit(1);
    }
    console.log(`PASS gen-protocol.mjs --check (${outputs.length} files, sha256:${digest.slice(0, 12)})`);
  }
}

main();
