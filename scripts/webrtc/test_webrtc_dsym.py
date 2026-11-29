import hashlib
import io
import json
import subprocess
import tempfile
import unittest
import zipfile
from pathlib import Path

import webrtc_dsym as d

UUID = "4C4C44F0-5555-3144-A190-21F9C2A35CDA"


def zip_bytes(entries):
    buffer = io.BytesIO()
    with zipfile.ZipFile(buffer, "w") as bundle:
        for name, data in entries.items():
            bundle.writestr(name, data)
    return buffer.getvalue()


class Fixture:
    def __init__(self, root, entries=None, revision=d.PIN["revision"]):
        self.root = Path(root)
        self.zip = zip_bytes(entries or {
            "WebRTC-ios-arm64.dSYM/Contents/Info.plist": "plist",
            "WebRTC-ios-arm64.dSYM/Contents/Resources/DWARF/WebRTC": "dwarf",
            "WebRTC-macos-x86_64_arm64.dSYM/Contents/Resources/DWARF/WebRTC": "mac",
        })
        self.pin = dict(d.PIN, sha256=hashlib.sha256(self.zip).hexdigest())
        resolved = self.root / "src" / d.PACKAGE_RESOLVED
        resolved.parent.mkdir(parents=True)
        resolved.write_text(json.dumps({"pins": [
            {"identity": "sparkle", "state": {"revision": "x"}},
            {"identity": "webrtc", "state": {"revision": revision}},
        ]}))
        framework = self.root / "products/WebRTC.framework"
        framework.mkdir(parents=True)
        (framework / "WebRTC").write_text("binary")
        self.downloads = 0
        self.env = {
            "ACTION": "install", "PLATFORM_NAME": "iphoneos", "SRCROOT": str(self.root / "src"),
            "BUILT_PRODUCTS_DIR": str(self.root / "products"),
            "DWARF_DSYM_FOLDER_PATH": str(self.root / "dsyms"),
            "TERMLLM_WEBRTC_DSYM_CACHE": str(self.root / "cache"),
        }

    def download(self, url, destination):
        self.downloads += 1
        Path(destination).write_bytes(self.zip)

    def run(self, uuids):
        def fake(args, **kwargs):
            path = args[-1]
            found = uuids.get("dsym" if "DWARF" in path else "binary", UUID)
            return subprocess.CompletedProcess(args, 0, f"UUID: {found} (arm64) {path}\n", "")
        return fake


class WebRTCDSYMTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)

    def test_embeds_matching_slice_and_caches_download(self):
        f = Fixture(self.tmp.name)
        out = d.embed(f.env, run=f.run({}), download=f.download, pin=f.pin)
        self.assertEqual(out, Path(f.env["DWARF_DSYM_FOLDER_PATH"]) / "WebRTC.framework.dSYM")
        self.assertEqual((out / "Contents/Resources/DWARF/WebRTC").read_text(), "dwarf")
        self.assertFalse((f.root / "cache/155.0.0/WebRTC-macos-x86_64_arm64.dSYM").exists())
        d.embed(f.env, run=f.run({}), download=f.download, pin=f.pin)
        self.assertEqual(f.downloads, 1)

    def test_skips_simulator_and_non_archive_builds(self):
        f = Fixture(self.tmp.name)
        for env in ({**f.env, "ACTION": "build"}, {**f.env, "PLATFORM_NAME": "iphonesimulator"}):
            self.assertIsNone(d.embed(env, run=f.run({}), download=f.download, pin=f.pin))
        self.assertEqual(f.downloads, 0)

    def test_rejects_checksum_mismatch(self):
        f = Fixture(self.tmp.name)
        with self.assertRaisesRegex(d.DSYMError, "checksum"):
            d.embed(f.env, run=f.run({}), download=f.download, pin=dict(f.pin, sha256="0" * 64))
        self.assertFalse((f.root / "cache/155.0.0/WebRTC-ios-arm64.dSYM").exists())

    def test_rejects_uuid_mismatch(self):
        f = Fixture(self.tmp.name)
        with self.assertRaisesRegex(d.DSYMError, "does not match"):
            d.embed(f.env, run=f.run({"dsym": "00000000-0000-0000-0000-000000000000"}),
                    download=f.download, pin=f.pin)
        self.assertFalse(Path(f.env["DWARF_DSYM_FOLDER_PATH"]).exists())

    def test_rejects_package_bump_without_new_pin(self):
        f = Fixture(self.tmp.name, revision="deadbeef")
        with self.assertRaisesRegex(d.DSYMError, "update PIN"):
            d.embed(f.env, run=f.run({}), download=f.download, pin=f.pin)
        self.assertEqual(f.downloads, 0)

    def test_rejects_unsafe_archive_paths(self):
        f = Fixture(self.tmp.name, entries={"WebRTC-ios-arm64.dSYM/../../evil": "x"})
        with self.assertRaisesRegex(d.DSYMError, "unsafe"):
            d.embed(f.env, run=f.run({}), download=f.download, pin=f.pin)

    def test_optional_env_downgrades_failure_to_warning(self):
        f = Fixture(self.tmp.name)
        env = {**f.env, "SRCROOT": str(f.root / "missing")}
        self.assertEqual(d.main(["x", "embed"], env), 1)
        self.assertEqual(d.main(["x", "embed"], {**env, d.OPTIONAL_ENV: "1"}), 0)

    def test_parse_uuids_handles_universal_output(self):
        out = f"UUID: {UUID.lower()} (arm64) /a\nUUID: 11111111-2222-3333-4444-555555555555 (x86_64) /a\n"
        self.assertEqual(d.parse_uuids(out), {UUID: "arm64", "11111111-2222-3333-4444-555555555555": "x86_64"})


if __name__ == "__main__":
    unittest.main()
