"""Static checks only; no toolchain, application install, or deb build."""
from pathlib import Path
from types import SimpleNamespace
import os
import tempfile
import unittest
from unittest.mock import patch

from Scripts.ondevice import env, manifests, packager
from Scripts.ondevice.compiler import product_rpaths


class ExternalContractTests(unittest.TestCase):
    def test_missing_host_environment_is_rejected(self):
        with patch.dict(os.environ, {}, clear=True):
            with self.assertRaisesRegex(SystemExit, "LUROS_PACKAGE_DIR"):
                env.require_external_build()

    def test_bootstrap_contracts_and_names(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            for name in ("project", "packages", "tmp"):
                (root / name).mkdir()
            for bootstrap, arch, prefix in (("roothide", "arm64e", ""), ("rootless", "arm64", "/var/jb")):
                with self.subTest(bootstrap=bootstrap):
                    settings = dict(LUROS_PACKAGE_DIR=str(root / "packages"), LUROS_PROJECT_ROOT=str(root / "project"),
                                    TMPDIR=str(root / "tmp"), LUROS_BUILD_ID="test", LUROS_CONFIGURATION="release",
                                    LUROS_BOOTSTRAP=bootstrap, LUROS_ARCHITECTURE=f"iphoneos-{arch}", LUROS_PREFIX=prefix)
                    build = SimpleNamespace(bootstrap=bootstrap, config="release", debian_arch=f"iphoneos-{arch}", marketing_version="1.1.2")
                    with patch.object(env, "ROOT", root / "project"), patch.dict(os.environ, settings, clear=True):
                        self.assertEqual(env.require_external_build(build).package_dir, root / "packages")
                        self.assertEqual(packager.package_filename(build), f"com.fluoxetine.luros-1.1.2-{bootstrap}-{arch}.deb")
                        os.environ["LUROS_ARCHITECTURE"] = "armv7"
                        with self.assertRaisesRegex(SystemExit, "disagree"):
                            env.require_external_build(build)


class ExtensionTests(unittest.TestCase):
    def test_real_native_targets(self):
        specs = {spec.name: spec for spec in manifests.parse_xcodeproj_targets(
            env.ROOT / "Luros.xcodeproj/project.pbxproj", config="release"
        )}
        build = SimpleNamespace(marketing_version="1.1.2", build_number="49", deployment_target="16.0")
        for name in packager.APP_EXTENSIONS:
            with self.subTest(extension=name):
                spec = specs[name]
                self.assertTrue(spec.is_extension)
                self.assertTrue(any(spec.path.rglob("*.swift")))
                entitlements = {packager.GROUP_KEY: [packager.APP_GROUP]}
                if name == "LurosWidgets":
                    entitlements["application-identifier"] = spec.bundle_identifier
                self.assertEqual(packager._plist(spec.entitlements), entitlements)
                self.assertIn("@executable_path/../../Frameworks", product_rpaths(spec))
                info = packager.extension_info(build, spec)
                self.assertEqual(info["CFBundleExecutable"], name)
                self.assertEqual(info["CFBundleShortVersionString"], "1.1.2")
                self.assertEqual(info["CFBundleVersion"], "49")
                self.assertNotIn("$(", str(info))
                if name == "LurosShare":
                    self.assertEqual(info["NSExtension"]["NSExtensionPrincipalClass"], "LurosShare.ShareViewController")
                with tempfile.TemporaryDirectory() as folder:
                    dest = Path(folder)
                    packager._write_localizations(spec.info_plist.parent, dest)
                    self.assertTrue(packager._plist(dest / "en.lproj/Localizable.strings"))
                    if name == "LurosWidgets":
                        rules = packager._plist(dest / "ar.lproj/Localizable.stringsdict")
                        self.assertIn("other", rules["%lld more chats"]["arg1"])

    def test_unknown_macro_is_rejected(self):
        with self.assertRaisesRegex(SystemExit, "UNSET"):
            packager._expand({"nested": ["$(UNSET)"]}, {})
