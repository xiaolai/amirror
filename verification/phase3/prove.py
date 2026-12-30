#!/usr/bin/env python3
"""Prove verification/phase3 Rattle/AnTT contracts on Linux x86-64 (`vectors.json < 35 KB`)."""
from __future__ import annotations

import argparse
from datetime import datetime, timezone
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import platform
import re
import shlex
import shutil
import subprocess
import sys
import tarfile
import tempfile
from typing import Any

PINNED_RATTLE = "3237c1496bb7566637d2bacf51c67d8c984d4e56"
CRATE = "amirror_p3"
TARGET_ID = "amirror_p3"
VECTOR_BUDGET_BYTES = 35_000
ESCAPE_RE = re.compile(
    r"(^|[^A-Za-z0-9_])(admit|admitted|sorry|axiom|postulate|unproved|unchecked|assume|partial|unsafe|extern|proved)([^A-Za-z0-9_]|$)",
    re.IGNORECASE,
)

HERE = Path(__file__).resolve().parent

NEGATIVE_CONTROLS = [
    {"id": "nc01_handoff_allow_dual_session", "invariant": "AMIRROR_P3_SINGLE_OWNER", "fn": "handoff_active_sessions", "old": "    if (1 <= next_owner) & (next_owner <= 3) {\n        1", "new": "    if (1 <= next_owner) & (next_owner <= 3) {\n        2", "title": "Active session count exceeds 1 during handoff"},
    {"id": "nc02_handoff_drop_helper_on_fail", "invariant": "AMIRROR_P3_ROLLBACK_KEEPS_HELPER", "fn": "handoff_next_owner", "old": "        } else if event == 4 {\n            if helper_live == 1 { 1 } else { 0 }", "new": "        } else if event == 4 {\n            0", "title": "ADB failure drops live Helper session instead of rolling back"},
    {"id": "nc03_handoff_skip_mod_reset_on_swap", "invariant": "AMIRROR_P3_SWAP_RESETS_MODS", "fn": "handoff_reset_mods", "old": "    } else if (prev_owner == 3) & (event == 3) {\n        1", "new": "    } else if (prev_owner == 3) & (event == 3) {\n        0", "title": "Atomic handoff swap skips modifier key reset"},
    {"id": "nc04_cast_trust_allow_hijack", "invariant": "AMIRROR_P3_CAST_TRUST_BIND", "fn": "cast_trust_check", "old": "    } else if other_owns_target == 1 {\n        2", "new": "    } else if other_owns_target == 1 {\n        0", "title": "CastTrustStore allows hijacking another device target"},
    {"id": "nc05_cast_frame_relax_ams_cap", "invariant": "AMIRROR_P3_AMS_CAP_65536", "fn": "cast_frame_classify", "old": "        if payload_len <= 65536 { 1 } else { 0 }", "new": "        if payload_len <= 131072 { 1 } else { 0 }", "title": "AMS status packet cap relaxed past 65536"},
    {"id": "nc06_cast_ctrl_allow_h264", "invariant": "AMIRROR_P3_JPEG_CONTROL_LOCK", "fn": "cast_control_allowed", "old": "    if (transport_mode == 2) & (hmac_ok == 1) & (tls_pinned == 1) & (controls_active == 1) & (screen_locked == 0) {", "new": "    if (transport_mode >= 1) & (hmac_ok == 1) & (tls_pinned == 1) & (controls_active == 1) & (screen_locked == 0) {", "title": "Helper Cast allows control injection in H.264 view-only mode"},
    {"id": "nc07_cast_ctrl_skip_lock_guard", "invariant": "AMIRROR_P3_CAST_LOCK_GUARD", "fn": "cast_control_allowed", "old": "& (screen_locked == 0)", "new": "& (screen_locked <= 1)", "title": "Helper Cast permits control injection while screen locked"},
    {"id": "nc08_clip_off_reads_pasteboard", "invariant": "AMIRROR_P3_SYNC_OFF_NO_READ", "fn": "clip_privacy_allow_read", "old": "    } else if sync_mode == 1 {\n        if is_image == 0 { 1 } else { 0 }\n    } else if sync_mode == 2 {\n        1\n    } else {\n        0", "new": "    } else if sync_mode == 1 {\n        if is_image == 0 { 1 } else { 0 }\n    } else if sync_mode == 2 {\n        1\n    } else {\n        1", "title": "Sync Off reads host pasteboard"},
    {"id": "nc09_clip_sensitive_leaks", "invariant": "AMIRROR_P3_IS_SENSITIVE_BLOCK", "fn": "clip_privacy_allow_read", "old": "    if (is_screen_locked != 0) | (is_concealed != 0) | (is_sensitive != 0) | (sensitive_source != 0) {", "new": "    if (is_screen_locked != 0) | (is_concealed != 0) | (sensitive_source != 0) {", "title": "IS_SENSITIVE clipboard flag bypassed"},
    {"id": "nc10_clip_api37_returns_neg1", "invariant": "AMIRROR_P3_API37_DEFAULT_DEV_0", "fn": "clip_api37_device_id", "old": "    if is_api37_plus != 0 {\n        0", "new": "    if is_api37_plus != 0 {\n        1", "title": "API 37 device ID deviates from DEFAULT_DEVICE_ID=0"},
    {"id": "nc11_clip_trust_skip_sha", "invariant": "AMIRROR_P3_PROVIDER_SHA_77", "fn": "clip_provider_trust_check", "old": "& (sha_ok == 1) ", "new": "", "title": "AndroidProviderTrust skips APK SHA-256 verification"},
    {"id": "nc12_file_allow_symlink_escape", "invariant": "AMIRROR_P3_NO_SYMLINK_ESCAPE", "fn": "file_path_contained", "old": "& (is_symlink == 0) ", "new": "", "title": "File path containment permits symlinks"},
    {"id": "nc13_file_allow_collision_overwrite", "invariant": "AMIRROR_P3_NO_OVERWRITE", "fn": "file_commit_allowed", "old": "& (dest_collision == 0) ", "new": "", "title": "File commit overwrites colliding destination"},
    {"id": "nc14_notify_poll_past_15s", "invariant": "AMIRROR_P3_LEASE_15S", "fn": "notify_should_poll", "old": "& (lease_age_secs < 15)", "new": "& (lease_age_secs < 30)", "title": "BridgeProvider polls past 15s lease"},
    {"id": "nc15_notify_reply_past_120s", "invariant": "AMIRROR_P3_REPLY_TTL_120S", "fn": "notify_reply_allowed", "old": "& (token_age_secs < 120) ", "new": "& (token_age_secs < 240) ", "title": "Notification reply accepted past 120s TTL"},
]


def sha256_file(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def check_no_escapes(rattle_dir: Path) -> dict[str, str]:
    hashes: dict[str, str] = {}
    for rel in ("BUILD.bazel", "src/main.rt", "proofs/Lib.antt"):
        p = rattle_dir / rel
        m = ESCAPE_RE.search(p.read_text(encoding="utf-8"))
        if m:
            raise RuntimeError(f"Forbidden proof escape '{m.group(2)}' in {p}")
        hashes[rel] = sha256_file(p)
    return hashes


def verify_per_function_contracts(main_rt: Path) -> tuple[int, int]:
    text = main_rt.read_text(encoding="utf-8")
    expected_min = {
        "handoff_next_owner": 10,
        "handoff_active_sessions": 4,
        "handoff_keep_helper_live": 5,
        "handoff_reset_mods": 6,
        "cast_trust_check": 6,
        "cast_frame_classify": 12,
        "cast_control_allowed": 6,
        "clip_privacy_allow_read": 9,
        "clip_arbitrate_incoming": 4,
        "clip_api37_device_id": 1,
        "clip_provider_trust_check": 6,
        "file_name_valid": 6,
        "file_path_contained": 5,
        "file_commit_allowed": 4,
        "notify_should_poll": 5,
        "notify_reply_allowed": 6,
    }
    seen_funcs = 0
    seen_clauses = 0
    for fn, min_c in expected_min.items():
        m = re.search(rf"#\[total\]\s+pub fn {fn}\s*\([^)]*\)[\s\S]*?\n\{{", text)
        if not m:
            raise RuntimeError(f"Missing #[total] function {fn} in main.rt")
        clauses = re.findall(r"^\s*ensures\s+\{.*\}", m.group(0), re.MULTILINE)
        if len(clauses) < min_c:
            raise RuntimeError(f"Proof coverage regression in {fn}: {len(clauses)} < {min_c}")
        seen_funcs += 1
        seen_clauses += len(clauses)
    return seen_funcs, seen_clauses


def bazel_prove(rattle_root: Path, src_dir: Path, crate: str, *, output_base: Path | None = None) -> tuple[bool, str, Path | None]:
    pkg = Path(tempfile.mkdtemp(dir=rattle_root, prefix=f"legion_{crate}_"))
    try:
        (pkg / "src").mkdir()
        (pkg / "proofs").mkdir()
        shutil.copy2(src_dir / "BUILD.bazel", pkg / "BUILD.bazel")
        shutil.copy2(src_dir / "src/main.rt", pkg / "src/main.rt")
        shutil.copy2(src_dir / "proofs/Lib.antt", pkg / "proofs/Lib.antt")
        cmd = ["bazel"]
        if output_base is not None:
            cmd.append(f"--output_base={output_base}")
        cmd.extend(["build", "--jobs=4", f"//{pkg.name}:{crate}"])
        proc = subprocess.run(cmd, cwd=rattle_root, capture_output=True, text=True, timeout=300)
        out = (proc.stdout or "") + "\n" + (proc.stderr or "")
        if proc.returncode != 0:
            return False, out, None
        built = rattle_root / "bazel-bin" / pkg.name / crate
        if not built.is_file() and output_base is not None:
            bdir = subprocess.check_output(["bazel", f"--output_base={output_base}", "info", "bazel-bin"], cwd=rattle_root, text=True).strip()
            built = Path(bdir) / pkg.name / crate
        if not built.is_file():
            return False, f"missing binary {built}\n{out}", None
        dst = Path(tempfile.mkdtemp(prefix=f"bin_{crate}_")) / crate
        shutil.copy2(built, dst)
        dst.chmod(0o755)
        return True, out, dst
    finally:
        shutil.rmtree(pkg, ignore_errors=True)


def run_negative_controls(rattle_root: Path, src_dir: Path, crate: str, output_base: Path | None = None) -> list[dict[str, Any]]:
    orig_rt = (src_dir / "src/main.rt").read_text(encoding="utf-8")
    results: list[dict[str, Any]] = []
    for nc in NEGATIVE_CONTROLS:
        if orig_rt.count(nc["old"]) != 1:
            raise RuntimeError(f"Negative control {nc['id']}: expected 1 match (found {orig_rt.count(nc['old'])})")
        mut_rt = orig_rt.replace(nc["old"], nc["new"], 1)
        with tempfile.TemporaryDirectory(prefix=f"neg_{nc['id']}_") as td:
            mdir = Path(td)
            (mdir / "src").mkdir()
            (mdir / "proofs").mkdir()
            shutil.copy2(src_dir / "BUILD.bazel", mdir / "BUILD.bazel")
            shutil.copy2(src_dir / "proofs/Lib.antt", mdir / "proofs/Lib.antt")
            (mdir / "src/main.rt").write_text(mut_rt, encoding="utf-8")
            ok, out, bin_p = bazel_prove(rattle_root, mdir, crate, output_base=output_base)
            if bin_p:
                shutil.rmtree(bin_p.parent, ignore_errors=True)
            if ok:
                raise RuntimeError(f"NEGATIVE CONTROL FAILED: {nc['id']} compiled cleanly!")
            diag = ""
            fn_marker = f"`{nc['fn']}`"
            for ln in out.splitlines():
                if fn_marker in ln and ("doesn't prove" in ln or "failed" in ln.lower()):
                    diag = ln.strip()
                    break
            if not diag:
                raise RuntimeError(f"NEGATIVE CONTROL {nc['id']} failed unexpectedly:\n{out[-1200:]}")
            results.append({**nc, "caught_by_antt": True, "diagnostic": diag})
            print(f"[ANTT CAUGHT] {nc['id']} -> {diag}", flush=True)
    return results


def build_vectors(binary: Path) -> list[dict[str, Any]]:
    vectors: list[dict[str, Any]] = []
    seen: set[tuple[int, tuple[int, ...]]] = set()
    actions = {
        1: "handoff_next_owner", 2: "handoff_active_sessions", 3: "handoff_keep_helper_live",
        4: "handoff_reset_mods", 5: "cast_trust_check", 6: "cast_frame_classify",
        7: "cast_control_allowed", 8: "clip_privacy_allow_read", 9: "clip_arbitrate_incoming",
        10: "clip_api37_device_id", 11: "clip_provider_trust_check", 12: "file_name_valid",
        13: "file_path_contained", 14: "file_commit_allowed", 15: "notify_should_poll",
        16: "notify_reply_allowed",
    }

    def add(tag: int, inputs: list[int]) -> None:
        key = (tag, tuple(inputs))
        if key not in seen:
            seen.add(key)
            vectors.append({"id": f"am3-{len(vectors)+1:04d}", "tag": tag, "action": actions[tag], "inputs": inputs})

    spec = importlib.util.spec_from_file_location("amirror_p3_oracle", HERE / "oracle.py")
    assert spec and spec.loader
    oracle_mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(oracle_mod)
    for _, tag, inp, _ in oracle_mod.SCENARIOS:
        add(tag, list(inp))

    # Compact high-value sweeps (strictly < 35 KB total vectors.json)
    for owner in (0, 1, 2, 3):
        for ev in (0, 1, 2, 3, 4, 5, 6, 7):
            add(1, [owner, 1, 1, ev])
            add(3, [owner, ev])
            add(4, [owner, ev])
    for mode in (0, 1, 2):
        for h in (0, 1):
            for lock in (0, 1):
                add(7, [mode, h, 1, 1, lock])
    for sm in (0, 1, 2, 3):
        for img in (0, 1):
            add(8, [sm, 0, 0, 0, 0, img])
    for s in (0, 1):
        for u in (0, 1):
            for sh in (0, 1):
                add(11, [s, u, sh, 1, 1])
    for age in (0, 14, 15, 60):
        add(15, [1, 0, 1, age])
    for age in (0, 119, 120):
        for sz in (0, 1, 4096, 4097):
            add(16, [1, 1, age, sz])

    payload = "\n".join(f"{v['tag']} " + " ".join(str(x) for x in v["inputs"]) for v in vectors) + "\n"
    proc = subprocess.run([str(binary)], input=payload, capture_output=True, text=True, check=True, timeout=60)
    outs = [int(ln.strip()) for ln in proc.stdout.splitlines() if ln.strip()]
    if len(outs) != len(vectors):
        raise RuntimeError(f"Output count mismatch: {len(outs)} vs {len(vectors)}")
    for v, out in zip(vectors, outs):
        v["expected"] = out
    return vectors


def resolve_remote_prover_ssh() -> str:
    env_target = os.environ.get("AMIRROR_PROVER_SSH", "").strip()
    if env_target:
        return env_target
    legion_root = Path(os.environ.get("LEGION13_ROOT", str(Path.home() / "Legion-13")))
    cfg_path = legion_root / "projects.json"
    if not cfg_path.is_file():
        raise RuntimeError("Missing AMIRROR_PROVER_SSH and Legion-13 projects.json")
    data = json.loads(cfg_path.read_text(encoding="utf-8"))
    target = (data.get("remote_hosts") or {}).get("linux_avx2", "")
    if not target:
        raise RuntimeError("remote_hosts.linux_avx2 missing from projects.json")
    return target


def run_remote(out_dir: Path, rattle_root_remote: str) -> int:
    ssh_target = resolve_remote_prover_ssh()
    mk = subprocess.run(["ssh", "-o", "BatchMode=yes", ssh_target, "mktemp -d /tmp/amirror_p3_XXXXXX"], capture_output=True, text=True, check=True, timeout=30)
    remote_dir = mk.stdout.strip()
    if not remote_dir.startswith("/tmp/amirror_p3_"):
        raise RuntimeError(f"Unexpected remote temp dir: {remote_dir}")
    try:
        with tempfile.NamedTemporaryFile(suffix=".tar.gz", delete=False) as tf:
            tar_path = Path(tf.name)
        try:
            with tarfile.open(tar_path, "w:gz") as tar:
                for rel in ("prove.py", "oracle.py", "rattle/amirror_p3/BUILD.bazel", "rattle/amirror_p3/proofs/Lib.antt", "rattle/amirror_p3/src/main.rt"):
                    tar.add(HERE / rel, arcname=rel)
            with tar_path.open("rb") as f:
                subprocess.run(["ssh", "-o", "BatchMode=yes", ssh_target, f"tar -xzf - -C {shlex.quote(remote_dir)}"], stdin=f, check=True, timeout=60)
        finally:
            tar_path.unlink(missing_ok=True)
        remote_cmd = f"python3 {shlex.quote(remote_dir + '/prove.py')} --rattle-root {shlex.quote(rattle_root_remote)} --out-dir {shlex.quote(remote_dir + '/out')}"
        proc = subprocess.run(["ssh", "-o", "BatchMode=yes", ssh_target, remote_cmd], capture_output=True, text=True, timeout=600)
        if proc.stdout:
            print(proc.stdout, end="", flush=True)
        if proc.stderr:
            print(proc.stderr, end="", file=sys.stderr, flush=True)
        if proc.returncode != 0:
            return proc.returncode
        out_dir.mkdir(parents=True, exist_ok=True)
        pull = subprocess.run(["ssh", "-o", "BatchMode=yes", ssh_target, f"tar -czf - -C {shlex.quote(remote_dir + '/out')} ."], capture_output=True, check=True, timeout=60)
        with tempfile.NamedTemporaryFile(suffix=".tar.gz", delete=False) as tf:
            tf.write(pull.stdout)
            pull_tar = Path(tf.name)
        try:
            with tarfile.open(pull_tar, "r:gz") as tar:
                tar.extractall(out_dir, filter="data")
        finally:
            pull_tar.unlink(missing_ok=True)
        return 0
    finally:
        subprocess.run(["ssh", "-o", "BatchMode=yes", ssh_target, f"rm -rf {shlex.quote(remote_dir)}"], capture_output=True, timeout=30)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--rattle-root", type=Path, default=None)
    parser.add_argument("--out-dir", type=Path, default=HERE)
    parser.add_argument("--output-base", type=Path, default=None)
    parser.add_argument("--remote", action="store_true")
    parser.add_argument("--remote-rattle-root", type=str, default="/home/joker/.local/opt/rattle-dev/upstream/rattle")
    args = parser.parse_args()

    if args.remote or (args.rattle_root is None and platform.system() != "Linux"):
        return run_remote(args.out_dir, args.remote_rattle_root)
    if args.rattle_root is None:
        args.rattle_root = Path.home() / ".local/opt/rattle-dev/upstream/rattle"

    src_dir = HERE / "rattle" / CRATE
    hashes = check_no_escapes(src_dir)
    total_funcs, total_clauses = verify_per_function_contracts(src_dir / "src/main.rt")

    sys_name = platform.system()
    mach = platform.machine()
    if sys_name != "Linux" or mach not in ("x86_64", "amd64"):
        raise RuntimeError(f"Unsupported prover platform {sys_name}-{mach}; expected Linux-x86_64")
    rattle_rev = subprocess.check_output(["git", "-C", str(args.rattle_root), "rev-parse", "HEAD"], text=True, timeout=15).strip()
    if rattle_rev != PINNED_RATTLE:
        raise RuntimeError(f"Rattle revision mismatch: got {rattle_rev}, expected {PINNED_RATTLE}")
    dirty = subprocess.check_output(["git", "-C", str(args.rattle_root), "status", "--porcelain", "--untracked-files=no"], text=True, timeout=15).strip()
    if dirty:
        raise RuntimeError(f"Rattle checkout dirty:\n{dirty}")
    prover_host = f"{sys_name.lower()}-{mach}"
    oracle_sha = sha256_file(HERE / "oracle.py")

    ok, out, binary = bazel_prove(args.rattle_root, src_dir, CRATE, output_base=args.output_base)
    if not ok or binary is None:
        print(out, flush=True)
        raise RuntimeError("Rattle proof/build FAILED")
    try:
        bin_sha = sha256_file(binary)
        oracle_proc = subprocess.run(["python3", str(HERE / "oracle.py"), "--binary", str(binary), "--json"], capture_output=True, text=True, check=True, timeout=60)
        oracle_rep = json.loads(oracle_proc.stdout)
        if not oracle_rep["ok"]:
            raise RuntimeError(f"Oracle failed before freeze: {oracle_rep}")
        oracle_completed_at = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")

        nc_results = run_negative_controls(args.rattle_root, src_dir, CRATE, output_base=args.output_base)
        vectors = build_vectors(binary)

        args.out_dir.mkdir(parents=True, exist_ok=True)
        vec_bytes = (json.dumps({"target": TARGET_ID, "vectors": vectors}, separators=(",", ":")) + "\n").encode("utf-8")
        if len(vec_bytes) >= VECTOR_BUDGET_BYTES:
            raise RuntimeError(f"vectors.json exceeded {VECTOR_BUDGET_BYTES}B budget ({len(vec_bytes)} bytes)")
        (args.out_dir / "vectors.json").write_bytes(vec_bytes)
        vec_sha = hashlib.sha256(vec_bytes).hexdigest()
        (args.out_dir / "vectors.json.sha256").write_text(f"{vec_sha}  vectors.json\n", encoding="utf-8")
        vectors_frozen_at = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")

        now_iso = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        target = {
            "target": TARGET_ID, "crate": CRATE, "rattle": rattle_rev,
            "total_functions": total_funcs, "ensures_clauses": total_clauses,
            "zero_proof_escapes": True, "oracle_passed": True,
            "oracle_sha256": oracle_sha, "oracle_completed_at": oracle_completed_at,
            "vectors_frozen_at": vectors_frozen_at,
            "oracle_scenarios_total": oracle_rep["scenarios_total"],
            "oracle_scenarios_passed": oracle_rep["scenarios_passed"],
            "oracle_traces_total": oracle_rep["distinguishing_traces"],
            "oracle_traces_passed": oracle_rep["distinguishing_traces_passed"],
            "binary_sha256": bin_sha, "vectors_sha256": vec_sha,
            "vector_count": len(vectors), "vector_bytes": len(vec_bytes), "inputs": hashes,
            "negative_controls": nc_results,
        }
        receipt = {
            "target": TARGET_ID, "crate": CRATE, "rattle": rattle_rev,
            "proved_at": now_iso, "prover_host": prover_host,
            "binary_sha256": bin_sha, "vectors_sha256": vec_sha,
            "oracle_sha256": oracle_sha, "oracle_completed_at": oracle_completed_at,
            "vectors_frozen_at": vectors_frozen_at,
            "total_functions": total_funcs, "ensures_clauses": total_clauses,
            "proof_escapes": 0, "oracle_passed": True,
            "oracle_scenarios_total": oracle_rep["scenarios_total"],
            "oracle_scenarios_passed": oracle_rep["scenarios_passed"],
            "oracle_traces_total": oracle_rep["distinguishing_traces"],
            "oracle_traces_passed": oracle_rep["distinguishing_traces_passed"],
            "vector_count": len(vectors), "vector_bytes": len(vec_bytes),
            "negative_controls_total": len(nc_results),
            "negative_controls_caught": sum(1 for r in nc_results if r["caught_by_antt"]),
            "inputs": hashes,
        }
        (args.out_dir / "target.json").write_text(json.dumps(target, indent=2) + "\n", encoding="utf-8")
        (args.out_dir / "proof_receipt.json").write_text(json.dumps(receipt, indent=2) + "\n", encoding="utf-8")
        atlas_dir = args.out_dir / "atlas"
        atlas_dir.mkdir(exist_ok=True)
        (atlas_dir / "loop_map.md").write_text(
            f"# aMirror v2 Phase 3 Proof Summary ({TARGET_ID})\n\n"
            f"- Functions proved: **{total_funcs}** (`{total_clauses}` ensures clauses, **0** escapes)\n"
            f"- Oracle scenarios passed BEFORE freeze: **{oracle_rep['scenarios_passed']}/{oracle_rep['scenarios_total']}** (`{oracle_rep['distinguishing_traces_passed']}/{oracle_rep['distinguishing_traces']}` distinguishing traces)\n"
            f"- AnTT negative controls caught: **{len(nc_results)}/{len(nc_results)}**\n"
            f"- Canonical vectors frozen: **{len(vectors)}** ({len(vec_bytes)} bytes < {VECTOR_BUDGET_BYTES}B, `{vec_sha[:16]}...`)\n",
            encoding="utf-8",
        )
        print(
            f"OK proved {TARGET_ID}: {total_funcs} fns, {total_clauses} ensures, 0 escapes, "
            f"{oracle_rep['scenarios_passed']}/{oracle_rep['scenarios_total']} oracle scenarios, "
            f"{oracle_rep['distinguishing_traces_passed']}/{oracle_rep['distinguishing_traces']} traces, "
            f"{len(vectors)} vectors ({len(vec_bytes)}B), {len(nc_results)}/{len(nc_results)} negative controls caught",
            flush=True,
        )
        return 0
    finally:
        shutil.rmtree(binary.parent, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main())
