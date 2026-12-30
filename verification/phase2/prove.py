#!/usr/bin/env python3
"""Prove verification/phase2 Rattle/AnTT contracts on Linux x86-64,
execute AnTT negative controls across all 4 contracts, run independent
oracle.py --binary BEFORE freezing vectors (INV_ORACLE_BEFORE_FREEZE),
and emit vectors.json, vectors.json.sha256, target.json, proof_receipt.json,
and atlas/loop_map.md.

Usage:
  On Linux x86-64 directly:
    python3 prove.py --rattle-root <path> --out-dir <path>
  From macOS (dispatches via SSH using $AMIRROR_PROVER_SSH or Legion-13 projects.json):
    python3 prove.py --remote
"""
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
CRATE = "amirror_p2"
TARGET_ID = "amirror_p2"
ESCAPE_RE = re.compile(
    r"(^|[^A-Za-z0-9_])(admit|admitted|sorry|axiom|postulate|unproved|unchecked|assume|partial|unsafe|extern|proved)([^A-Za-z0-9_]|$)",
    re.IGNORECASE,
)

HERE = Path(__file__).resolve().parent

NEGATIVE_CONTROLS = [
    {
        "id": "nc01_msg_drop_clipboard_cap",
        "invariant": "AMIRROR_P2_CLIPBOARD_CAP_262130",
        "fn": "scrcpy_device_msg_status",
        "old": "        } else if 262130 < len_field {\n            4",
        "new": "        } else if 1048576 < len_field {\n            4",
        "title": "Clipboard message length cap relaxed past 262130 bytes",
    },
    {
        "id": "nc02_msg_drop_unknown_type_fail_closed",
        "invariant": "AMIRROR_P2_UNKNOWN_TYPE_TEARDOWN",
        "fn": "scrcpy_device_msg_status",
        "old": "    } else {\n        5\n    }",
        "new": "    } else {\n        0\n    }",
        "title": "Unknown scrcpy device message type stops failing closed",
    },
    {
        "id": "nc03_msg_action_skip_teardown",
        "invariant": "AMIRROR_P2_ACTION_TEARDOWN",
        "fn": "scrcpy_device_msg_action",
        "old": "    } else {\n        2\n    }",
        "new": "    } else {\n        0\n    }",
        "title": "INVALID_LENGTH / UNKNOWN_TYPE waits instead of tearing down",
    },
    {
        "id": "nc04_kb_cache_late_probe_override",
        "invariant": "AMIRROR_P2_UHID_CACHE_STICKY",
        "fn": "kb_next_cached_uhid",
        "old": "    } else if cached_uhid == 2 {\n        2",
        "new": "    } else if cached_uhid == 2 {\n        1",
        "title": "Sticky UNSUPPORTED UHID cache downgraded to SUPPORTED",
    },
    {
        "id": "nc05_kb_cmd_key_increments_held",
        "invariant": "AMIRROR_P2_CMD_KEY_SYNTH_UP",
        "fn": "kb_next_held_keys",
        "old": "        if cmd_held != 0 {\n            held_keys",
        "new": "        if cmd_held != 0 {\n            if held_keys < 4294967295 { held_keys + 1 } else { held_keys }",
        "title": "Cmd+key grows held_keys instead of synthetic immediate key-up",
    },
    {
        "id": "nc06_kb_disconnect_skip_release_all",
        "invariant": "AMIRROR_P2_DISCONNECT_RELEASE_ALL",
        "fn": "kb_release_all",
        "old": "    if (event == 2) | (event == 3) | (event == 9) | (event == 10) | (event == 11) {\n        1",
        "new": "    if (event == 2) | (event == 3) | (event == 10) | (event == 11) {\n        1",
        "title": "DISCONNECT skips release_all",
    },
    {
        "id": "nc07_kb_uhid_reconnect_storm",
        "invariant": "AMIRROR_P2_SINGLE_UHID_RECONNECT",
        "fn": "kb_schedule_uhid_reconnect",
        "old": "    if ((event == 2) | (event == 3)) & (mode == 0) & (cached_uhid != 2) {",
        "new": "    if ((event == 2) | (event == 3)) & (mode == 0) {",
        "title": "UHID error schedules reconnect even when already cached UNSUPPORTED",
    },
    {
        "id": "nc08_backoff_uncapped_16",
        "invariant": "AMIRROR_P2_BACKOFF_CAP_15",
        "fn": "reconnect_backoff_secs",
        "old": "    } else {\n        15\n    }",
        "new": "    } else {\n        16\n    }",
        "title": "Exponential backoff exceeds 15s cap",
    },
    {
        "id": "nc09_uhid_fallback_penalizes_attempts",
        "invariant": "AMIRROR_P2_UHID_NO_BACKOFF_PENALTY",
        "fn": "reconnect_next_attempts",
        "old": "    } else if event == 0 {\n        if attempts < 4294967295 {",
        "new": "    } else if (event == 0) | (event == 2) {\n        if attempts < 4294967295 {",
        "title": "UHID fallback retry increments backoff failure counter",
    },
    {
        "id": "nc10_reconnect_ignore_600s_deadline",
        "invariant": "AMIRROR_P2_DEADLINE_600S",
        "fn": "reconnect_decision",
        "old": "    } else if 600 <= elapsed_secs {\n        0",
        "new": "    } else if 900 <= elapsed_secs {\n        0",
        "title": "Reconnect loop runs past 600s deadline",
    },
    {
        "id": "nc11_vui_hardcode_bt601_for_1080p",
        "invariant": "AMIRROR_P2_VUI_720P_BT709",
        "fn": "vui_color_tag",
        "old": "    } else if 720 <= height {\n        1",
        "new": "    } else if 720 <= height {\n        0",
        "title": "Unspecified 720p/1080p VUI hardcoded to BT.601 instead of BT.709",
    },
    {
        "id": "nc12_vhdr_drop_4mb_guard",
        "invariant": "AMIRROR_P2_VIDEO_PKT_4MB_CAP",
        "fn": "scrcpy_video_hdr_classify",
        "old": "    } else if (pkt_size == 0) | (4000000 < pkt_size) {\n        4",
        "new": "    } else if (pkt_size == 0) | (8000000 < pkt_size) {\n        4",
        "title": "scrcpy 12B video packet header drops 4_000_000-byte guard",
    },
    {
        "id": "nc13_mp4_box_skip_size_lt_8_check",
        "invariant": "AMIRROR_P2_MP4_BOX_HEADER_CHECK",
        "fn": "mp4_box_parse_status",
        "old": "    } else if size32 < 8 {\n        2",
        "new": "    } else if size32 < 4 {\n        2",
        "title": "MP4 box parser accepts size < 8 header length",
    },
    {
        "id": "nc14_mp4_partial_without_ftyp",
        "invariant": "AMIRROR_P2_MP4_PARTIAL_REQUIRES_FTYP",
        "fn": "mp4_classify_recording",
        "old": "    } else if (has_ftyp == 1) & (has_moov == 1) & (0 < complete_fragments) {\n        2",
        "new": "    } else if (has_moov == 1) & (0 < complete_fragments) {\n        2",
        "title": "Truncated MP4 missing ftyp falsely classified PARTIAL_RECOVERABLE",
    },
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
        "scrcpy_device_msg_status": 14,
        "scrcpy_device_msg_consumed": 14,
        "scrcpy_device_msg_action": 7,
        "kb_next_mode": 7,
        "kb_next_cached_uhid": 8,
        "kb_next_cmd_held": 14,
        "kb_next_held_keys": 14,
        "kb_release_all": 9,
        "kb_schedule_uhid_reconnect": 8,
        "kb_key_emit": 13,
        "reconnect_backoff_secs": 6,
        "reconnect_next_attempts": 5,
        "reconnect_decision": 7,
        "vui_color_tag": 19,
        "scrcpy_video_hdr_classify": 8,
        "first_frame_watchdog": 7,
        "mp4_box_parse_status": 10,
        "mp4_box_consumed": 10,
        "mp4_box_header_len": 10,
        "mp4_classify_recording": 12,
    }
    seen_funcs = 0
    seen_clauses = 0
    for fn, min_c in expected_min.items():
        m = re.search(rf"#\[total\]\s+pub fn {fn}\s*\([^)]*\)[\s\S]*?\n\{{", text)
        if not m:
            raise RuntimeError(f"Missing #[total] function {fn} in main.rt")
        header = m.group(0)
        clauses = re.findall(r"^\s*ensures\s+\{.*\}", header, re.MULTILINE)
        distinct = {re.sub(r"\s+", " ", c).strip() for c in clauses}
        if len(distinct) < min_c:
            raise RuntimeError(f"Proof coverage regression in {fn}: {len(distinct)} distinct ensures < {min_c}")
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
            bdir = subprocess.check_output(
                ["bazel", f"--output_base={output_base}", "info", "bazel-bin"],
                cwd=rattle_root, text=True,
            ).strip()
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
            raise RuntimeError(f"Negative control {nc['id']}: expected 1 match for snippet (found {orig_rt.count(nc['old'])})")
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
                if fn_marker in ln and ("has goals that its tactic doesn't prove" in ln or "doesn't prove" in ln or "failed" in ln.lower()):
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
        1: "scrcpy_device_msg_status",
        2: "scrcpy_device_msg_consumed",
        3: "scrcpy_device_msg_action",
        4: "kb_next_mode",
        5: "kb_next_cached_uhid",
        6: "kb_next_cmd_held",
        7: "kb_next_held_keys",
        8: "kb_release_all",
        9: "kb_schedule_uhid_reconnect",
        10: "kb_key_emit",
        11: "reconnect_backoff_secs",
        12: "reconnect_next_attempts",
        13: "reconnect_decision",
        14: "vui_color_tag",
        15: "scrcpy_video_hdr_classify",
        16: "first_frame_watchdog",
        17: "mp4_box_parse_status",
        18: "mp4_box_consumed",
        19: "mp4_box_header_len",
        20: "mp4_classify_recording",
    }

    def add(tag: int, inputs: list[int]) -> None:
        key = (tag, tuple(inputs))
        if key not in seen:
            seen.add(key)
            vectors.append({"id": f"am2-{len(vectors)+1:04d}", "tag": tag, "action": actions[tag], "inputs": inputs})

    # Seed from all oracle scenarios first
    spec = importlib.util.spec_from_file_location("amirror_p2_oracle", HERE / "oracle.py")
    assert spec and spec.loader
    oracle_mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(oracle_mod)
    for _, tag, inp, _ in oracle_mod.SCENARIOS:
        add(tag, list(inp))

    # Exhaustive sweeps on compact critical domains
    for ev in range(13):
        add(8, [ev])
        for cmd in (0, 1):
            add(6, [cmd, ev])
            add(10, [cmd, ev])
        for cached in (0, 1, 2, 3):
            add(5, [cached, ev])
            for mode in (0, 1):
                add(4, [mode, cached, ev])
                add(9, [mode, cached, ev])
    for mc in (0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 255):
        for h in (480, 719, 720, 1080):
            for fr in (0, 1):
                add(14, [mc, h, fr])
    for fl in (0, 1):
        for ftyp in (0, 1):
            for moov in (0, 1):
                for mdat in (0, 1):
                    for frags in (0, 1):
                        for err in (0, 1):
                            add(20, [fl, ftyp, moov, mdat, frags, err])
    for att in (0, 1, 2, 3, 4, 5, 10):
        add(11, [att])
        for ev in (0, 1, 2, 3):
            add(12, [att, ev])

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
    mk = subprocess.run(
        ["ssh", "-o", "BatchMode=yes", ssh_target, "mktemp -d /tmp/amirror_p2_XXXXXX"],
        capture_output=True, text=True, check=True, timeout=30,
    )
    remote_dir = mk.stdout.strip()
    if not remote_dir.startswith("/tmp/amirror_p2_"):
        raise RuntimeError(f"Unexpected remote temp dir: {remote_dir}")
    try:
        with tempfile.NamedTemporaryFile(suffix=".tar.gz", delete=False) as tf:
            tar_path = Path(tf.name)
        try:
            with tarfile.open(tar_path, "w:gz") as tar:
                for rel in ("prove.py", "oracle.py", "rattle/amirror_p2/BUILD.bazel", "rattle/amirror_p2/proofs/Lib.antt", "rattle/amirror_p2/src/main.rt"):
                    tar.add(HERE / rel, arcname=rel)
            with tar_path.open("rb") as f:
                subprocess.run(
                    ["ssh", "-o", "BatchMode=yes", ssh_target, f"tar -xzf - -C {shlex.quote(remote_dir)}"],
                    stdin=f, check=True, timeout=60,
                )
        finally:
            tar_path.unlink(missing_ok=True)

        remote_cmd = (
            f"python3 {shlex.quote(remote_dir + '/prove.py')} "
            f"--rattle-root {shlex.quote(rattle_root_remote)} "
            f"--out-dir {shlex.quote(remote_dir + '/out')}"
        )
        proc = subprocess.run(
            ["ssh", "-o", "BatchMode=yes", ssh_target, remote_cmd],
            capture_output=True, text=True, timeout=600,
        )
        if proc.stdout:
            print(proc.stdout, end="", flush=True)
        if proc.stderr:
            print(proc.stderr, end="", file=sys.stderr, flush=True)
        if proc.returncode != 0:
            return proc.returncode

        out_dir.mkdir(parents=True, exist_ok=True)
        pull = subprocess.run(
            ["ssh", "-o", "BatchMode=yes", ssh_target, f"tar -czf - -C {shlex.quote(remote_dir + '/out')} ."],
            capture_output=True, check=True, timeout=60,
        )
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
        subprocess.run(
            ["ssh", "-o", "BatchMode=yes", ssh_target, f"rm -rf {shlex.quote(remote_dir)}"],
            capture_output=True, timeout=30,
        )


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
        raise RuntimeError(f"Unsupported prover platform {sys_name}-{mach}; expected Linux-x86_64 (use --remote)")
    rattle_rev = subprocess.check_output(["git", "-C", str(args.rattle_root), "rev-parse", "HEAD"], text=True, timeout=15).strip()
    if rattle_rev != PINNED_RATTLE:
        raise RuntimeError(f"Rattle revision mismatch at {args.rattle_root}: got {rattle_rev}, expected {PINNED_RATTLE}")
    dirty = subprocess.check_output(["git", "-C", str(args.rattle_root), "status", "--porcelain", "--untracked-files=no"], text=True, timeout=15).strip()
    if dirty:
        raise RuntimeError(f"Rattle prover checkout at {args.rattle_root} has uncommitted tracked modifications:\n{dirty}")
    prover_host = f"{sys_name.lower()}-{mach}"
    oracle_sha = sha256_file(HERE / "oracle.py")

    ok, out, binary = bazel_prove(args.rattle_root, src_dir, CRATE, output_base=args.output_base)
    if not ok or binary is None:
        print(out, flush=True)
        raise RuntimeError("Rattle proof/build FAILED")
    try:
        bin_sha = sha256_file(binary)
        oracle_proc = subprocess.run(
            ["python3", str(HERE / "oracle.py"), "--binary", str(binary), "--json"],
            capture_output=True, text=True, check=True, timeout=60,
        )
        oracle_rep = json.loads(oracle_proc.stdout)
        if not oracle_rep["ok"]:
            raise RuntimeError(f"Oracle failed before freeze: {oracle_rep}")
        oracle_completed_at = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")

        nc_results = run_negative_controls(args.rattle_root, src_dir, CRATE, output_base=args.output_base)
        vectors = build_vectors(binary)

        args.out_dir.mkdir(parents=True, exist_ok=True)
        vec_path = args.out_dir / "vectors.json"
        vec_bytes = (json.dumps({"target": TARGET_ID, "vectors": vectors}, separators=(",", ":")) + "\n").encode("utf-8")
        vec_path.write_bytes(vec_bytes)
        vec_sha = hashlib.sha256(vec_bytes).hexdigest()
        (args.out_dir / "vectors.json.sha256").write_text(f"{vec_sha}  vectors.json\n", encoding="utf-8")
        vectors_frozen_at = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")

        now_iso = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        target = {
            "target": TARGET_ID, "crate": CRATE, "rattle": rattle_rev,
            "total_functions": total_funcs, "ensures_clauses": total_clauses,
            "zero_proof_escapes": True, "oracle_passed": True,
            "oracle_sha256": oracle_sha,
            "oracle_completed_at": oracle_completed_at,
            "vectors_frozen_at": vectors_frozen_at,
            "oracle_scenarios_total": oracle_rep["scenarios_total"],
            "oracle_scenarios_passed": oracle_rep["scenarios_passed"],
            "oracle_traces_total": oracle_rep["distinguishing_traces"],
            "oracle_traces_passed": oracle_rep["distinguishing_traces_passed"],
            "binary_sha256": bin_sha, "vectors_sha256": vec_sha,
            "vector_count": len(vectors), "inputs": hashes,
            "negative_controls": nc_results,
        }
        receipt = {
            "target": TARGET_ID, "crate": CRATE, "rattle": rattle_rev,
            "proved_at": now_iso, "prover_host": prover_host,
            "binary_sha256": bin_sha, "vectors_sha256": vec_sha,
            "oracle_sha256": oracle_sha,
            "oracle_completed_at": oracle_completed_at,
            "vectors_frozen_at": vectors_frozen_at,
            "total_functions": total_funcs, "ensures_clauses": total_clauses,
            "proof_escapes": 0, "oracle_passed": True,
            "oracle_scenarios_total": oracle_rep["scenarios_total"],
            "oracle_scenarios_passed": oracle_rep["scenarios_passed"],
            "oracle_traces_total": oracle_rep["distinguishing_traces"],
            "oracle_traces_passed": oracle_rep["distinguishing_traces_passed"],
            "vector_count": len(vectors),
            "negative_controls_total": len(nc_results),
            "negative_controls_caught": sum(1 for r in nc_results if r["caught_by_antt"]),
            "inputs": hashes,
        }
        (args.out_dir / "target.json").write_text(json.dumps(target, indent=2) + "\n", encoding="utf-8")
        (args.out_dir / "proof_receipt.json").write_text(json.dumps(receipt, indent=2) + "\n", encoding="utf-8")

        atlas_dir = args.out_dir / "atlas"
        atlas_dir.mkdir(exist_ok=True)
        (atlas_dir / "loop_map.md").write_text(
            f"# aMirror v2 Phase 2 Proof Summary ({TARGET_ID})\n\n"
            f"- Functions proved: **{total_funcs}** (`{total_clauses}` ensures clauses, **0** escapes)\n"
            f"- Oracle scenarios passed BEFORE freeze: **{oracle_rep['scenarios_passed']}/{oracle_rep['scenarios_total']}** (`{oracle_rep['distinguishing_traces_passed']}/{oracle_rep['distinguishing_traces']}` distinguishing traces)\n"
            f"- AnTT negative controls caught: **{len(nc_results)}/{len(nc_results)}**\n"
            f"- Canonical vectors frozen: **{len(vectors)}** (`{vec_sha[:16]}...`)\n",
            encoding="utf-8",
        )
        print(
            f"OK proved {TARGET_ID}: {total_funcs} fns, {total_clauses} ensures, 0 escapes, "
            f"{oracle_rep['scenarios_passed']}/{oracle_rep['scenarios_total']} oracle scenarios, "
            f"{oracle_rep['distinguishing_traces_passed']}/{oracle_rep['distinguishing_traces']} traces, "
            f"{len(vectors)} vectors, {len(nc_results)}/{len(nc_results)} negative controls caught",
            flush=True,
        )
        return 0
    finally:
        shutil.rmtree(binary.parent, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main())
