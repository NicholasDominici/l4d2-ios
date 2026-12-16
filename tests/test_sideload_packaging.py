"""Verify unsigned IPA sideloading readiness (AltStore, SideStore, Sideloadly, LiveContainer)."""
from __future__ import annotations

import hashlib
from pathlib import Path
import plistlib
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
import zipfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'tools'))
import audit_publication  # noqa: E402
import build_ios  # noqa: E402
import package_ipa  # noqa: E402

CAN_SIGN = sys.platform == 'darwin' and bool(shutil.which('codesign')) and bool(shutil.which('cc'))


def _make_fake_app(root: Path, name: str = 'Portal2.app', exe_name: str = 'Portal2') -> Path:
    app = root / name
    app.mkdir(parents=True)
    plist = {
        'CFBundleExecutable': exe_name,
        'CFBundleIdentifier': 'com.example.portal2-recomp',
        'CFBundleName': 'Portal 2',
        'CFBundleSupportedPlatforms': ['iPhoneOS'],
    }
    (app / 'Info.plist').write_bytes(plistlib.dumps(plist))
    (app / exe_name).write_bytes(b'#!/bin/sh\necho portal2\n')
    (app / exe_name).chmod(0o755)
    (app / 'launch.args').write_text('--\n-game\nportal2\n')
    return app


class SideloadPackagingTests(unittest.TestCase):
    def test_info_plist_exposes_documents_for_files_app(self):
        plist = (ROOT / 'ios/Info.plist.in').read_text()
        self.assertIn('<key>UIFileSharingEnabled</key><true/>', plist)
        self.assertIn('<key>LSSupportsOpeningDocumentsInPlace</key><true/>', plist)
        self.assertIn('P2SceneDelegate', plist)
        self.assertIn('DmTVSceneDelegate', plist)

    def test_main_ios_excludes_game_data_from_backup_and_alerts_when_missing(self):
        src = (ROOT / 'ios/main_ios.c').read_text()
        self.assertIn('kCFURLIsExcludedFromBackupKey', src)
        self.assertIn('p2_elfprep_prepare', src)
        self.assertIn('rt_ios_present_game_setup_blocking', src)
        setup = (ROOT / 'runtime/ios/p2_game_setup.m').read_text()
        self.assertIn('Sign in', setup)
        self.assertIn('Choose Folder from Files', setup)
        self.assertIn('UIDocumentPickerViewController', setup)

    def test_build_ios_supports_unsigned_and_ipa_flags(self):
        src = (ROOT / 'tools/build_ios.py').read_text()
        self.assertIn("'--unsigned'", src)
        self.assertIn("'--ipa'", src)
        self.assertIn('com.apple.developer.kernel.increased-memory-limit', src)
        self.assertIn("'_CodeSignature'", src)
        self.assertIn("'embedded.mobileprovision'", src)

    def test_package_ipa_writes_zip32_and_sha256_and_rejects_signing_or_game_data(self):
        with tempfile.TemporaryDirectory(prefix='p2-ipa-test-') as temp:
            tmp = Path(temp)
            app = _make_fake_app(tmp)
            out = tmp / 'dist/Portal2-iOS-unsigned.ipa'
            ipa, digest = package_ipa.package(app, out, require_unsigned=True)
            self.assertTrue(ipa.is_file())
            self.assertEqual(digest, hashlib.sha256(ipa.read_bytes()).hexdigest())
            sha_file = ipa.with_suffix('.ipa.sha256')
            self.assertEqual(sha_file.read_text(), f'{digest}  {ipa.name}\n')
            with zipfile.ZipFile(ipa) as zf:
                names = set(zf.namelist())
                self.assertIn('Payload/', names)
                self.assertIn('Payload/Portal2.app/', names)
                self.assertIn('Payload/Portal2.app/Info.plist', names)
                self.assertIn('Payload/Portal2.app/Portal2', names)
                info = zf.getinfo('Payload/Portal2.app/Portal2')
                mode = info.external_attr >> 16
                self.assertEqual(stat.S_IFMT(mode), stat.S_IFREG)
                self.assertTrue(mode & 0o100)
                dir_info = zf.getinfo('Payload/Portal2.app/')
                self.assertEqual(stat.S_IFMT(dir_info.external_attr >> 16), stat.S_IFDIR)

            if sys.platform == 'darwin' and shutil.which('ditto'):
                extracted = tmp / 'extracted'
                subprocess.run(['ditto', '-xk', str(ipa), str(extracted)], check=True)
                exe_mode = stat.S_IMODE((extracted / 'Payload/Portal2.app/Portal2').stat().st_mode)
                self.assertTrue(exe_mode & 0o111, f'ditto dropped execute bit: {oct(exe_mode)}')

            # Reject signing material when --require-unsigned is requested.
            (app / 'embedded.mobileprovision').write_bytes(b'profile')
            with self.assertRaises(ValueError):
                package_ipa.package(app, out, require_unsigned=True)
            (app / 'embedded.mobileprovision').unlink()

            # Reject Valve game payloads inside IPA.
            (app / 'pak01_dir.vpk').write_bytes(b'vpk')
            with self.assertRaises(ValueError):
                package_ipa.package(app, out, require_unsigned=True)

    @unittest.skipUnless(CAN_SIGN, 'needs macOS codesign and a C compiler')
    def test_prepare_unsigned_app_embeds_memory_entitlement_without_bundle_signature(self):
        with tempfile.TemporaryDirectory(prefix='p2-unsigned-test-') as temp:
            tmp = Path(temp)
            app = _make_fake_app(tmp)
            (app / '_CodeSignature').mkdir()
            (app / '_CodeSignature/CodeResources').write_text('stale')
            (app / 'embedded.mobileprovision').write_bytes(b'stale')
            c_src = tmp / 'main.c'
            c_src.write_text('int main(void) { return 0; }\n')
            subprocess.run(['cc', '-o', str(app / 'Portal2'), str(c_src)], check=True)

            build_ios.prepare_unsigned_app(app, 'Portal2')
            self.assertFalse((app / '_CodeSignature').exists())
            self.assertFalse((app / 'embedded.mobileprovision').exists())
            shown = subprocess.check_output(['codesign', '-d', '--entitlements', ':-', str(app / 'Portal2')],
                                            stderr=subprocess.DEVNULL)
            self.assertEqual(plistlib.loads(shown), {'com.apple.developer.kernel.increased-memory-limit': True})

    def test_publication_audit_rejects_secrets_personal_paths_and_game_files(self):
        self.assertTrue(audit_publication.violations('portal2/pak01_dir.vpk', b'data'))
        self.assertTrue(audit_publication.violations('ios/test.mobileprovision', b'data'))
        self.assertTrue(audit_publication.violations('config/local.json', b'{}'))
        fake_path = b'path = "' + b'/Users/' + b'alice/dev"\n'
        fake_udid = b'udid = "' + b'00008' + b'999-' + b'0123456789ABCDEF"\n'
        self.assertTrue(audit_publication.violations('tools/foo.py', fake_path))
        self.assertTrue(audit_publication.violations('tools/foo.py', fake_udid))
        self.assertEqual(audit_publication.violations('tools/foo.py', b'path = "/Users/me/dev"\n'), [])


if __name__ == '__main__':
    unittest.main()
