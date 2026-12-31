"""Run each suite in its own Swift Testing process and compare like-for-like medians."""
from datetime import datetime, timezone
from hashlib import sha256
import json
import os
from pathlib import Path
from statistics import median
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
SUITES = {
    "workflow": ["MEDIA", "EDITS"],
    "download": ["LIVE_URL", "LIVE_ENDPOINT", "LIVE_DOWNLOAD", "LATENCY_MS", "RATE_MIB"],
    "playback": ["MEDIA", "HEIGHT", "UI", "APPLE"],
    "video": ["MEDIA", "HEIGHT", "CODEC", "APPLE", "INTERPOLATE", "FULL", "REFERENCE", "VIDEO_MODE"],
    "speech": ["ENGINE", "MODEL", "LEVEL_SPEECH"],
}


def command(*args):
    return subprocess.check_output(args, text=True).strip()


def fingerprint(path):
    digest = sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def parameters(suite, env):
    options = {key: env[key] for key in SUITES[suite] if key in env}
    if "MEDIA" in env:
        options.pop("HEIGHT", None)
    if suite in ("video", "playback") and "MEDIA" not in env:
        length = env.get("VIDEO_SECONDS", "6") if suite == "video" else "6"
        options["pattern"] = f"ramp-stripes-moving-board-30fps-{length}s"
    if "MEDIA" in SUITES[suite]:
        options["mediaSHA256"] = fingerprint(Path(options.pop("MEDIA", "Tests/VoxlineMediaTests/Fixtures/multi-audio.mov")))
    if "REFERENCE" in options:
        options["referenceSHA256"] = fingerprint(Path(options.pop("REFERENCE")))
    if suite == "speech":
        directory = Path(env.get("SPEECH_SAMPLES", "Quality/FLEURS"))
        options["samples"] = {p.name: fingerprint(p) for p in sorted(directory.iterdir())
                              if p.suffix in (".flac", ".json", ".wav")}
    if suite == "download":
        options["mediaSHA256"] = fingerprint(Path("Tests/VoxlineMediaTests/Fixtures/multi-audio.mov"))
        options["fixtureSHA256"] = fingerprint(Path("Tests/VoxlineMediaTests/Fixtures/media_server.py"))
        for key in ("LIVE_URL", "LIVE_ENDPOINT"):
            if key in options:
                options[key + ".sha256"] = sha256(options.pop(key).encode()).hexdigest()
    return options


def report(folder, data, baseline):
    lines = ["# Voxline 基准报告", "", f"`{data['commit']}` · {data['time']} · Release · {data['runs']} 轮",
             "", f'{data["host"]["chip"]} · {data["host"]["memoryBytes"] / 2**30:g} GiB · macOS {data["host"]["system"]} · {data["host"]["xcode"]}', "",
             "首轮含进程首次使用开销。热轮取第 2 轮起的中位数。峰值内存为该组进程截至采样时的最高值。", ""]
    if baseline:
        lines += [f"比较基线 `{baseline['commit']}`，变化为本次中位数相对基线的增减。", ""]
    for name, result in data["suites"].items():
        labels = [f"{k}={v}" for k, v in result["parameters"].items() if "sha256" not in k.lower() and k not in ("samples", "revision")]
        lines += [f"## {name}", "", " · ".join(labels), ""]
        if "skipped" in result:
            lines += ["跳过，" + result["skipped"], ""]
            continue
        old = baseline.get("suites", {}).get(name)
        if baseline and (not old or data["host"] != baseline["host"] or data["runs"] != baseline["runs"] or
                         result["parameters"] != old["parameters"] or "skipped" in old):
            lines += ["基线缺失或环境、轮数、素材、参数不同，未比较。", ""]
            old = None
        lines += ["| 指标 | 首轮 | 热轮 | 总中位数 | 基线 | 变化 |", "|---|---:|---:|---:|---:|---:|"]
        for key, value in result["median"].items():
            first = result["samples"][0][key]
            before = old["median"].get(key) if old else None
            diff = (value - before) / abs(before) * 100 if before else None
            if diff is not None:
                result.setdefault("changePct", {})[key] = diff
            previous = f"{before:.4g}" if before is not None else "—"
            change = f"{diff:+.1f}%" if diff is not None else "—"
            warm = f"{result['warmMedian'][key]:.4g}" if "warmMedian" in result else "—"
            lines.append(f"| {key} | {first:.4g} | {warm} | {value:.4g} | {previous} | {change} |")
        lines.append("")
    (folder / "report.json").write_text(json.dumps(data, ensure_ascii=False, indent=2, allow_nan=False) + "\n")
    (folder / "report.md").write_text("\n".join(lines))
    print(folder / "report.md")


def main():
    os.chdir(ROOT)
    env = dict(os.environ)
    if env["CONFIGURATION"] != "release":
        sys.exit("benchmark requires CONFIGURATION=release")
    suite = env.get("SUITE", "all")
    if suite not in (*SUITES, "all"):
        sys.exit("SUITE must be all or " + ", ".join(SUITES))
    for key, default, minimum in [("RUNS", "3", 1), ("EDITS", "10", 1), ("LATENCY_MS", "5", 0), ("RATE_MIB", "0", 0)]:
        if not env.setdefault(key, default).isdecimal() or int(env[key]) < minimum:
            sys.exit(f"Expected {key} >= {minimum}")
    for key in ("APPLE", "INTERPOLATE", "UI", "LEVEL_SPEECH", "FULL", "LIVE_DOWNLOAD"):
        if env.setdefault(key, "0") not in ("0", "1"):
            sys.exit(f"Expected {key}=0 or 1")
    if "VIDEO_SECONDS" in env and ("MEDIA" in env or not env["VIDEO_SECONDS"].isdecimal() or int(env["VIDEO_SECONDS"]) < 6):
        sys.exit("VIDEO_SECONDS requires synthetic input and at least 6 seconds")
    if env.setdefault("HEIGHT", "480") not in ("480", "720", "1080"):
        sys.exit("HEIGHT must be 480, 720 or 1080")
    if env.setdefault("CODEC", "h264") not in ("h264", "hevc"):
        sys.exit("CODEC must be h264 or hevc")
    if env.setdefault("ENGINE", "whisper") not in ("whisper", "apple", "tinyasr"):
        sys.exit("ENGINE must be whisper, apple or tinyasr")
    if ("LIVE_ENDPOINT" in env or env["LIVE_DOWNLOAD"] == "1") and not env.get("LIVE_URL"):
        sys.exit("LIVE_ENDPOINT and LIVE_DOWNLOAD require LIVE_URL")
    if "REFERENCE" in env and "MEDIA" not in env:
        sys.exit("REFERENCE requires MEDIA")
    for key in ("MEDIA", "REFERENCE", "SPEECH_SAMPLES"):
        if key in env:
            env[key] = str(Path(env[key]).expanduser().resolve(strict=True))
    env["VOXLINE_MODEL_DIRECTORY"] = str(Path(env["VOXLINE_MODEL_DIRECTORY"]).expanduser().absolute())
    baseline = json.loads(Path(env["BASELINE"]).read_text()) if env.get("BASELINE") else {}
    host = {"model": command("sysctl", "-n", "hw.model"), "chip": command("sysctl", "-n", "machdep.cpu.brand_string"),
            "memoryBytes": int(command("sysctl", "-n", "hw.memsize")), "system": command("sw_vers", "-productVersion"),
            "xcode": command("xcodebuild", "-version").replace("\n", " ")}
    now = datetime.now(timezone.utc)
    commit = command("git", "rev-parse", "--short", "HEAD")
    if command("git", "status", "--porcelain"):
        commit += "-dirty"
    folder = ROOT / "tmp/benchmarks" / (now.strftime("%Y%m%dT%H%M%S.%fZ-") + commit)
    folder.mkdir(parents=True)
    data = {"commit": commit, "time": now.isoformat(), "host": host, "runs": int(env["RUNS"]), "suites": {}}
    if baseline:
        data["baseline"] = baseline["commit"]
    cmd = ["swift", "test", "-c", "release", "--no-parallel", "--filter", "VoxlineBenchmarks"]
    for name in SUITES if suite == "all" else [suite]:
        params = parameters(name, env)
        output = folder / f"{name}.json"
        print(f"--- {name} ---", flush=True)
        status = subprocess.run(cmd, env=dict(env, SUITE=name, VOXLINE_BENCH_OUTPUT=str(output))).returncode
        if status:
            sys.exit(f"{name}: benchmark failed ({status}), output directory {folder}")
        if "--skip-build" not in cmd:
            cmd.append("--skip-build")
        runs = json.loads(output.read_text())
        if len(runs) != data["runs"]:
            sys.exit(f"{name}: incomplete run")
        if name == "speech":
            params.pop("MODEL", None)
            params.update({k: runs[0]["notes"][k] for k in ("model", "revision")})
        result = data["suites"][name] = {"parameters": params}
        if any("skipped" in r["notes"] for r in runs):
            if not all("skipped" in r["notes"] for r in runs):
                sys.exit(f"{name}: model availability changed during measurement")
            result["skipped"] = runs[0]["notes"]["skipped"]
            print(result["skipped"], flush=True)
            if suite != "all" or "MODEL" in env or env["ENGINE"] != "whisper":
                report(folder, data, baseline)
                sys.exit(1)
            continue
        samples = [run["values"] for run in runs]
        if not samples[0] or any(row.keys() != samples[0].keys() for row in samples):
            sys.exit(f"{name}: missing or inconsistent metrics")
        result["samples"] = samples
        result["median"] = {k: median(row[k] for row in samples) for k in sorted(samples[0])}
        if len(samples) > 1:
            result["warmMedian"] = {k: median(row[k] for row in samples[1:]) for k in result["median"]}
    report(folder, data, baseline)


if __name__ == "__main__":
    main()
