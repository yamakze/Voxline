"""Select checks for a main-branch push. PRs and manual runs always test both platforms."""
import json
import os
import subprocess
import sys


def scope(paths):
    selected = "macos"
    for path in paths:
        if path.startswith(("Sources/Voxline/App/Platform/macOS/", "docs/", "Casks/", "README", ".agents/")) or path in {
            "AGENTS.md", "CHANGELOG.md"
        }:
            continue
        if path.startswith(("Sources/Voxline/Core/", "Sources/Voxline/Media/", "Sources/Voxline/Translation/",
                            "Sources/Voxline/WhisperKit/", "Sources/Voxline/TinyASR/", "Tests/VoxlineIOSTests/", "Tests/VoxlineAppTests/")):
            selected = "unit"
        else:
            # App, Workflow, project files, fixtures and unknown paths can affect UI behavior.
            return "all"
    return selected


def push_scope():
    sha = os.environ["GITHUB_SHA"]
    repo = os.environ["GITHUB_REPOSITORY"]
    # A tag alone is not evidence of a release run. Late tags may cost an extra check.
    runs = subprocess.run(["gh", "api", f"repos/{repo}/actions/workflows/release.yml/runs?event=push&head_sha={sha}"],
                          stdout=subprocess.PIPE)
    if runs.returncode:
        print("::warning::Could not verify release runs. Running all checks.", file=sys.stderr)
        return "all"
    for run in json.loads(runs.stdout)["workflow_runs"]:
        if run["head_sha"] == sha and (run["status"] in ("queued", "in_progress") or run["conclusion"] == "success"):
            print(f"Release checks: {run['html_url']}", file=sys.stderr)
            return "release"

    before = os.environ["BEFORE"]
    if not before.strip("0") or subprocess.run(["git", "cat-file", "-e", before]).returncode:
        print("::notice::No previous revision available. Running all checks.", file=sys.stderr)
        return "all"
    diff = subprocess.check_output(["git", "diff", "--name-only", "--no-renames", "-z", before, sha])
    return scope(os.fsdecode(diff).split("\0")[:-1])


if __name__ == "__main__":
    print(f"scope={push_scope()}")
