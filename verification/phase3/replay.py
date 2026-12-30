#!/usr/bin/env python3
"""Stage 2/3 real-implementation differential replay & live mutation runner for `amirror_p3`.

Enforces INV_REAL_TARGET_REPLAY:
  - Always declares `replay_target: "REAL_IMPL"` (never mocks or falls back to oracle.py).
  - Resolves `--bin` via `.resolve()` and rejects the Stage 1 model binary SHA.
  - Reconciles `vectors.json.sha256`, `proof_receipt.json`, `target.json`, and input SHAs.
  - With `--mutate`, mutates disposable `/tmp` copies of the real Phase 3 Rust crates using an
    isolated `CARGO_TARGET_DIR` so workspace `target/` is never polluted, and exits 1 on ANY
    mutant build failure (including `--mutant-build-cmd false`).
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
REPO_ROOT = HERE.parents[1]
DEFAULT_BUILD_CMD = "cargo build --offline --release -p amirror-proto --bin amirror-p3-replay"
DEFAULT_BIN_REL = Path("target/release/amirror-p3-replay")
DEFAULT_BIN_CANDIDATES = (
    REPO_ROOT / "target" / "release" / "amirror-p3-replay",
    REPO_ROOT / "target" / "debug" / "amirror-p3-replay",
)


def hex64(val: object) -> bool:
    return isinstance(val, str) and len(val) == 64 and all(c in "0123456789abcdef" for c in val)


def sha256_file(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def verify_frozen_artifacts() -> tuple[Path, dict, dict]:
    vec_path = HERE / "vectors.json"
    sha_path = HERE / "vectors.json.sha256"
    receipt_path = HERE / "proof_receipt.json"
    target_path = HERE / "target.json"

    for p in (vec_path, sha_path, receipt_path, target_path):
        if not p.is_file():
            raise RuntimeError(f"Missing frozen Stage 1 artifact: {p}")

    expected_sha = sha_path.read_text(encoding="utf-8").strip().split()[0]
    actual_sha = sha256_file(vec_path)
    if actual_sha != expected_sha:
        raise RuntimeError(f"vectors.json SHA mismatch: expected {expected_sha}, got {actual_sha}")

    receipt = json.loads(receipt_path.read_text(encoding="utf-8"))
    target = json.loads(target_path.read_text(encoding="utf-8"))
    vec_doc = json.loads(vec_path.read_text(encoding="utf-8"))

    if receipt.get("vectors_sha256") != actual_sha or target.get("vectors_sha256") != actual_sha:
        raise RuntimeError("proof_receipt.json / target.json vectors_sha256 mismatch")
    if type(receipt.get("proof_escapes")) is not int or receipt["proof_escapes"] != 0:
        raise RuntimeError("proof_receipt.json fails mandatory proof_escapes == 0")
    if receipt.get("oracle_passed") is not True or target.get("oracle_passed") is not True:
        raise RuntimeError("proof_receipt.json fails mandatory oracle_passed == true")
    if target.get("zero_proof_escapes") is not True:
        raise RuntimeError("target.json fails mandatory zero_proof_escapes == true")

    oracle_sha = sha256_file(HERE / "oracle.py")
    if not hex64(receipt.get("oracle_sha256")) or receipt["oracle_sha256"] != oracle_sha:
        raise RuntimeError("oracle.py SHA mismatch against proof_receipt.json")
    ora_done = receipt.get("oracle_completed_at")
    vec_frozen = receipt.get("vectors_frozen_at")
    if not (isinstance(ora_done, str) and isinstance(vec_frozen, str) and ora_done <= vec_frozen):
        raise RuntimeError("Invalid oracle_completed_at <= vectors_frozen_at ordering")

    rec_inputs = receipt.get("inputs") or {}
    target_inputs = target.get("inputs") or {}
    required_inputs = {"BUILD.bazel", "src/main.rt", "proofs/Lib.antt"}
    if set(rec_inputs.keys()) != required_inputs or target_inputs != rec_inputs:
        raise RuntimeError("Receipt/target input manifest mismatch")
    rattle_dir = HERE / "rattle" / "amirror_p3"
    for rel, rec_sha in rec_inputs.items():
        p = rattle_dir / rel
        if not p.is_file() or sha256_file(p) != rec_sha:
            raise RuntimeError(f"Receipt input SHA mismatch for {rel}")

    if len(vec_doc.get("vectors", [])) != receipt.get("vector_count"):
        raise RuntimeError("vector_count mismatch between vectors.json and proof_receipt.json")

    return vec_path, vec_doc, receipt


def ensure_real_bin(explicit: Path | None, auto_build: bool, receipt: dict) -> Path | None:
    model_sha = receipt.get("binary_sha256", "")
    cand: Path | None = None
    if explicit is not None:
        resolved = explicit.resolve()
        cand = resolved if resolved.is_file() else None
    else:
        env_bin = os.environ.get("AMIRROR_P3_REPLAY_BIN", "").strip()
        if env_bin:
            p = Path(env_bin).resolve()
            cand = p if p.is_file() else None
        else:
            if auto_build:
                proc = subprocess.run(
                    ["cargo", "build", "--release", "-p", "amirror-proto", "--bin", "amirror-p3-replay"],
                    cwd=REPO_ROOT,
                    capture_output=True,
                    text=True,
                    timeout=300,
                )
                if proc.returncode != 0:
                    raise RuntimeError(f"cargo build amirror-p3-replay failed:\n{proc.stderr}")
            cargo_target = os.environ.get("CARGO_TARGET_DIR", "").strip()
            candidates: tuple[Path, ...]
            if cargo_target:
                ct_raw = Path(cargo_target)
                ct = (ct_raw if ct_raw.is_absolute() else REPO_ROOT / ct_raw).resolve()
                candidates = (ct / "release" / "amirror-p3-replay", ct / "debug" / "amirror-p3-replay")
            else:
                candidates = DEFAULT_BIN_CANDIDATES
            for c in candidates:
                if c.is_file():
                    cand = c.resolve()
                    break
    if cand is not None and hex64(model_sha) and sha256_file(cand) == model_sha:
        raise RuntimeError(
            f"REJECTED INV_REAL_TARGET_REPLAY: binary {cand} matches Stage 1 Rattle model SHA ({model_sha[:16]}...)"
        )
    return cand


def replay_vectors(binary: Path, vec_doc: dict) -> tuple[bool, dict]:
    vectors = vec_doc["vectors"]
    payload = "\n".join(f"{v['tag']} " + " ".join(str(x) for x in v["inputs"]) for v in vectors) + "\n"
    proc = subprocess.run([str(binary)], input=payload, capture_output=True, text=True, timeout=60)
    if proc.returncode != 0:
        return False, {"error": f"binary exited {proc.returncode}: {proc.stderr.strip()}"}
    outs = [int(ln.strip()) for ln in proc.stdout.splitlines() if ln.strip()]
    if len(outs) != len(vectors):
        return False, {"error": f"output count mismatch: {len(outs)} vs {len(vectors)}"}
    mismatches = []
    for v, got in zip(vectors, outs):
        if got != v["expected"]:
            mismatches.append({"id": v["id"], "tag": v["tag"], "expected": v["expected"], "got": got})
    return len(mismatches) == 0, {
        "replay_target": "REAL_IMPL",
        "binary": str(binary),
        "binary_sha256": sha256_file(binary),
        "vectors_total": len(vectors),
        "vectors_passed": len(vectors) - len(mismatches),
        "divergences": len(mismatches),
        "sample_mismatches": mismatches[:10],
    }


def run_mutants(vec_doc: dict, mutant_build_cmd: str) -> tuple[bool, dict]:
    mut_path = HERE / "mutations.json"
    mut_doc = json.loads(mut_path.read_text(encoding="utf-8"))
    mutants = mut_doc["mutants"]
    results = []
    build_failures = []
    surviving = []

    with tempfile.TemporaryDirectory(prefix="amirror_p3_mut_") as td:
        work_root = Path(td)
        isolated_target = work_root / "cargo-target"
        copy_repo = work_root / "repo"
        copy_repo.mkdir()
        for rel in ("Cargo.toml", "Cargo.lock", "core-rt", "core"):
            src = REPO_ROOT / rel
            if src.is_dir():
                shutil.copytree(src, copy_repo / rel, ignore=shutil.ignore_patterns("target"))
            elif src.is_file():
                shutil.copy2(src, copy_repo / rel)

        env = os.environ.copy()
        env["CARGO_TARGET_DIR"] = str(isolated_target)
        # Seed isolated cargo target dir cleanly without writing into REPO_ROOT/target.
        build_argv = shlex.split(mutant_build_cmd)

        # Verify unmodified copied source builds and passes replay with the exact same command
        # before crediting any mutant divergence (prevents stale --no-build/--bin baselines).
        base_build = subprocess.run(build_argv, cwd=copy_repo, env=env, capture_output=True, text=True, timeout=300)
        base_bin = isolated_target / "release" / "amirror-p3-replay"
        if base_build.returncode != 0 or not base_bin.is_file():
            return False, {
                "mutants_total": len(mutants),
                "mutants_killed": 0,
                "mutants_survived": [],
                "build_failures": [{"id": "_baseline", "error": f"unmodified build failed: {base_build.stderr[-300:]}"}],
                "isolated_cargo_target": True,
                "results": [],
            }
        base_ok, base_rep = replay_vectors(base_bin, vec_doc)
        if not base_ok:
            return False, {
                "mutants_total": len(mutants),
                "mutants_killed": 0,
                "mutants_survived": [],
                "build_failures": [{"id": "_baseline", "error": f"unmodified baseline replay failed: {base_rep}"}],
                "isolated_cargo_target": True,
                "results": [],
            }

        for m in mutants:
            target_file = copy_repo / m["file"]
            orig = target_file.read_text(encoding="utf-8")
            if orig.count(m["old"]) != 1:
                build_failures.append({"id": m["id"], "error": f"expected 1 match for mutation patch in {m['file']}, found {orig.count(m['old'])}"})
                results.append({"id": m["id"], "status": "BUILD_FAILED"})
                continue
            target_file.write_text(orig.replace(m["old"], m["new"], 1), encoding="utf-8")
            try:
                bproc = subprocess.run(build_argv, cwd=copy_repo, env=env, capture_output=True, text=True, timeout=300)
                if bproc.returncode != 0:
                    build_failures.append({"id": m["id"], "error": f"build exited {bproc.returncode}: {bproc.stderr[-300:]}"})
                    results.append({"id": m["id"], "status": "BUILD_FAILED"})
                    continue
                mut_bin = isolated_target / "release" / "amirror-p3-replay"
                if not mut_bin.is_file():
                    build_failures.append({"id": m["id"], "error": f"missing mutant binary at {mut_bin}"})
                    results.append({"id": m["id"], "status": "BUILD_FAILED"})
                    continue
                ok, rep = replay_vectors(mut_bin, vec_doc)
                if "error" in rep:
                    build_failures.append({"id": m["id"], "error": f"replay error (not a valid mutant kill): {rep['error']}"})
                    results.append({"id": m["id"], "status": "ERROR"})
                elif ok:
                    surviving.append(m["id"])
                    results.append({"id": m["id"], "status": "SURVIVED"})
                elif rep.get("divergences", 0) > 0:
                    results.append({"id": m["id"], "status": "KILLED", "divergences": rep["divergences"]})
                else:
                    build_failures.append({"id": m["id"], "error": "replay returned failure with 0 divergences"})
                    results.append({"id": m["id"], "status": "ERROR"})
            finally:
                target_file.write_text(orig, encoding="utf-8")

    all_killed = len(build_failures) == 0 and len(surviving) == 0 and len(results) == len(mutants)
    return all_killed, {
        "mutants_total": len(mutants),
        "mutants_killed": sum(1 for r in results if r["status"] == "KILLED"),
        "mutants_survived": surviving,
        "build_failures": build_failures,
        "isolated_cargo_target": True,
        "results": results,
    }


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--bin", dest="binary", type=Path, default=None)
    parser.add_argument("--no-build", action="store_true")
    parser.add_argument("--mutate", action="store_true")
    parser.add_argument("--run-mutants", dest="mutate", action="store_true")
    parser.add_argument("--mutant-build-cmd", type=str, default=DEFAULT_BUILD_CMD)
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()

    try:
        _, vec_doc, receipt = verify_frozen_artifacts()
        binary = ensure_real_bin(args.binary, auto_build=not args.no_build, receipt=receipt)
    except RuntimeError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1

    if binary is None:
        print("ERROR: real amirror-p3-replay binary missing (fail-closed INV_REAL_TARGET_REPLAY)", file=sys.stderr)
        return 2

    ok, rep = replay_vectors(binary, vec_doc)
    out = {"ok": ok, "replay": rep}
    if args.mutate:
        if not ok:
            out["ok"] = False
            out["mutation"] = {"error": "refusing --mutate when baseline replay fails"}
        else:
            m_ok, m_rep = run_mutants(vec_doc, args.mutant_build_cmd)
            out["mutation"] = m_rep
            out["ok"] = ok and m_ok

    if args.json:
        print(json.dumps(out, indent=2))
    else:
        print(
            f"replay_target=REAL_IMPL ok={out['ok']} "
            f"vectors={rep.get('vectors_passed')}/{rep.get('vectors_total')} "
            f"divergences={rep.get('divergences')}"
        )
        if "mutation" in out:
            m = out["mutation"]
            print(
                f"mutants killed={m.get('mutants_killed')}/{m.get('mutants_total')} "
                f"survived={len(m.get('mutants_survived', []))} "
                f"build_failures={len(m.get('build_failures', []))}"
            )
    return 0 if out["ok"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
