#!/usr/bin/env python3
"""Generate or update altstore-source.json from a versioned iOS IPA."""
import argparse
import datetime
import json
import plistlib
import re
import subprocess
import zipfile
from pathlib import Path

REPO = "yamakze/Voxline"
BRANCH = "master"
BUNDLE_ID = "dev.voxline.ios"
SOURCE_URL = f"https://raw.githubusercontent.com/{REPO}/{BRANCH}/altstore-source.json"
ICON_URL = f"https://raw.githubusercontent.com/{REPO}/{BRANCH}/iOS/Assets.xcassets/AppIcon.appiconset/AppIcon.png"


def changelog_date(root: Path, version: str) -> str:
    match = re.search(rf"^##\s+{re.escape(version)}\s+-\s+(\d{{4}}-\d{{2}}-\d{{2}})\b",
                      (root / "CHANGELOG.md").read_text(), re.MULTILINE)
    return match.group(1) if match else datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%d")


def release_notes(root: Path, version: str, notes_file: Path | None) -> str:
    if notes_file is not None:
        return notes_file.read_text().strip()
    return subprocess.check_output(
        [str(root / "Scripts" / "release-notes.sh"), version], text=True
    ).strip()


def read_ipa_metadata(ipa: Path, expected_version: str) -> tuple[str, str, dict[str, str]]:
    with zipfile.ZipFile(ipa) as archive:
        info = plistlib.loads(archive.read("Payload/Voxline.app/Info.plist"))
    if info.get("CFBundleIdentifier") != BUNDLE_ID:
        raise SystemExit(f"Unexpected IPA bundle identifier: {info.get('CFBundleIdentifier')}")
    if info.get("CFBundleShortVersionString") != expected_version:
        raise SystemExit(f"IPA version {info.get('CFBundleShortVersionString')} does not match {expected_version}")
    build_version = str(info.get("CFBundleVersion") or "").strip()
    if not build_version:
        raise SystemExit("IPA Info.plist is missing CFBundleVersion")
    min_os = str(info.get("MinimumOSVersion") or "18.0")
    privacy = {
        key: value.strip()
        for key, value in sorted(info.items())
        if key.startswith("NS") and key.endswith("UsageDescription") and isinstance(value, str) and value.strip()
    }
    return build_version, min_os, privacy


def main() -> None:
    root = Path(__file__).resolve().parents[1]
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("tag", help="Stable release tag, for example v1.4.0")
    parser.add_argument("ipa", type=Path, help="Downloaded Voxline-iOS-<version>.ipa")
    parser.add_argument("--date", help="Release date in YYYY-MM-DD format")
    parser.add_argument("--notes", type=Path, help="Optional release notes markdown file")
    parser.add_argument("--max-versions", type=int, default=10, help="Maximum version history entries to retain")
    parser.add_argument("--output", type=Path, default=root / "altstore-source.json")
    args = parser.parse_args()

    if not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", args.tag):
        parser.error("AltStore distribution uses stable version tags")
    version = args.tag[1:]
    if args.ipa.name != f"Voxline-iOS-{version}.ipa":
        parser.error("IPA filename must match the release tag")
    if args.date and not re.fullmatch(r"\d{4}-\d{2}-\d{2}", args.date):
        parser.error("--date must use YYYY-MM-DD format")

    build_version, min_os, privacy = read_ipa_metadata(args.ipa, version)
    entry = {
        "version": version,
        "buildVersion": build_version,
        "date": args.date or changelog_date(root, version),
        "localizedDescription": release_notes(root, version, args.notes),
        "downloadURL": f"https://github.com/{REPO}/releases/download/{args.tag}/{args.ipa.name}",
        "size": args.ipa.stat().st_size,
        "minOSVersion": min_os,
        "appPermissions": {
            "entitlements": [],
            "privacy": privacy,
        },
    }

    existing_versions: list[dict] = []
    if args.output.is_file():
        existing = json.loads(args.output.read_text())
        for app in existing.get("apps", []):
            if app.get("bundleIdentifier") == BUNDLE_ID:
                existing_versions = [
                    item for item in app.get("versions", [])
                    if (item.get("version"), item.get("buildVersion")) != (version, build_version)
                ]
                break

    source = {
        "name": "Voxline",
        "identifier": "dev.voxline.altstore",
        "sourceURL": SOURCE_URL,
        "subtitle": "Subtitle transcription, translation, and proofreading",
        "description": "Official AltStore & SideStore source for Voxline iOS.",
        "iconURL": ICON_URL,
        "website": f"https://github.com/{REPO}",
        "tintColor": "#0A84FF",
        "apps": [
            {
                "name": "Voxline",
                "bundleIdentifier": BUNDLE_ID,
                "developerName": "Zeno.Chen",
                "subtitle": "On-device & cloud subtitle workbench",
                "localizedDescription": (
                    "Native SwiftUI subtitle transcription, translation, and proofreading workbench "
                    "with WhisperKit, Apple Translation, OpenAI-compatible services, SRT/MP4 export, and iCloud folder sync."
                ),
                "iconURL": ICON_URL,
                "tintColor": "#0A84FF",
                "category": "utilities",
                "screenshotURLs": [],
                "versions": [entry, *existing_versions][: max(1, args.max_versions)],
            }
        ],
        "news": [],
    }

    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(source, indent=2, ensure_ascii=False) + "\n")
    print(f"Updated {args.output}: {version} ({build_version}) · {entry['size']} bytes")


if __name__ == "__main__":
    main()
