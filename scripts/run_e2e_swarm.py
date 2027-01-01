#!/usr/bin/env python3
"""QuotaBar 3-shard E2E swarm orchestrator powered by Volcengine ds-1214.

Runs 3 parallel `opencode run --standalone --auto --archived -m agent-plan/deepseek-v4.1-flash-1214`
workers (with isolated temp working dirs to avoid git/Google Drive contention). Each worker runs
`QuotaBar --run-e2e --shard <k> --out-dir <out>/shard<k>`, inspects `manifest.json` assertions,
and produces a short audit verdict. If a worker subprocess fails, falls back to local shard
execution plus `arkcli +chat --model deepseek-v4.1-flash-1214` audit.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import json
import os
import shutil
import subprocess
import sys
import time
from pathlib import Path

MODEL_OPENCODE = "agent-plan/deepseek-v4.1-flash-1214"
MODEL_ARKCLI = "deepseek-v4.1-flash-1214"


def resolve_app_binary(proj_dir: Path, explicit_bin: str | None) -> Path:
    if explicit_bin:
        return Path(explicit_bin).resolve()
    candidates = [
        Path("/tmp/quotabar-release/QuotaBar.app/Contents/MacOS/QuotaBar"),
        Path("/Applications/QuotaBar.app/Contents/MacOS/QuotaBar"),
    ]
    for c in candidates:
        if c.is_file() and os.access(c, os.X_OK):
            return c
    raise FileNotFoundError("QuotaBar binary not found; run ./scripts/bundle_app.sh first.")


def build_env() -> dict[str, str]:
    env = os.environ.copy()
    home = env.get("HOME", "")
    extra = [f"{home}/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
    existing = env.get("PATH", "")
    env["PATH"] = ":".join(extra + ([existing] if existing else []))
    return env


def run_shard_worker(shard: int, app_bin: Path, out_dir: Path, env: dict[str, str], use_direct: bool) -> dict:
    shard_out = out_dir / f"shard{shard}"
    if shard_out.exists():
        shutil.rmtree(shard_out)
    shard_out.mkdir(parents=True, exist_ok=True)

    worker_cwd = out_dir / f"worker_{shard}"
    worker_cwd.mkdir(parents=True, exist_ok=True)

    manifest_path = shard_out / "manifest.json"
    started = time.time()
    driver = "ds-1214-opencode"
    worker_report = ""

    if not use_direct and shutil.which("opencode", path=env["PATH"]):
        prompt = (
            f"You are QuotaBar E2E Swarm Worker #{shard} (Volcengine ds-1214). "
            f"Run this exact shell command to execute shard {shard} in-process E2E tests and capture Retina PNGs "
            f"(ZERO physical mouse hijacking):\n"
            f"  \"{app_bin}\" --run-e2e --shard {shard} --out-dir \"{shard_out}\"\n"
            f"Then read \"{manifest_path}\" and reply concisely with JSON summarizing shard, total, passed, failed, "
            f"and any frame label where assertionsPassed or contrastOk is false. Do not modify any source files."
        )
        try:
            proc = subprocess.run(
                [
                    "opencode", "run", "--standalone", "--auto", "--archived",
                    "-m", MODEL_OPENCODE,
                    prompt,
                ],
                cwd=str(worker_cwd),
                env=env,
                capture_output=True,
                text=True,
                timeout=240,
            )
            worker_report = (proc.stdout or "").strip()[-1200:]
            if proc.returncode != 0 or not manifest_path.is_file():
                driver = "local-fallback+arkcli-ds-1214"
        except Exception as exc:
            worker_report = f"opencode worker exception: {exc}"
            driver = "local-fallback+arkcli-ds-1214"
    else:
        driver = "local-direct+arkcli-ds-1214"

    # Guarantee deterministic manifest execution even if LLM wrapper skipped or timed out.
    if not manifest_path.is_file():
        subprocess.run(
            [str(app_bin), "--run-e2e", "--shard", str(shard), "--out-dir", str(shard_out)],
            env=env,
            check=False,
            capture_output=True,
            text=True,
            timeout=180,
        )

    if not manifest_path.is_file():
        return {
            "shard": shard,
            "driver": driver,
            "ok": False,
            "durationSec": round(time.time() - started, 2),
            "error": "manifest.json missing",
            "workerReport": worker_report,
        }

    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))

    # Verify every referenced PNG actually exists and is non-trivial.
    missing_pngs = []
    for frame in manifest.get("frames", []):
        fp = shard_out / frame["file"]
        if not fp.is_file() or fp.stat().st_size < 5000:
            missing_pngs.append(frame["file"])

    # Verify every motion case has valid H.264 MP4, contact-sheet filmstrip PNG, and JSON telemetry.
    motion_cases = manifest.get("motionCases", [])
    missing_motion = []
    motion_failed = []
    max_brand_drift_px = 0
    max_overlap_pt = 0.0
    for mc in motion_cases:
        if not mc.get("passed", False):
            motion_failed.append(mc.get("id", "?"))
        max_brand_drift_px = max(max_brand_drift_px, int(mc.get("maxBrandDriftPx", 0)))
        max_overlap_pt = max(max_overlap_pt, float(mc.get("maxOverlapPt", 0.0)))
        for key, min_sz in (("videoFile", 5000), ("filmstripFile", 10000), ("jsonFile", 100)):
            rel = mc.get(key, "")
            fp = shard_out / rel
            if not rel or not fp.is_file() or fp.stat().st_size < min_sz:
                missing_motion.append(f"{mc.get('id', '?')}:{key}")

    # If fallback driver was used and arkcli is present, ask ds-1214 to audit the manifest.
    if "arkcli" in driver and shutil.which("arkcli", path=env["PATH"]):
        audit_prompt = (
            f"Audit QuotaBar E2E shard {shard} manifest JSON strictly and reply in one concise JSON line "
            f"with keys ok, anomalies: {json.dumps(manifest, ensure_ascii=False)}"
        )
        try:
            ark_env = env.copy()
            for k in ("HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy"):
                ark_env.pop(k, None)
            ark_env["ARKCLI_NO_UPDATE_NOTIFIER"] = "1"
            ark_env["ARKCLI_NO_TUI"] = "1"
            ap = subprocess.run(
                ["arkcli", "+chat", audit_prompt, "--model", MODEL_ARKCLI, "--no-progress"],
                env=ark_env,
                capture_output=True,
                text=True,
                timeout=45,
            )
            if ap.returncode == 0:
                worker_report = (ap.stdout or "").strip()[-800:]
        except Exception as exc:
            worker_report = f"arkcli audit warning: {exc}"

    missing_targets = manifest.get("missingTargets", [])
    motion_ok = not motion_failed and not missing_motion
    ok = manifest.get("failedCases", 1) == 0 and not missing_pngs and not missing_targets and motion_ok
    return {
        "shard": shard,
        "driver": driver,
        "ok": ok,
        "durationSec": round(time.time() - started, 2),
        "totalCases": manifest.get("totalCases", 0),
        "passedCases": manifest.get("passedCases", 0),
        "failedCases": manifest.get("failedCases", 0),
        "motionCount": len(motion_cases),
        "motionPassed": motion_ok,
        "motionFailed": motion_failed,
        "missingMotionArtifacts": missing_motion,
        "maxBrandDriftPx": max_brand_drift_px,
        "maxOverlapPt": round(max_overlap_pt, 2),
        "missingPngs": missing_pngs,
        "missingTargets": missing_targets,
        "coveredTargetsCount": len(manifest.get("coveredTargets", [])),
        "manifestPath": str(manifest_path),
        "workerReport": worker_report,
    }


def main() -> int:
    parser = argparse.ArgumentParser(description="Run QuotaBar 3-shard ds-1214 E2E swarm.")
    parser.add_argument("--out-dir", default="/tmp/quotabar-e2e", help="Output directory for PNGs and manifests")
    parser.add_argument("--app-bin", default=None, help="Path to QuotaBar executable")
    parser.add_argument("--rebuild", action="store_true", help="Rebuild QuotaBar.app before running E2E")
    parser.add_argument("--direct", action="store_true", help="Skip opencode wrapper and audit via arkcli ds-1214")
    args = parser.parse_args()

    proj_dir = Path(__file__).resolve().parent.parent
    out_dir = Path(args.out_dir).resolve()
    out_dir.mkdir(parents=True, exist_ok=True)
    env = build_env()

    if args.rebuild:
        bundle_script = proj_dir / "scripts" / "bundle_app.sh"
        subprocess.run([str(bundle_script)], cwd=str(proj_dir), env=env, check=True)

    app_bin = resolve_app_binary(proj_dir, args.app_bin)
    print(f"==> Launching 3-shard ds-1214 E2E swarm using {app_bin} -> {out_dir}")

    results = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
        futs = [pool.submit(run_shard_worker, s, app_bin, out_dir, env, args.direct) for s in (1, 2, 3)]
        for fut in concurrent.futures.as_completed(futs):
            res = fut.result()
            results.append(res)
            status = "PASS" if res["ok"] else "FAIL"
            print(
                f"  [Shard {res['shard']}] {status} "
                f"({res.get('passedCases', 0)}/{res.get('totalCases', 0)}) "
                f"driver={res['driver']} elapsed={res['durationSec']}s"
            )

    results.sort(key=lambda r: r["shard"])
    all_ok = all(r["ok"] for r in results)
    summary = {
        "model": MODEL_OPENCODE,
        "allOk": all_ok,
        "totalFrames": sum(r.get("totalCases", 0) for r in results),
        "passedFrames": sum(r.get("passedCases", 0) for r in results),
        "failedFrames": sum(r.get("failedCases", 0) for r in results),
        "motionCount": sum(r.get("motionCount", 0) for r in results),
        "motionPassed": all(r.get("motionPassed", True) for r in results),
        "missingMotionArtifacts": [a for r in results for a in r.get("missingMotionArtifacts", [])],
        "maxBrandDriftPx": max((r.get("maxBrandDriftPx", 0) for r in results), default=0),
        "maxOverlapPt": round(max((r.get("maxOverlapPt", 0.0) for r in results), default=0.0), 2),
        "missingTargets": sorted({t for r in results for t in r.get("missingTargets", [])}),
        "shards": results,
    }
    summary_path = out_dir / "summary.json"
    summary_path.write_text(json.dumps(summary, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    print(f"==> Summary written to {summary_path} (allOk={all_ok}, {summary['passedFrames']}/{summary['totalFrames']} frames)")
    return 0 if all_ok else 1


if __name__ == "__main__":
    sys.exit(main())
