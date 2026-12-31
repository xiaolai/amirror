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

  const devSlice = doc.snapshot_slices?.devices;
  if (!devSlice || typeof devSlice !== 'object') {
    throw new Error('snapshot_slices.devices is required');
  }
  for (const key of ['battery_fields', 'row_fields', 'launch_route_fields', 'fields']) {
    if (!Array.isArray(devSlice[key]) || devSlice[key].length === 0) {
      throw new Error(`snapshot_slices.devices.${key} must be a non-empty array`);
    }
  }
  if (!Array.isArray(devSlice.launch_route_kinds) || devSlice.launch_route_kinds.length === 0) {
    throw new Error('snapshot_slices.devices.launch_route_kinds must be a non-empty array');
  }
  const sessSlice = doc.snapshot_slices?.sessions;
  if (!sessSlice || !Array.isArray(sessSlice.row_fields) || !Array.isArray(sessSlice.fields)) {
    throw new Error('snapshot_slices.sessions.row_fields and fields are required');
  }
  const prefsSlice = doc.snapshot_slices?.prefs;
  if (!prefsSlice || !Array.isArray(prefsSlice.saved_wifi_endpoint_fields) || !Array.isArray(prefsSlice.fields)) {
    throw new Error('snapshot_slices.prefs.saved_wifi_endpoint_fields and fields are required');
  }
  const filesSlice = doc.snapshot_slices?.files;
  if (!filesSlice || !Array.isArray(filesSlice.item_fields) || !Array.isArray(filesSlice.entry_fields) || !Array.isArray(filesSlice.fields)) {
    throw new Error('snapshot_slices.files item_fields, entry_fields, and fields are required');
  }
  const appsSlice = doc.snapshot_slices?.apps;
  if (!appsSlice || !Array.isArray(appsSlice.row_fields) || !Array.isArray(appsSlice.fields)) {
    throw new Error('snapshot_slices.apps row_fields and fields are required');
  }
  const notifySlice = doc.snapshot_slices?.notify;
  if (!notifySlice || !Array.isArray(notifySlice.alert_fields) || !Array.isArray(notifySlice.fields)) {
    throw new Error('snapshot_slices.notify alert_fields and fields are required');
  }
  const clipSlice = doc.snapshot_slices?.clipboard;
  if (!clipSlice || !Array.isArray(clipSlice.agent_fields) || !Array.isArray(clipSlice.capability_kinds) || !Array.isArray(clipSlice.fields)) {
    throw new Error('snapshot_slices.clipboard agent_fields, capability_kinds, and fields are required');
  }
}

function mapSchemaType(t, lang) {
  const opt = t.endsWith('?');
  const arr = t.endsWith('[]');
  const base = opt ? t.slice(0, -1) : arr ? t.slice(0, -2) : t;
  const prim = {
    rust: {
      u64: 'u64', u32: 'u32', u8: 'u8', i32: 'i32', bool: 'bool', string: 'String',
      DeviceBatteryInfo: 'DeviceBatteryInfo', DeviceSnapshotRow: 'DeviceSnapshotRow',
      LaunchRoute: 'LaunchRoute', SessionSnapshotRow: 'SessionSnapshotRow',
      FileTransferSnapshotRow: 'FileTransferSnapshotRow', RemoteFileSnapshotRow: 'RemoteFileSnapshotRow',
      LaunchableAppSnapshotRow: 'LaunchableAppSnapshotRow', NotifyAlertSnapshotRow: 'NotifyAlertSnapshotRow',
      ClipboardAgentSnapshotRow: 'ClipboardAgentSnapshotRow',
    },
    swift: {
      u64: 'UInt64', u32: 'UInt32', u8: 'UInt8', i32: 'Int32', bool: 'Bool', string: 'String',
      DeviceBatteryInfo: 'AmirrorDeviceBatteryInfo', DeviceSnapshotRow: 'AmirrorDeviceSnapshotRow',
      LaunchRoute: 'AmirrorLaunchRoute', SessionSnapshotRow: 'AmirrorSessionSnapshotRow',
      FileTransferSnapshotRow: 'AmirrorFileTransferSnapshotRow', RemoteFileSnapshotRow: 'AmirrorRemoteFileSnapshotRow',
      LaunchableAppSnapshotRow: 'AmirrorLaunchableAppSnapshotRow', NotifyAlertSnapshotRow: 'AmirrorNotifyAlertSnapshotRow',
      ClipboardAgentSnapshotRow: 'AmirrorClipboardAgentSnapshotRow',
    },
    cs: {
      u64: 'ulong', u32: 'uint', u8: 'byte', i32: 'int', bool: 'bool', string: 'string',
      DeviceBatteryInfo: 'AmirrorDeviceBatteryInfo', DeviceSnapshotRow: 'AmirrorDeviceSnapshotRow',
      LaunchRoute: 'AmirrorLaunchRoute', SessionSnapshotRow: 'AmirrorSessionSnapshotRow',
      FileTransferSnapshotRow: 'AmirrorFileTransferSnapshotRow', RemoteFileSnapshotRow: 'AmirrorRemoteFileSnapshotRow',
      LaunchableAppSnapshotRow: 'AmirrorLaunchableAppSnapshotRow', NotifyAlertSnapshotRow: 'AmirrorNotifyAlertSnapshotRow',
      ClipboardAgentSnapshotRow: 'AmirrorClipboardAgentSnapshotRow',
    },
    cpp: {
      u64: 'std::uint64_t', u32: 'std::uint32_t', u8: 'std::uint8_t', i32: 'std::int32_t', bool: 'bool', string: 'std::string',
      DeviceBatteryInfo: 'DeviceBatteryInfo', DeviceSnapshotRow: 'DeviceSnapshotRow',
      LaunchRoute: 'LaunchRoute', SessionSnapshotRow: 'SessionSnapshotRow',
      FileTransferSnapshotRow: 'FileTransferSnapshotRow', RemoteFileSnapshotRow: 'RemoteFileSnapshotRow',
      LaunchableAppSnapshotRow: 'LaunchableAppSnapshotRow', NotifyAlertSnapshotRow: 'NotifyAlertSnapshotRow',
      ClipboardAgentSnapshotRow: 'ClipboardAgentSnapshotRow',
    },
  }[lang][base];
  if (!prim) throw new Error(`Unsupported schema type ${t} for ${lang}`);
  if (arr) {
    return lang === 'rust' ? `Vec<${prim}>`
      : lang === 'swift' ? `[${prim}]`
      : lang === 'cs' ? `IReadOnlyList<${prim}>`
      : `std::vector<${prim}>`;
  }
  if (opt) {
    return lang === 'rust' ? `Option<${prim}>`
      : lang === 'swift' ? `${prim}?`
      : lang === 'cs' ? `${prim}?`
      : `std::optional<${prim}>`;
  }
  return prim;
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
    '#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]',
    'pub struct DeviceBatteryInfo {',
    ...doc.snapshot_slices.devices.battery_fields.map((f) => `    pub ${f.name}: ${mapSchemaType(f.type, 'rust')},`),
    '}',
    '',
    '#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]',
    'pub struct DeviceSnapshotRow {',
    ...doc.snapshot_slices.devices.row_fields.map((f) => `    pub ${f.name}: ${mapSchemaType(f.type, 'rust')},`),
    '}',
    '',
    '#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]',
    'pub struct LaunchRoute {',
    ...doc.snapshot_slices.devices.launch_route_fields.map((f) => `    pub ${f.name}: ${mapSchemaType(f.type, 'rust')},`),
    '}',
    '',
    'impl LaunchRoute {',
    ...doc.snapshot_slices.devices.launch_route_kinds.map((k) => `    pub const ${toUpperSnake(k)}: &'static str = "${k}";`),
    '}',
    '',
    '#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]',
    'pub struct DevicesSlice {',
    ...doc.snapshot_slices.devices.fields.map((f) => `    pub ${f.name}: ${mapSchemaType(f.type, 'rust')},`),
    '}',
    '',
    '#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]',
    'pub struct SessionSnapshotRow {',
    ...doc.snapshot_slices.sessions.row_fields.map((f) => `    pub ${f.name}: ${mapSchemaType(f.type, 'rust')},`),
    '}',
    '',
    '#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]',
    'pub struct SessionsSlice {',
    ...doc.snapshot_slices.sessions.fields.map((f) => `    pub ${f.name}: ${mapSchemaType(f.type, 'rust')},`),
    '}',
    '',
    '#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]',
    'pub struct PrefsSliceHeader {',
    ...doc.snapshot_slices.prefs.fields.map((f) => `    pub ${f.name}: ${mapSchemaType(f.type, 'rust')},`),
    '}',
    '',
    '#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]',
    'pub struct FileTransferSnapshotRow {',
    ...doc.snapshot_slices.files.item_fields.map((f) => `    pub ${f.name}: ${mapSchemaType(f.type, 'rust')},`),
    '}',
    '',
    '#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]',
    'pub struct RemoteFileSnapshotRow {',
    ...doc.snapshot_slices.files.entry_fields.map((f) => `    pub ${f.name}: ${mapSchemaType(f.type, 'rust')},`),
    '}',
    '',
    '#[derive(Clone, Debug, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]',
    'pub struct FilesSlice {',
    ...doc.snapshot_slices.files.fields.map((f) => `    pub ${f.name}: ${mapSchemaType(f.type, 'rust')},`),
    '}',
    '',
    '#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]',
    'pub struct LaunchableAppSnapshotRow {',
    ...doc.snapshot_slices.apps.row_fields.map((f) => `    pub ${f.name}: ${mapSchemaType(f.type, 'rust')},`),
    '}',
    '',
    '#[derive(Clone, Debug, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]',
    'pub struct AppsSlice {',
    ...doc.snapshot_slices.apps.fields.map((f) => `    pub ${f.name}: ${mapSchemaType(f.type, 'rust')},`),
    '}',
    '',
    '#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]',
    'pub struct NotifyAlertSnapshotRow {',
    ...doc.snapshot_slices.notify.alert_fields.map((f) => `    pub ${f.name}: ${mapSchemaType(f.type, 'rust')},`),
    '}',
    '',
    '#[derive(Clone, Debug, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]',
    'pub struct NotifySlice {',
    ...doc.snapshot_slices.notify.fields.map((f) => `    pub ${f.name}: ${mapSchemaType(f.type, 'rust')},`),
    '}',
    '',
    '#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]',
    'pub struct ClipboardAgentSnapshotRow {',
    ...doc.snapshot_slices.clipboard.agent_fields.map((f) => `    pub ${f.name}: ${mapSchemaType(f.type, 'rust')},`),
    '}',
    '',
    '#[derive(Clone, Debug, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]',
    'pub struct ClipboardSlice {',
    ...doc.snapshot_slices.clipboard.fields.map((f) => `    pub ${f.name}: ${mapSchemaType(f.type, 'rust')},`),
    '}',
    '',
    'impl ClipboardSlice {',
    ...doc.snapshot_slices.clipboard.capability_kinds.map((k) => `    pub const CAP_${toUpperSnake(k)}: &'static str = "${k}";`),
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
    '#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]',
    'pub struct DeviceBatteryInfo {',
    ...doc.snapshot_slices.devices.battery_fields.map((f) => `    pub ${f.name}: ${mapSchemaType(f.type, 'rust')},`),
    '}',
    '',
    '#[derive(Clone, Debug, PartialEq, Eq)]',
    'pub struct DeviceSnapshotRow {',
    ...doc.snapshot_slices.devices.row_fields.map((f) => `    pub ${f.name}: ${mapSchemaType(f.type, 'rust')},`),
    '}',
    '',
    '#[derive(Clone, Debug, PartialEq, Eq)]',
    'pub struct LaunchRoute {',
    ...doc.snapshot_slices.devices.launch_route_fields.map((f) => `    pub ${f.name}: ${mapSchemaType(f.type, 'rust')},`),
    '}',
    '',
    'impl LaunchRoute {',
    ...doc.snapshot_slices.devices.launch_route_kinds.map((k) => `    pub const ${toUpperSnake(k)}: &'static str = "${k}";`),
    '}',
    '',
    '#[derive(Clone, Debug, PartialEq, Eq)]',
    'pub struct DevicesSlice {',
    ...doc.snapshot_slices.devices.fields.map((f) => `    pub ${f.name}: ${mapSchemaType(f.type, 'rust')},`),
    '}',
    '',
    '#[derive(Clone, Debug, PartialEq, Eq)]',
    '#[allow(dead_code)]',
    'pub struct SessionSnapshotRow {',
    ...doc.snapshot_slices.sessions.row_fields.map((f) => `    pub ${f.name}: ${mapSchemaType(f.type, 'rust')},`),
    '}',
    '',
    '#[derive(Clone, Debug, PartialEq, Eq)]',
    '#[allow(dead_code)]',
    'pub struct SessionsSlice {',
    ...doc.snapshot_slices.sessions.fields.map((f) => `    pub ${f.name}: ${mapSchemaType(f.type, 'rust')},`),
    '}',
    '',
    '#[derive(Clone, Debug, PartialEq, Eq)]',
    '#[allow(dead_code)]',
    'pub struct FileTransferSnapshotRow {',
    ...doc.snapshot_slices.files.item_fields.map((f) => `    pub ${f.name}: ${mapSchemaType(f.type, 'rust')},`),
    '}',
    '',
    '#[derive(Clone, Debug, PartialEq, Eq)]',
    '#[allow(dead_code)]',
    'pub struct RemoteFileSnapshotRow {',
    ...doc.snapshot_slices.files.entry_fields.map((f) => `    pub ${f.name}: ${mapSchemaType(f.type, 'rust')},`),
    '}',
    '',
    '#[derive(Clone, Debug, Default, PartialEq, Eq)]',
    '#[allow(dead_code)]',
    'pub struct FilesSlice {',
    ...doc.snapshot_slices.files.fields.map((f) => `    pub ${f.name}: ${mapSchemaType(f.type, 'rust')},`),
    '}',
    '',
    '#[derive(Clone, Debug, PartialEq, Eq)]',
    '#[allow(dead_code)]',
    'pub struct LaunchableAppSnapshotRow {',
    ...doc.snapshot_slices.apps.row_fields.map((f) => `    pub ${f.name}: ${mapSchemaType(f.type, 'rust')},`),
    '}',
    '',
    '#[derive(Clone, Debug, Default, PartialEq, Eq)]',
    '#[allow(dead_code)]',
    'pub struct AppsSlice {',
    ...doc.snapshot_slices.apps.fields.map((f) => `    pub ${f.name}: ${mapSchemaType(f.type, 'rust')},`),
    '}',
    '',
    '#[derive(Clone, Debug, PartialEq, Eq)]',
    '#[allow(dead_code)]',
    'pub struct NotifyAlertSnapshotRow {',
    ...doc.snapshot_slices.notify.alert_fields.map((f) => `    pub ${f.name}: ${mapSchemaType(f.type, 'rust')},`),
    '}',
    '',
    '#[derive(Clone, Debug, Default, PartialEq, Eq)]',
    '#[allow(dead_code)]',
    'pub struct NotifySlice {',
    ...doc.snapshot_slices.notify.fields.map((f) => `    pub ${f.name}: ${mapSchemaType(f.type, 'rust')},`),
    '}',
    '',
    '#[derive(Clone, Debug, PartialEq, Eq)]',
    '#[allow(dead_code)]',
    'pub struct ClipboardAgentSnapshotRow {',
    ...doc.snapshot_slices.clipboard.agent_fields.map((f) => `    pub ${f.name}: ${mapSchemaType(f.type, 'rust')},`),
    '}',
    '',
    '#[derive(Clone, Debug, Default, PartialEq, Eq)]',
    '#[allow(dead_code)]',
    'pub struct ClipboardSlice {',
    ...doc.snapshot_slices.clipboard.fields.map((f) => `    pub ${f.name}: ${mapSchemaType(f.type, 'rust')},`),
    '}',
    '',
    '#[allow(dead_code)]',
    'impl ClipboardSlice {',
    ...doc.snapshot_slices.clipboard.capability_kinds.map((k) => `    pub const CAP_${toUpperSnake(k)}: &'static str = "${k}";`),
    '}',
    '',
    'impl DeviceBatteryInfo {',
    '    pub fn from_json(v: &serde_json::Value) -> Option<Self> {',
    '        let obj = v.as_object()?;',
    '        Some(Self {',
    '            level: obj.get("level").and_then(|x| x.as_u64()).and_then(|n| u8::try_from(n).ok()).filter(|&n| n <= 100),',
    '            charging: obj.get("charging").and_then(|x| x.as_bool()).unwrap_or(false),',
    '            status: obj.get("status").and_then(|x| x.as_i64()).and_then(|n| i32::try_from(n).ok()),',
    '            wireless_powered: obj.get("wireless_powered").and_then(|x| x.as_bool()).unwrap_or(false),',
    '        })',
    '    }',
    '}',
    '',
    'impl DeviceSnapshotRow {',
    '    pub fn from_json(v: &serde_json::Value) -> Option<Self> {',
    '        let obj = v.as_object()?;',
    '        let serial = obj.get("serial")?.as_str()?.to_string();',
    '        Some(Self {',
    '            serial: serial.clone(),',
    '            state: obj.get("state").and_then(|x| x.as_str()).unwrap_or("offline").to_string(),',
    '            online: obj.get("online").and_then(|x| x.as_bool()).unwrap_or(false),',
    '            unauthorized: obj.get("unauthorized").and_then(|x| x.as_bool()).unwrap_or(false),',
    '            model: obj.get("model").and_then(|x| x.as_str()).map(ToString::to_string),',
    '            product: obj.get("product").and_then(|x| x.as_str()).map(ToString::to_string),',
    '            transport_id: obj.get("transport_id").and_then(|x| x.as_str()).map(ToString::to_string),',
    '            display_name: obj.get("display_name").and_then(|x| x.as_str()).filter(|s| !s.is_empty()).unwrap_or(&serial).to_string(),',
    '            is_wifi: obj.get("is_wifi").and_then(|x| x.as_bool()).unwrap_or(false),',
    '            is_emulator: obj.get("is_emulator").and_then(|x| x.as_bool()).unwrap_or(false),',
    '            transport_label: obj.get("transport_label").and_then(|x| x.as_str()).unwrap_or("Offline").to_string(),',
    '            resolution: obj.get("resolution").and_then(|x| x.as_str()).unwrap_or("offline").to_string(),',
    '            hardware_serial: obj.get("hardware_serial").and_then(|x| x.as_str()).filter(|s| !s.is_empty()).map(ToString::to_string),',
    '            battery: obj.get("battery").and_then(DeviceBatteryInfo::from_json),',
    '        })',
    '    }',
    '}',
    '',
    'impl LaunchRoute {',
    '    pub fn from_json(v: &serde_json::Value) -> Self {',
    '        Self {',
    '            kind: v.get("kind").and_then(|x| x.as_str()).unwrap_or(Self::STAY_IN_TRAY).to_string(),',
    '            serial: v.get("serial").and_then(|x| x.as_str()).filter(|s| !s.is_empty()).map(ToString::to_string),',
    '            suppressed: v.get("suppressed").and_then(|x| x.as_bool()).unwrap_or(false),',
    '        }',
    '    }',
    '}',
    '',
    'impl DevicesSlice {',
    '    pub fn from_json(v: &serde_json::Value) -> Option<Self> {',
    '        let obj = v.as_object()?;',
    '        let devices = obj.get("devices").and_then(|x| x.as_array()).map(|arr| arr.iter().filter_map(DeviceSnapshotRow::from_json).collect()).unwrap_or_default();',
    '        Some(Self {',
    '            devices,',
    '            selected_serial: obj.get("selected_serial").and_then(|x| x.as_str()).filter(|s| !s.is_empty()).map(ToString::to_string),',
    '            adb_server_epoch: obj.get("adb_server_epoch").and_then(|x| x.as_u64()).unwrap_or(0),',
    '            suppress_auto_mirror: obj.get("suppress_auto_mirror").and_then(|x| x.as_bool()).unwrap_or(false),',
    '            launch_route: obj.get("launch_route").map(LaunchRoute::from_json).unwrap_or(LaunchRoute { kind: LaunchRoute::STAY_IN_TRAY.to_string(), serial: None, suppressed: false }),',
    '            scan_error: obj.get("scan_error").and_then(|x| x.as_str()).filter(|s| !s.is_empty()).map(ToString::to_string),',
    '            tracking_active: obj.get("tracking_active").and_then(|x| x.as_bool()).unwrap_or(false),',
    '            has_scanned: obj.get("has_scanned").and_then(|x| x.as_bool()).unwrap_or(false),',
    '            prev_device_count: obj.get("prev_device_count").and_then(|x| x.as_u64()).unwrap_or(0),',
    '            pending_effects: obj.get("pending_effects").and_then(|x| x.as_u64()).unwrap_or(0),',
    '        })',
    '    }',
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
    'public struct AmirrorDeviceBatteryInfo: Codable, Sendable, Equatable {',
    ...doc.snapshot_slices.devices.battery_fields.map((f) => `    public let ${toCamel(f.name)}: ${mapSchemaType(f.type, 'swift')}`),
    '    private enum CodingKeys: String, CodingKey {',
    ...doc.snapshot_slices.devices.battery_fields.map((f) => `        case ${toCamel(f.name)} = "${f.name}"`),
    '    }',
    '    public init(',
    ...doc.snapshot_slices.devices.battery_fields.map((f, i, a) => `        ${toCamel(f.name)}: ${mapSchemaType(f.type, 'swift')}${i + 1 < a.length ? ',' : ''}`),
    '    ) {',
    ...doc.snapshot_slices.devices.battery_fields.map((f) => `        self.${toCamel(f.name)} = ${toCamel(f.name)}`),
    '    }',
    '}',
    '',
    'public struct AmirrorDeviceSnapshotRow: Codable, Sendable, Equatable {',
    ...doc.snapshot_slices.devices.row_fields.map((f) => `    public let ${toCamel(f.name)}: ${mapSchemaType(f.type, 'swift')}`),
    '    private enum CodingKeys: String, CodingKey {',
    ...doc.snapshot_slices.devices.row_fields.map((f) => `        case ${toCamel(f.name)} = "${f.name}"`),
    '    }',
    '    public init(',
    ...doc.snapshot_slices.devices.row_fields.map((f, i, a) => `        ${toCamel(f.name)}: ${mapSchemaType(f.type, 'swift')}${i + 1 < a.length ? ',' : ''}`),
    '    ) {',
    ...doc.snapshot_slices.devices.row_fields.map((f) => `        self.${toCamel(f.name)} = ${toCamel(f.name)}`),
    '    }',
    '}',
    '',
    'public struct AmirrorLaunchRoute: Codable, Sendable, Equatable {',
    ...doc.snapshot_slices.devices.launch_route_kinds.map((k) => `    public static let ${toCamel(k)} = "${k}"`),
    ...doc.snapshot_slices.devices.launch_route_fields.map((f) => `    public let ${toCamel(f.name)}: ${mapSchemaType(f.type, 'swift')}`),
    '    private enum CodingKeys: String, CodingKey {',
    ...doc.snapshot_slices.devices.launch_route_fields.map((f) => `        case ${toCamel(f.name)} = "${f.name}"`),
    '    }',
    '}',
    '',
    'public struct AmirrorDevicesSlice: Codable, Sendable, Equatable {',
    ...doc.snapshot_slices.devices.fields.map((f) => `    public let ${toCamel(f.name)}: ${mapSchemaType(f.type, 'swift')}`),
    '    private enum CodingKeys: String, CodingKey {',
    ...doc.snapshot_slices.devices.fields.map((f) => `        case ${toCamel(f.name)} = "${f.name}"`),
    '    }',
    '}',
    '',
    'public struct AmirrorSessionSnapshotRow: Codable, Sendable, Equatable {',
    ...doc.snapshot_slices.sessions.row_fields.map((f) => `    public let ${toCamel(f.name)}: ${mapSchemaType(f.type, 'swift')}`),
    '    private enum CodingKeys: String, CodingKey {',
    ...doc.snapshot_slices.sessions.row_fields.map((f) => `        case ${toCamel(f.name)} = "${f.name}"`),
    '    }',
    '}',
    '',
    'public struct AmirrorSessionsSlice: Codable, Sendable, Equatable {',
    ...doc.snapshot_slices.sessions.fields.map((f) => `    public let ${toCamel(f.name)}: ${mapSchemaType(f.type, 'swift')}`),
    '    private enum CodingKeys: String, CodingKey {',
    ...doc.snapshot_slices.sessions.fields.map((f) => `        case ${toCamel(f.name)} = "${f.name}"`),
    '    }',
    '}',
    '',
    'public struct AmirrorSavedWifiEndpoint: Codable, Sendable, Equatable {',
    ...doc.snapshot_slices.prefs.saved_wifi_endpoint_fields.map((f) => `    public var ${toCamel(f.name)}: ${mapSchemaType(f.type, 'swift')}`),
    '    private enum CodingKeys: String, CodingKey {',
    ...doc.snapshot_slices.prefs.saved_wifi_endpoint_fields.map((f) => `        case ${toCamel(f.name)} = "${f.name}"`),
    '    }',
    '    public init(',
    ...doc.snapshot_slices.prefs.saved_wifi_endpoint_fields.map((f, i, a) => `        ${toCamel(f.name)}: ${mapSchemaType(f.type, 'swift')}${f.type.endsWith('?') ? ' = nil' : ''}${i + 1 < a.length ? ',' : ''}`),
    '    ) {',
    ...doc.snapshot_slices.prefs.saved_wifi_endpoint_fields.map((f) => `        self.${toCamel(f.name)} = ${toCamel(f.name)}`),
    '    }',
    '}',
    '',
    'public enum AmirrorDispatchOp {',
    ...ops.map((o) => `    public static let ${toCamel(o.op)}: String = "${o.op}"`),
    '}',
    '',
    'public struct AmirrorFileTransferSnapshotRow: Codable, Sendable, Equatable {',
    ...doc.snapshot_slices.files.item_fields.map((f) => `    public let ${toCamel(f.name)}: ${mapSchemaType(f.type, 'swift')}`),
    '    private enum CodingKeys: String, CodingKey {',
    ...doc.snapshot_slices.files.item_fields.map((f) => `        case ${toCamel(f.name)} = "${f.name}"`),
    '    }',
    '}',
    '',
    'public struct AmirrorRemoteFileSnapshotRow: Codable, Sendable, Equatable {',
    ...doc.snapshot_slices.files.entry_fields.map((f) => `    public let ${toCamel(f.name)}: ${mapSchemaType(f.type, 'swift')}`),
    '    private enum CodingKeys: String, CodingKey {',
    ...doc.snapshot_slices.files.entry_fields.map((f) => `        case ${toCamel(f.name)} = "${f.name}"`),
    '    }',
    '}',
    '',
    'public struct AmirrorFilesSlice: Codable, Sendable, Equatable {',
    ...doc.snapshot_slices.files.fields.map((f) => `    public let ${toCamel(f.name)}: ${mapSchemaType(f.type, 'swift')}`),
    '    private enum CodingKeys: String, CodingKey {',
    ...doc.snapshot_slices.files.fields.map((f) => `        case ${toCamel(f.name)} = "${f.name}"`),
    '    }',
    '}',
    '',
    'public struct AmirrorLaunchableAppSnapshotRow: Codable, Sendable, Equatable {',
    ...doc.snapshot_slices.apps.row_fields.map((f) => `    public let ${toCamel(f.name)}: ${mapSchemaType(f.type, 'swift')}`),
    '    private enum CodingKeys: String, CodingKey {',
    ...doc.snapshot_slices.apps.row_fields.map((f) => `        case ${toCamel(f.name)} = "${f.name}"`),
    '    }',
    '}',
    '',
    'public struct AmirrorAppsSlice: Codable, Sendable, Equatable {',
    ...doc.snapshot_slices.apps.fields.map((f) => `    public let ${toCamel(f.name)}: ${mapSchemaType(f.type, 'swift')}`),
    '    private enum CodingKeys: String, CodingKey {',
    ...doc.snapshot_slices.apps.fields.map((f) => `        case ${toCamel(f.name)} = "${f.name}"`),
    '    }',
    '}',
    '',
    'public struct AmirrorNotifyAlertSnapshotRow: Codable, Sendable, Equatable {',
    ...doc.snapshot_slices.notify.alert_fields.map((f) => `    public let ${toCamel(f.name)}: ${mapSchemaType(f.type, 'swift')}`),
    '    private enum CodingKeys: String, CodingKey {',
    ...doc.snapshot_slices.notify.alert_fields.map((f) => `        case ${toCamel(f.name)} = "${f.name}"`),
    '    }',
    '}',
    '',
    'public struct AmirrorNotifySlice: Codable, Sendable, Equatable {',
    ...doc.snapshot_slices.notify.fields.map((f) => `    public let ${toCamel(f.name)}: ${mapSchemaType(f.type, 'swift')}`),
    '    private enum CodingKeys: String, CodingKey {',
    ...doc.snapshot_slices.notify.fields.map((f) => `        case ${toCamel(f.name)} = "${f.name}"`),
    '    }',
    '}',
    '',
    'public struct AmirrorClipboardAgentSnapshotRow: Codable, Sendable, Equatable {',
    ...doc.snapshot_slices.clipboard.agent_fields.map((f) => `    public let ${toCamel(f.name)}: ${mapSchemaType(f.type, 'swift')}`),
    '    private enum CodingKeys: String, CodingKey {',
    ...doc.snapshot_slices.clipboard.agent_fields.map((f) => `        case ${toCamel(f.name)} = "${f.name}"`),
    '    }',
    '}',
    '',
    'public struct AmirrorClipboardSlice: Codable, Sendable, Equatable {',
    ...doc.snapshot_slices.clipboard.capability_kinds.map((k) => `    public static let cap${toPascal(k)} = "${k}"`),
    ...doc.snapshot_slices.clipboard.fields.map((f) => `    public let ${toCamel(f.name)}: ${mapSchemaType(f.type, 'swift')}`),
    '    private enum CodingKeys: String, CodingKey {',
    ...doc.snapshot_slices.clipboard.fields.map((f) => `        case ${toCamel(f.name)} = "${f.name}"`),
    '    }',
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
    '#nullable enable',
    'using System;',
    'using System.Collections.Generic;',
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
    'public sealed record AmirrorDeviceBatteryInfo(',
    ...doc.snapshot_slices.devices.battery_fields.map((f, i, a) => `    [property: JsonPropertyName("${f.name}")] ${mapSchemaType(f.type, 'cs')} ${toPascal(f.name)}${i + 1 < a.length ? ',' : ''}`),
    ');',
    '',
    'public sealed record AmirrorDeviceSnapshotRow(',
    ...doc.snapshot_slices.devices.row_fields.map((f, i, a) => `    [property: JsonPropertyName("${f.name}")] ${mapSchemaType(f.type, 'cs')} ${toPascal(f.name)}${i + 1 < a.length ? ',' : ''}`),
    ');',
    '',
    'public sealed record AmirrorLaunchRoute(',
    ...doc.snapshot_slices.devices.launch_route_fields.map((f, i, a) => `    [property: JsonPropertyName("${f.name}")] ${mapSchemaType(f.type, 'cs')} ${toPascal(f.name)}${i + 1 < a.length ? ',' : ''}`),
    ') {',
    ...doc.snapshot_slices.devices.launch_route_kinds.map((k) => `    public const string ${toPascal(k)} = "${k}";`),
    '}',
    '',
    'public sealed record AmirrorDevicesSlice(',
    ...doc.snapshot_slices.devices.fields.map((f, i, a) => `    [property: JsonPropertyName("${f.name}")] ${mapSchemaType(f.type, 'cs')} ${toPascal(f.name)}${i + 1 < a.length ? ',' : ''}`),
    ');',
    '',
    'public sealed record AmirrorSessionSnapshotRow(',
    ...doc.snapshot_slices.sessions.row_fields.map((f, i, a) => `    [property: JsonPropertyName("${f.name}")] ${mapSchemaType(f.type, 'cs')} ${toPascal(f.name)}${i + 1 < a.length ? ',' : ''}`),
    ');',
    '',
    'public sealed record AmirrorSessionsSlice(',
    ...doc.snapshot_slices.sessions.fields.map((f, i, a) => `    [property: JsonPropertyName("${f.name}")] ${mapSchemaType(f.type, 'cs')} ${toPascal(f.name)}${i + 1 < a.length ? ',' : ''}`),
    ');',
    '',
    'public sealed record AmirrorSavedWifiEndpoint(',
    ...doc.snapshot_slices.prefs.saved_wifi_endpoint_fields.map((f, i, a) => `    [property: JsonPropertyName("${f.name}")] ${mapSchemaType(f.type, 'cs')} ${toPascal(f.name)}${f.type.endsWith('?') ? ' = null' : ''}${i + 1 < a.length ? ',' : ''}`),
    ');',
    '',
    'public static class AmirrorDispatchOps',
    '{',
    ...ops.map((o) => `    public const string ${toPascal(o.op)} = "${o.op}";`),
    '}',
    '',
    'public sealed record AmirrorFileTransferSnapshotRow(',
    ...doc.snapshot_slices.files.item_fields.map((f, i, a) => `    [property: JsonPropertyName("${f.name}")] ${mapSchemaType(f.type, 'cs')} ${toPascal(f.name)}${i + 1 < a.length ? ',' : ''}`),
    ');',
    '',
    'public sealed record AmirrorRemoteFileSnapshotRow(',
    ...doc.snapshot_slices.files.entry_fields.map((f, i, a) => `    [property: JsonPropertyName("${f.name}")] ${mapSchemaType(f.type, 'cs')} ${toPascal(f.name)}${i + 1 < a.length ? ',' : ''}`),
    ');',
    '',
    'public sealed record AmirrorFilesSlice(',
    ...doc.snapshot_slices.files.fields.map((f, i, a) => `    [property: JsonPropertyName("${f.name}")] ${mapSchemaType(f.type, 'cs')} ${toPascal(f.name)}${i + 1 < a.length ? ',' : ''}`),
    ');',
    '',
    'public sealed record AmirrorLaunchableAppSnapshotRow(',
    ...doc.snapshot_slices.apps.row_fields.map((f, i, a) => `    [property: JsonPropertyName("${f.name}")] ${mapSchemaType(f.type, 'cs')} ${toPascal(f.name)}${i + 1 < a.length ? ',' : ''}`),
    ');',
    '',
    'public sealed record AmirrorAppsSlice(',
    ...doc.snapshot_slices.apps.fields.map((f, i, a) => `    [property: JsonPropertyName("${f.name}")] ${mapSchemaType(f.type, 'cs')} ${toPascal(f.name)}${i + 1 < a.length ? ',' : ''}`),
    ');',
    '',
    'public sealed record AmirrorNotifyAlertSnapshotRow(',
    ...doc.snapshot_slices.notify.alert_fields.map((f, i, a) => `    [property: JsonPropertyName("${f.name}")] ${mapSchemaType(f.type, 'cs')} ${toPascal(f.name)}${i + 1 < a.length ? ',' : ''}`),
    ');',
    '',
    'public sealed record AmirrorNotifySlice(',
    ...doc.snapshot_slices.notify.fields.map((f, i, a) => `    [property: JsonPropertyName("${f.name}")] ${mapSchemaType(f.type, 'cs')} ${toPascal(f.name)}${i + 1 < a.length ? ',' : ''}`),
    ');',
    '',
    'public sealed record AmirrorClipboardAgentSnapshotRow(',
    ...doc.snapshot_slices.clipboard.agent_fields.map((f, i, a) => `    [property: JsonPropertyName("${f.name}")] ${mapSchemaType(f.type, 'cs')} ${toPascal(f.name)}${i + 1 < a.length ? ',' : ''}`),
    ');',
    '',
    'public sealed record AmirrorClipboardSlice(',
    ...doc.snapshot_slices.clipboard.fields.map((f, i, a) => `    [property: JsonPropertyName("${f.name}")] ${mapSchemaType(f.type, 'cs')} ${toPascal(f.name)}${i + 1 < a.length ? ',' : ''}`),
    ') {',
    ...doc.snapshot_slices.clipboard.capability_kinds.map((k) => `    public const string Cap${toPascal(k)} = "${k}";`),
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
    '#include <optional>',
    '#include <string>',
    '#include <vector>',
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
    'struct DeviceBatteryInfo {',
    ...doc.snapshot_slices.devices.battery_fields.map((f) => `    ${mapSchemaType(f.type, 'cpp')} ${f.name}${f.type === 'bool' ? ' = false' : ''};`),
    '};',
    '',
    'struct DeviceSnapshotRow {',
    ...doc.snapshot_slices.devices.row_fields.map((f) => `    ${mapSchemaType(f.type, 'cpp')} ${f.name}${f.type === 'bool' ? ' = false' : ''};`),
    '};',
    '',
    'struct LaunchRoute {',
    ...doc.snapshot_slices.devices.launch_route_kinds.map((k) => `    static constexpr const char* k${toPascal(k)} = "${k}";`),
    ...doc.snapshot_slices.devices.launch_route_fields.map((f) => `    ${mapSchemaType(f.type, 'cpp')} ${f.name}${f.type === 'bool' ? ' = false' : ''};`),
    '};',
    '',
    'struct DevicesSlice {',
    ...doc.snapshot_slices.devices.fields.map((f) => `    ${mapSchemaType(f.type, 'cpp')} ${f.name}${f.type === 'bool' ? ' = false' : (f.type === 'u64' ? ' = 0' : '')};`),
    '};',
    '',
    'struct SessionSnapshotRow {',
    ...doc.snapshot_slices.sessions.row_fields.map((f) => `    ${mapSchemaType(f.type, 'cpp')} ${f.name}${f.type === 'bool' ? ' = false' : (f.type === 'u64' || f.type === 'u32' ? ' = 0' : '')};`),
    '};',
    '',
    'struct SessionsSlice {',
    ...doc.snapshot_slices.sessions.fields.map((f) => `    ${mapSchemaType(f.type, 'cpp')} ${f.name}${f.type === 'bool' ? ' = false' : ''};`),
    '};',
    '',
    'struct FileTransferSnapshotRow {',
    ...doc.snapshot_slices.files.item_fields.map((f) => `    ${mapSchemaType(f.type, 'cpp')} ${f.name}${f.type === 'bool' ? ' = false' : (f.type === 'u64' ? ' = 0' : '')};`),
    '};',
    '',
    'struct RemoteFileSnapshotRow {',
    ...doc.snapshot_slices.files.entry_fields.map((f) => `    ${mapSchemaType(f.type, 'cpp')} ${f.name}${f.type === 'bool' ? ' = false' : ''};`),
    '};',
    '',
    'struct FilesSlice {',
    ...doc.snapshot_slices.files.fields.map((f) => `    ${mapSchemaType(f.type, 'cpp')} ${f.name}${f.type === 'bool' ? ' = false' : ''};`),
    '};',
    '',
    'struct LaunchableAppSnapshotRow {',
    ...doc.snapshot_slices.apps.row_fields.map((f) => `    ${mapSchemaType(f.type, 'cpp')} ${f.name}${f.type === 'bool' ? ' = false' : ''};`),
    '};',
    '',
    'struct AppsSlice {',
    ...doc.snapshot_slices.apps.fields.map((f) => `    ${mapSchemaType(f.type, 'cpp')} ${f.name};`),
    '};',
    '',
    'struct NotifyAlertSnapshotRow {',
    ...doc.snapshot_slices.notify.alert_fields.map((f) => `    ${mapSchemaType(f.type, 'cpp')} ${f.name}${f.type === 'bool' ? ' = false' : (f.type === 'u64' ? ' = 0' : '')};`),
    '};',
    '',
    'struct NotifySlice {',
    ...doc.snapshot_slices.notify.fields.map((f) => `    ${mapSchemaType(f.type, 'cpp')} ${f.name}${f.type === 'bool' ? ' = false' : (f.type === 'u64' ? ' = 0' : '')};`),
    '};',
    '',
    'struct ClipboardAgentSnapshotRow {',
    ...doc.snapshot_slices.clipboard.agent_fields.map((f) => `    ${mapSchemaType(f.type, 'cpp')} ${f.name}${f.type === 'bool' ? ' = false' : (f.type === 'u64' ? ' = 0' : '')};`),
    '};',
    '',
    'struct ClipboardSlice {',
    ...doc.snapshot_slices.clipboard.capability_kinds.map((k) => `    static constexpr const char* kCap${toPascal(k)} = "${k}";`),
    ...doc.snapshot_slices.clipboard.fields.map((f) => `    ${mapSchemaType(f.type, 'cpp')} ${f.name}${f.type === 'bool' ? ' = false' : ''};`),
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
