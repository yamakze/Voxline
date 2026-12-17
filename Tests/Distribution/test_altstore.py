import json
import plistlib
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path


class AltStoreSource(unittest.TestCase):
    def test_permissions_and_version_history(self):
        root = Path(__file__).resolve().parents[2]
        with tempfile.TemporaryDirectory() as temp:
            output = Path(temp) / "source.json"
            notes = Path(temp) / "notes"
            notes.write_text("Test release")
            for version in ("1.0.0", "1.1.0", "1.1.0"):
                ipa = Path(temp) / f"Voxline-iOS-{version}.ipa"
                info = dict(CFBundleIdentifier="dev.voxline.ios", CFBundleShortVersionString=version,
                            CFBundleVersion="123", MinimumOSVersion="18.0", NSLocalNetworkUsageDescription=version)
                with zipfile.ZipFile(ipa, "w") as archive:
                    archive.writestr("Payload/Voxline.app/Info.plist", plistlib.dumps(info))
                subprocess.run([sys.executable, root / "Scripts/update-altstore-source.py", f"v{version}", ipa,
                                "--output", output, "--notes", notes, "--date", "2026-12-01"], check=True)
            app = json.loads(output.read_text())["apps"][0]
            self.assertEqual(app["appPermissions"]["privacy"], {"NSLocalNetworkUsageDescription": "1.1.0"})
            self.assertEqual([v["version"] for v in app["versions"]], ["1.1.0", "1.0.0"])
            self.assertTrue(all("appPermissions" not in v for v in app["versions"]))


if __name__ == "__main__":
    unittest.main()
