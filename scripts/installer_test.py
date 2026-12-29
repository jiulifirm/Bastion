import base64
import importlib.util
import json
from pathlib import Path
import plistlib
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("installer", Path(__file__).with_name("install-ego-extension.py"))
installer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(installer)


class InstallerTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="bastion-installer-test-")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.app = self.root / "Bastion Test.app"
        self.ego = self.root / "ego lite.app"
        for bundle, identity in [(self.app, "io.github.jiulifirm.bastion"), (self.ego, "com.citrolabs.ego.lite")]:
            (bundle / "Contents").mkdir(parents=True)
            (bundle / "Contents/Info.plist").write_bytes(plistlib.dumps({
                "CFBundleIdentifier": identity, "CrProductDirName": "Citro Labs/ego lite"}))
        binary = self.app / "Contents/MacOS/Bastion"
        binary.parent.mkdir()
        binary.write_text("OFFLINE-NONLIVE-EXECUTABLE")
        binary.chmod(0o700)
        self.source = self.app / "Contents/Resources/ego-extension"
        self.source.mkdir(parents=True)
        self.manifest = {"host_permissions": ["https://bastion.example.com/*", "https://bastion-internal.example.com/*"],
                         "permissions": ["nativeMessaging", "storage", "scripting"],
                         "key": base64.b64encode(b"OFFLINE-PUBLIC-KEY").decode()}
        self.write_manifest()
        self.support = self.root / "Application Support"

    def write_manifest(self):
        (self.source / "manifest.json").write_text(json.dumps(self.manifest))

    def install(self):
        with patch.object(installer.subprocess, "run"):
            return installer.install(self.app, self.ego, self.support)

    def test_exact_origin_and_quoted_executable_path(self):
        result = self.install()
        registration = json.loads(Path(result["native_host_manifest"]).read_text())
        self.assertEqual(Path(result["native_host_manifest"]), self.support / "Google/Chrome/NativeMessagingHosts/io.github.jiulifirm.bastion.json")
        self.assertEqual(registration["allowed_origins"], [f"chrome-extension://{result['extension_id']}/"])
        launcher = Path(registration["path"])
        self.assertEqual(launcher.stat().st_mode & 0o777, 0o700)
        self.assertIn("'" + str(self.app / "Contents/MacOS/Bastion") + "'", launcher.read_text())
        self.assertEqual(json.loads((Path(result["extension_directory"]) / "manifest.json").read_text()), self.manifest)

    def test_foreign_registration_is_preserved_before_mutation(self):
        registration = self.support / "Google/Chrome/NativeMessagingHosts/io.github.jiulifirm.bastion.json"
        registration.parent.mkdir(parents=True)
        previous = '{"name":"OTHER","allowed_origins":["chrome-extension://OTHER/"]}'
        registration.write_text(previous)
        with self.assertRaisesRegex(RuntimeError, "different native-host"):
            self.install()
        self.assertEqual(registration.read_text(), previous)
        self.assertFalse((self.support / "Bastion").exists())

    def test_broader_permissions_and_symlinked_support_are_rejected(self):
        self.manifest["host_permissions"] = ["<all_urls>"]
        self.write_manifest()
        with self.assertRaisesRegex(RuntimeError, "permissions"):
            self.install()
        self.manifest["host_permissions"] = ["https://bastion.example.com/*", "https://bastion-internal.example.com/*"]
        self.write_manifest()
        self.support.mkdir()
        (self.support / "Bastion").symlink_to(self.source, target_is_directory=True)
        with self.assertRaisesRegex(RuntimeError, "symlinked"):
            self.install()


if __name__ == "__main__":
    unittest.main()
