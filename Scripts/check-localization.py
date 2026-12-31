#!/usr/bin/env python3
"""Check compiler-extracted Chinese messages against each module's resources."""

import argparse
import json
from pathlib import Path
import re
import subprocess


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("extracted", nargs="+", type=Path, help="Current build's .stringsdata directories")
    parser.add_argument("--check-unused", action="store_true",
                        help="Report stale resource keys using combined macOS and iOS outputs")
    args = parser.parse_args()
    sources = Path(__file__).resolve().parent.parent / "Sources/Voxline"
    resources = {}
    for module in ("App", "Core", "Media", "TinyASR", "Translation", "WhisperKit", "Workflow"):
        for language in ("en", "zh-Hans"):
            path = sources / module / "Resources" / f"{language}.lproj/Localizable.strings"
            resources[module, language] = json.loads(subprocess.check_output(
                ["plutil", "-convert", "json", "-o", "-", str(path)], text=True))

    messages = set()
    unused = {(module, key) for (module, _), table in resources.items() for key in table} if args.check_unused else set()
    missing = set()
    source_files = set()
    for directory in args.extracted:
        if not directory.is_dir():
            parser.error(f"Extraction directory does not exist: {directory}")
        for path in directory.rglob("*.stringsdata"):
            extracted = json.loads(path.read_text())
            source = Path(extracted.get("source", ""))
            if not source.is_relative_to(sources) or not source.is_file():
                continue  # Dependencies and removed source files are outside this build contract.
            relative = source.relative_to(sources)
            module = relative.parts[0]
            if (module, "en") not in resources:
                continue
            source_files.add(source)
            for entry in extracted.get("tables", {}).get("Localizable", []):
                key = entry["key"]
                unused.discard((module, key))
                # Numeric format strings, model IDs, URLs and speed labels need no translation.
                if not re.search(r"[\u3400-\u9fff]", key):
                    continue
                messages.add((module, key))
                for language in ("en", "zh-Hans"):
                    if key not in resources[module, language] or not resources[module, language][key]:
                        missing.add((str(relative), entry["location"]["startingLine"], language, key))

    if not messages:
        parser.error("No Voxline messages extracted; build with localized string emission first")
    for source, line, language, key in sorted(missing):
        print(f"{source}:{line}: missing {language} translation: {key}")
    for module, key in sorted(unused):
        print(f"{module}: unused localization key: {key}")
    print(f"Checked {len(messages)} messages from {len(source_files)} source files; {len(missing)} missing"
          + (f", {len(unused)} unused" if args.check_unused else ""))
    return bool(missing or unused)


if __name__ == "__main__":
    raise SystemExit(main())
