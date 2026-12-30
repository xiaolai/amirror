#!/usr/bin/env python3
"""Stage 2/3 real-implementation differential replay & live mutation runner for `amirror_p2`.

Enforces INV_REAL_TARGET_REPLAY:
  - Always declares `replay_target: "REAL_IMPL"` (never mocks or falls back to oracle.py!).
  - Reconciles `vectors.json.sha256`, `proof_receipt.json`, `target.json`, and input SHAs
    before replaying every canonical vector against the real Rust `amirror-p2-replay` binary.
  - Exits nonzero (2) when the real binary is missing (fail-closed).
  - With `--mutate` (or `--run-mutants`), mutates disposable `/tmp` copies of
    `core/crates/amirror-proto`, exits 1 on ANY mutant build failure (NEVER counts
    build failures as behavioral kills!), and asserts 100% mutant kill.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
REPO_ROOT = HERE.parents[1]
DEFAULT_BUILD_CMD = "cargo build --offline --release -p amirror-proto --bin amirror-p2-replay"
DEFAULT_BIN_REL = Path("target/release/amirror-p2-replay")
DEFAULT_BIN_CANDIDATES = (
    REPO_ROOT / "target" / "release" / "amirror-p2-replay",
    REPO_ROOT / "target" / "debug" / "amirror-p2-replay",
)


def hex64(val: object) -> bool:
    return isinstance(val, str) and len(val) == 64 and all(c in "0123456789abcdef" for c in val)


def verify_frozen_artifacts() -> tuple[Path, dict]:
    vec_path = HERE / "vectors.json"
    sha_path = HERE / "vectors.json.sha256"
    receipt_path = HERE / "proof_receipt.json"
    target_path = HERE / "target.json"

    for p in (vec_path, sha_path, receipt_path, target_path):
        if not p.is_file():
            raise RuntimeError(f"Missing frozen Stage 1 artifact: {p}")

    expected_sha = sha_path.read_text(encoding="utf-8").strip().split()[0]
    actual_sha = hashlib.sha256(vec_path.read_bytes()).hexdigest()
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

    oracle_sha = hashlib.sha256((HERE / "oracle.py").read_bytes()).hexdigest()
    if not hex64(receipt.get("oracle_sha256")) or receipt["oracle_sha256"] != oracle_sha:
        raise RuntimeError("oracle.py SHA mismatch against proof_receipt.json")
    ora_done = receipt.get("oracle_completed_at")
    vec_frozen = receipt.get("vectors_frozen_at")
    if not (isinstance(ora_done, str) and isinstance(vec_frozen, str) and ora_done <= vec_frozen):
        raise RuntimeError("Invalid oracle_completed_at <= vectors_frozen_at ordering")

    rec_inputs = receipt.get("inputs") or {}
    target_inputs = target.get("inputs") or {}
    required_inputs = {"BUILD.bazel", "src/main.rt", "proofs/Lib.antt"}
    if set(rec_inputs.keys()) != required_inputs:
        raise RuntimeError(f"Unexpected receipt inputs: {sorted(rec_inputs.keys())}")
    if target_inputs != rec_inputs:
        raise RuntimeError("target.json inputs SHA mismatch against proof_receipt.json")
    rattle_dir = HERE / "rattle" / "amirror_p2"
    for rel, rec_sha in rec_inputs.items():
        p = rattle_dir / rel
        if not p.is_file() or hashlib.sha256(p.read_bytes()).hexdigest() != rec_sha:
            raise RuntimeError(f"Receipt input SHA mismatch for {rel}")

    if len(vec_doc.get("vectors", [])) != receipt.get("vector_count"):
        raise RuntimeError("vector_count mismatch between vectors.json and proof_receipt.json")

    return vec_path, vec_doc


def ensure_real_bin(explicit: Path | None, auto_build: bool) -> Path | None:
    if explicit is not None:
        resolved = explicit.resolve()
        return resolved if resolved.is_file() else None
    env_bin = os.environ.get("AMIRROR_P2_REPLAY_BIN", "").strip()
    if env_bin:
        p = Path(env_bin).resolve()
        return p if p.is_file() else None
    if auto_build:
        proc = subprocess.run(
            ["cargo", "build", "--release", "-p", "amirror-proto", "--bin", "amirror-p2-replay"],
            cwd=REPO_ROOT,
            capture_output=True,
            text=True,
            timeout=300,
        )
        if proc.returncode != 0:
            raise RuntimeError(f"cargo build amirror-p2-replay failed:\n{proc.stderr}")
    for cand in DEFAULT_BIN_CANDIDATES:
        if cand.is_file():
            return cand
    return None


def replay_vectors(binary: Path, vec_doc: dict) -> tuple[bool, dict]:
    vectors = vec_doc["vectors"]
    payload = "\n".join(f"{v['tag']} " + " ".join(str(x) for x in v["inputs"]) for v in vectors) + "\n"
    resolved_bin = binary.resolve()
    proc = subprocess.run([str(resolved_bin)], input=payload, capture_output=True, text=True, timeout=60)
    if proc.returncode != 0:
        return False, {"error": f"replay binary exited {proc.returncode}: {proc.stderr.strip()}"}
    outs = [ln.strip() for ln in proc.stdout.splitlines() if ln.strip()]
    if len(outs) != len(vectors):
        return False, {"error": f"output count mismatch: got {len(outs)}, expected {len(vectors)}"}
    divergences = []
    for v, raw in zip(vectors, outs):
        try:
            got = int(raw)
        except ValueError:
            divergences.append({"id": v["id"], "action": v["action"], "expected": v["expected"], "got": raw})
            continue
        if got != v["expected"]:
            divergences.append({"id": v["id"], "action": v["action"], "expected": v["expected"], "got": got})
    return len(divergences) == 0, {"total": len(vectors), "divergences": divergences}


def run_mutants(vec_doc: dict, build_cmd: str, bin_rel_path: str) -> tuple[int, int, list[dict]]:
    mutants = json.loads((HERE / "mutations.json").read_text(encoding="utf-8"))
    if not mutants:
        raise RuntimeError("mutations.json is empty")
    killed = 0
    results = []
    with tempfile.TemporaryDirectory(prefix="amirror_p2_mut_") as td:
        troot = Path(td)
        tmp_target = troot / "target"
        mut_env = dict(os.environ)
        mut_env["CARGO_TARGET_DIR"] = str(tmp_target)
        proto_src = REPO_ROOT / "core" / "crates" / "amirror-proto"
        proto_dst = troot / "core" / "crates" / "amirror-proto"
        proto_dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copytree(proto_src, proto_dst)
        (troot / "Cargo.toml").write_text(
            '[workspace]\nresolver = "2"\nmembers = ["core/crates/amirror-proto"]\n\n'
            '[workspace.package]\nversion = "2.0.0-alpha.0"\nedition = "2021"\nlicense = "ISC"\npublish = false\n',
            encoding="utf-8",
        )
        for m in mutants:
            target = (troot / m["planned_file"]).resolve()
            if not target.is_relative_to(troot.resolve()) or not target.is_file():
                raise RuntimeError(f"Mutant {m['id']}: missing target file {m['planned_file']}")
            orig = target.read_text(encoding="utf-8")
            if orig.count(m["old"]) != 1:
                raise RuntimeError(
                    f"Mutant {m['id']}: expected 1 match for snippet in {m['planned_file']} "
                    f"(found {orig.count(m['old'])})"
                )
            target.write_text(orig.replace(m["old"], m["new"], 1), encoding="utf-8")
            try:
                bproc = subprocess.run(build_cmd, shell=True, cwd=troot, env=mut_env, capture_output=True, text=True, timeout=300)
                if bproc.returncode != 0:
                    raise RuntimeError(
                        f"MUTANT_BUILD_FAILURE: mutant {m['id']} failed to build (exit {bproc.returncode}); "
                        f"build failures do NOT count as behavioral kills.\n{bproc.stderr.strip()}"
                    )
                ok, data = replay_vectors(troot / bin_rel_path, vec_doc)
                if "divergences" not in data:
                    raise RuntimeError(f"Mutant {m['id']} replay errored: {data}")
                was_killed = not ok and bool(data.get("divergences"))
                if was_killed:
                    killed += 1
                results.append({"id": m["id"], "killed": was_killed, "divergences": len(data.get("divergences", []))})
            finally:
                target.write_text(orig, encoding="utf-8")
    return killed, len(mutants), results


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--bin", type=Path, default=None, help="Path to real Rust amirror-p2-replay binary")
    parser.add_argument("--no-build", action="store_true", help="Do not invoke cargo build automatically")
    parser.add_argument("--check-artifacts-only", action="store_true", help="Verify Stage 1 frozen hashes without running replay")
    parser.add_argument("--mutate", "--run-mutants", dest="run_mutants", action="store_true", help="Stage 3 live mutant kill")
    parser.add_argument("--mutant-build-cmd", type=str, default=DEFAULT_BUILD_CMD)
    parser.add_argument("--mutant-bin-rel", type=str, default=str(DEFAULT_BIN_REL))
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()

    try:
        _, vec_doc = verify_frozen_artifacts()
        if args.check_artifacts_only:
            rep = {
                "target": "amirror_p2",
                "artifacts_ok": True,
                "vector_count": len(vec_doc["vectors"]),
                "replay_target": "REAL_IMPL",
            }
            print(json.dumps(rep, indent=2) if args.json else f"artifacts OK: {rep['vector_count']} frozen vectors verified")
            return 0

        real_bin = ensure_real_bin(args.bin, auto_build=not args.no_build)
        if real_bin is None:
            rep = {
                "target": "amirror_p2",
                "replay_target": "REAL_IMPL",
                "ok": False,
                "error": "REAL_IMPL_NOT_BUILT: Stage 2 Rust amirror-p2-replay binary missing; refusing mock replay.",
            }
            if args.json:
                print(json.dumps(rep, indent=2))
            else:
                print(f"FAIL-CLOSED: {rep['error']}", file=sys.stderr)
            return 2

        receipt = json.loads((HERE / "proof_receipt.json").read_text(encoding="utf-8"))
        model_sha = receipt.get("binary_sha256")
        real_sha = hashlib.sha256(real_bin.read_bytes()).hexdigest()
        if isinstance(model_sha, str) and real_sha == model_sha:
            raise RuntimeError(
                "MODEL_BINARY_REJECTED: refusing to certify Stage 1 model binary as REAL_IMPL"
            )

        ok, data = replay_vectors(real_bin, vec_doc)
        rep = {
            "target": "amirror_p2",
            "replay_target": "REAL_IMPL",
            "binary": str(real_bin),
            "replay": data,
            "replay_ok": ok,
            "ok": ok,
        }

        if args.run_mutants:
            if not ok:
                rep["ok"] = False
                rep["error"] = "baseline replay failed; refusing to score mutants"
            else:
                killed, total, m_results = run_mutants(vec_doc, args.mutant_build_cmd, args.mutant_bin_rel)
                rep["mutants_killed"] = killed
                rep["mutants_total"] = total
                rep["mutants"] = m_results
                rep["ok"] = ok and (killed == total)
    except RuntimeError as exc:
        rep = {
            "target": "amirror_p2",
            "replay_target": "REAL_IMPL",
            "ok": False,
            "error": str(exc),
        }
        if args.json:
            print(json.dumps(rep, indent=2))
        else:
            print(f"ERROR: {exc}", file=sys.stderr)
        return 1

    if args.json:
        print(json.dumps(rep, indent=2))
    else:
        if "total" in data:
            print(f"replay (REAL_IMPL): {data['total'] - len(data['divergences'])}/{data['total']} matched (0 divergence={ok})")
        else:
            print(f"replay (REAL_IMPL): ERROR {data.get('error')}")
        if "mutants_total" in rep:
            print(f"mutants: {rep['mutants_killed']}/{rep['mutants_total']} killed")
            for m in rep.get("mutants", []):
                if not m["killed"]:
                    print(f"  SURVIVED: {m['id']}")
    return 0 if rep["ok"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
