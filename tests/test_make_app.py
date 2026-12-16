import importlib.util
import json
import plistlib
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

REPO = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('make_app', REPO / 'tools/make_app.py')
make_app = importlib.util.module_from_spec(spec)
spec.loader.exec_module(make_app)


class MakeAppTests(unittest.TestCase):
    """Une fausse arborescence : <tmp>/repo (ROOT), <tmp>/work (ancien défaut), <tmp>/support."""

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.tmp = Path(directory.name).resolve()
        self.root = self.tmp / 'repo'
        (self.root / 'build/game/prep').mkdir(parents=True)
        (self.root / 'build/game/prep/layout.json').write_text('{}')
        (self.root / 'build/game/prep/engine.so').write_bytes(b'\x7fELF')
        (self.root / 'build/portal2-native').write_text('')
        (self.root / 'config').mkdir()
        (self.root / 'tools').mkdir(exist_ok=True)
        (self.root / 'tools/language.py').write_text('')
        shutil.copy(REPO / 'tools/puzzlemaker.py', self.root / 'tools/puzzlemaker.py')
        steam = self.tmp / 'steamworks/libsteam_api.dylib'
        steam.parent.mkdir()
        steam.write_bytes(b'steam')
        self.config = {'game_root': str(self.tmp / 'Portal 2'), 'linux_root': str(self.tmp / 'depot'),
                       'steam_api_dylib': str(steam)}
        self.support = self.tmp / 'support'
        self.old = self.tmp / 'work/portal2-userdata'
        # The fake binary is not Mach-O: skip dylib bundling and signing here.
        for patch in (mock.patch.object(make_app, 'ROOT', self.root), mock.patch.object(make_app, 'SUPPORT', self.support),
                      mock.patch.object(make_app, 'bundle_libraries', lambda app, binary, prefix, **kw: None),
                      mock.patch.object(make_app, 'sign_app', lambda app: None)):
            patch.start()
            self.addCleanup(patch.stop)

    def run_main(self, *args):
        (self.root / 'config/local.json').write_text(json.dumps(self.config))
        dest = self.tmp / 'Applications'
        with mock.patch.object(sys, 'argv', ['make_app.py', '--dest', str(dest), *args]), mock.patch('builtins.print'):
            make_app.main()
        config = make_app.localconfig.game_config(self.config, args[1] if args[:1] == ('--game',) else None)
        return dest / f"{make_app.games.profile(config)['app_name']}.app"

    def test_puzzlemaker_sdk_mount_refreshes_from_steam_and_preserves_saves(self):
        game = Path(self.config['game_root'])
        (game / 'portal2').mkdir(parents=True)
        original = b'"GameInfo"\r\n{\r\n FileSystem {\r\n  SearchPaths\r\n  {\r\n   Game |gameinfo_path|.\r\n  }\r\n }\r\n}\r\n'
        source = game / 'portal2/gameinfo.txt'
        source.write_bytes(original)
        user = self.tmp / 'userdata'
        (user / 'portal2/save').mkdir(parents=True)
        (user / 'portal2/save/quick.sav').write_bytes(b'keep')
        make_app.prepare_puzzlemaker(game, user)
        target = user / 'portal2/gameinfo.txt'
        changed = target.read_bytes()
        entry = b'\r\n  \tSDKCONTENT\t\t|gameinfo_path|../sdk_content'
        self.assertEqual(changed.replace(entry, b'', 1), original)
        self.assertEqual(source.read_bytes(), original)
        self.assertEqual((user / 'portal2/save/quick.sav').read_bytes(), b'keep')
        self.assertTrue((user / 'sdk_content/maps').is_dir())
        make_app.prepare_puzzlemaker(game, user)
        self.assertEqual(target.read_bytes(), changed)
        target.write_bytes(changed + b'// custom override\r\n')
        updated = original.replace(b'Game |gameinfo_path|.', b'Game |gameinfo_path|update')
        source.write_bytes(updated)
        make_app.prepare_puzzlemaker(game, user)
        self.assertEqual(target.read_bytes().replace(entry, b'', 1), updated)
        self.assertEqual(source.read_bytes(), updated)
        source.write_bytes(changed)
        make_app.prepare_puzzlemaker(game, user)
        self.assertEqual(target.read_bytes(), changed)  # Steam already supplies the mount

    def test_launcher_reads_nothing_from_repo(self):
        app = self.run_main()
        self.assertTrue((app / 'Contents/Resources/language.py').exists())
        self.assertTrue((app / 'Contents/Resources/local.json').exists())
        self.assertNotIn(str(self.root), (app / 'Contents/MacOS/launcher').read_text())

    def test_app_bundles_the_gameinfo_refresh_for_launch(self):
        app = self.run_main()
        launcher = (app / 'Contents/MacOS/launcher').read_text()
        self.assertIn('/usr/bin/python3 "$PUZZLEMAKER" "$GAME_DIR"', launcher)
        source = Path(self.config['game_root']) / 'portal2/gameinfo.txt'
        source.parent.mkdir(parents=True)
        source.write_text('FileSystem {\n SearchPaths\n {\n  Game update\n }\n}\n')
        user = self.support / 'userdata'
        subprocess.run([sys.executable, app / 'Contents/Resources/puzzlemaker.py',
                        source.parent.parent, user], check=True)
        self.assertIn('SDKCONTENT', (user / 'portal2/gameinfo.txt').read_text())

    def test_steam_api_bundled_and_exported(self):
        # The copied executable cannot find the repo, so the launcher must name the bundled Steam library.
        app = self.run_main()
        self.assertEqual((app / 'Contents/Frameworks/libsteam_api.dylib').read_bytes(), b'steam')
        self.assertIn('P2_STEAM_API_DYLIB="$HERE/../Frameworks/libsteam_api.dylib"',
                      (app / 'Contents/MacOS/launcher').read_text())

    def test_failed_rebuild_keeps_existing_app(self):
        app = self.run_main()
        Path(self.config['steam_api_dylib']).unlink()   # fails late, after the bundle was started
        with self.assertRaises(SystemExit):
            self.run_main()
        self.assertTrue((app / 'Contents/Info.plist').is_file())   # the previous, complete app
        self.assertFalse(any(p.name.startswith('.') for p in app.parent.iterdir()))

    def test_map_compiler_and_its_matching_images_are_bundled(self):
        (self.root / 'build/portal2-map-compiler').write_bytes(b'native compiler')
        prep = self.root / 'build/tools/vbsp/prep'
        prep.mkdir(parents=True)
        (prep / 'layout.json').write_text('{}')
        (prep / 'vbsp_linux').write_bytes(b'prepared vbsp')
        def bundle(app, binary, prefix, executable='portal2-native'):
            (app / 'Contents/MacOS' / executable).write_bytes(binary.read_bytes())
        with mock.patch.object(make_app, 'bundle_libraries', bundle):
            app = self.run_main()
            self.assertEqual((app / 'Contents/MacOS/portal2-map-compiler').read_bytes(), b'native compiler')
            self.assertEqual((app / 'Contents/Resources/map-compiler/prep/vbsp_linux').read_bytes(), b'prepared vbsp')
            self.run_main('--no-map-compiler')
        self.assertFalse((app / 'Contents/MacOS/portal2-map-compiler').exists())
        self.assertFalse((app / 'Contents/Resources/map-compiler').exists())

    def test_prep_copied_into_bundle(self):
        app = self.run_main()
        self.assertEqual((app / 'Contents/Resources/prep/engine.so').read_bytes(), b'\x7fELF')
        launcher = (app / 'Contents/MacOS/launcher').read_text()
        self.assertIn('--images "$(dirname "$HERE")/Resources/prep"', launcher)
        self.assertNotIn(str(self.root / 'build/game/prep'), launcher)
        self.assertIn(str(self.support / 'userdata'), launcher)
        self.assertEqual(subprocess.run(['bash', '-n', str(app / 'Contents/MacOS/launcher')]).returncode, 0)

    def test_old_saves_copied_once_not_moved(self):
        (self.old / 'portal2/SAVE').mkdir(parents=True)
        (self.old / 'portal2/SAVE/quick.sav').write_text('old')
        self.run_main()
        new = self.support / 'userdata/portal2/SAVE/quick.sav'
        self.assertEqual(new.read_text(), 'old')
        self.assertTrue((self.old / 'portal2/SAVE/quick.sav').exists())
        new.write_text('played since')
        self.run_main()  # déjà migré : ne pas écraser
        self.assertEqual(new.read_text(), 'played since')

    def test_explicit_user_dir_respected(self):
        (self.old / 'portal2').mkdir(parents=True)
        self.config['user_dir'] = str(self.tmp / 'mine')
        launcher = (self.run_main() / 'Contents/MacOS/launcher').read_text()
        self.assertIn(str(self.tmp / 'mine'), launcher)
        self.assertFalse(self.support.exists())

    def test_d3d9metal_bundled_only_when_configured(self):
        frameworks = self.run_main() / 'Contents/Frameworks'
        self.assertFalse((frameworks / 'libd3d9.dylib').exists())
        self.assertFalse((frameworks / 'libd3d9metal.dylib').exists())
        library = self.tmp / 'mtld3d/libd3d9.dylib'
        library.parent.mkdir()
        library.write_bytes(b'metal')
        self.config['d3d9metal_dylib'] = str(library)
        frameworks = self.run_main() / 'Contents/Frameworks'
        self.assertEqual((frameworks / 'libd3d9.dylib').read_bytes(), b'metal')
        self.assertFalse((frameworks / 'libd3d9metal.dylib').exists())
        library.unlink()
        with self.assertRaises(SystemExit):
            self.run_main()

    def test_d3d9metal_keeps_its_name_and_drops_the_other(self):
        app = self.tmp / 'Some.app'
        frameworks = app / 'Contents/Frameworks'
        frameworks.mkdir(parents=True)
        for name, data in (('libd3d9.dylib', b'upstream'), ('libd3d9metal.dylib', b'fork')):
            (self.tmp / name).write_bytes(data)
        (frameworks / 'libd3d9.dylib').write_bytes(b'stale')
        make_app.bundle_d3d9metal(app, {'d3d9metal_dylib': str(self.tmp / 'libd3d9metal.dylib')})
        self.assertEqual(sorted(p.name for p in frameworks.iterdir()), ['libd3d9metal.dylib'])
        self.assertEqual((frameworks / 'libd3d9metal.dylib').read_bytes(), b'fork')
        make_app.bundle_d3d9metal(app, {'d3d9metal_dylib': str(self.tmp / 'libd3d9.dylib')})
        self.assertEqual(sorted(p.name for p in frameworks.iterdir()), ['libd3d9.dylib'])
        self.assertEqual((frameworks / 'libd3d9.dylib').read_bytes(), b'upstream')
        other = self.tmp / 'custom.dylib'
        other.write_bytes(b'custom')
        make_app.bundle_d3d9metal(app, {'d3d9metal_dylib': str(other)})
        self.assertEqual(sorted(p.name for p in frameworks.iterdir()), ['libd3d9metal.dylib'])

    def test_portal2_app_identity_unchanged(self):
        app = self.run_main()
        launcher = (app / 'Contents/MacOS/launcher').read_text()
        self.assertIn('Library/Logs/Portal2Natif.log', launcher)
        self.assertIn('export SteamAppId=620 SteamGameId=620', launcher)
        self.assertIn('-game portal2 -novid', launcher)
        self.assertNotIn('P2_RENDERER', launcher)   # Metal when bundled
        with (app / 'Contents/Info.plist').open('rb') as f:
            self.assertEqual(plistlib.load(f)['CFBundleIdentifier'], 'fr.kanapitsas.portal2-native')

    def test_default_args_use_relative_mouse(self):
        # Issue #38: without raw input the game warps the visible system cursor
        # every frame and macOS "shake to locate" enlarges it.
        for game in ('portal2', 'hl2'):
            with self.subTest(game=game):
                args = make_app.default_args(make_app.games.GAMES[game])
                self.assertEqual(args[args.index('+m_rawinput') + 1], '1')

    def test_hl2_gets_its_own_app_and_data_folder(self):
        # Portal 2's old saves location must not leak into Half-Life 2's folder. Older
        # single-game format: "game": "hl2" and its keys at the top level.
        (self.old / 'portal2').mkdir(parents=True)
        (self.root / 'build/hl2/prep').mkdir(parents=True)
        (self.root / 'build/hl2/prep/layout.json').write_text('{}')
        (self.root / 'build/hl2/hl2-native').write_text('')
        support_root = self.tmp / 'Application Support'
        self.config['game'] = 'hl2'
        with mock.patch.object(make_app.localconfig, 'SUPPORT', support_root / 'Portal 2 Natif'):
            app = self.run_main()
        self.assertEqual(app.name, 'Half-Life 2 Natif.app')
        self.assertTrue(app.is_dir())
        self.assertFalse(app.with_name('Portal 2 Natif.app').exists())
        launcher = (app / 'Contents/MacOS/launcher').read_text()
        self.assertIn('Library/Logs/HalfLife2Natif.log', launcher)
        self.assertIn('export SteamAppId=220 SteamGameId=220', launcher)
        self.assertNotIn('P2_RENDERER', launcher)   # same default as Portal 2: Metal when bundled
        self.assertIn('-game hl2_complete -novid', launcher)
        self.assertIn(str(support_root / 'Half-Life 2 Natif/userdata'), launcher)
        self.assertNotIn('Portal 2 Natif', launcher)
        self.assertFalse(self.support.exists())
        self.assertEqual(subprocess.run(['bash', '-n', str(app / 'Contents/MacOS/launcher')]).returncode, 0)
        with (app / 'Contents/Info.plist').open('rb') as f:
            plist = plistlib.load(f)
        self.assertEqual((plist['CFBundleName'], plist['CFBundleIdentifier']),
                         ('Half-Life 2 Natif', 'fr.kanapitsas.hl2-native'))

    def add_hl2(self):
        """Half-Life 2 set up beside Portal 2: its section and its own build tree."""
        (self.root / 'build/hl2/prep').mkdir(parents=True)
        (self.root / 'build/hl2/prep/layout.json').write_text('{}')
        (self.root / 'build/hl2/prep/engine.so').write_bytes(b'hl2')
        (self.root / 'build/hl2/hl2-native').write_text('')
        self.hl2_game = self.tmp / 'Half-Life 2'
        self.config['games'] = {'hl2': {'game_root': str(self.hl2_game), 'linux_root': str(self.tmp / 'depot_224'),
                                        'steam_appid': 220, 'steam_api_dylib': self.config['steam_api_dylib']}}

    def test_both_games_from_one_checkout(self):
        self.add_hl2()
        support_root = self.tmp / 'Application Support'
        calls = []
        with mock.patch.object(make_app.localconfig, 'SUPPORT', support_root / 'Portal 2 Natif'), \
                mock.patch.object(make_app, 'bundle_libraries', lambda app, binary, prefix, **kw: calls.append((binary, kw))):
            portal2 = self.run_main()
            hl2 = self.run_main('--game', 'hl2')
        self.assertEqual((portal2.name, hl2.name), ('Portal 2 Natif.app', 'Half-Life 2 Natif.app'))
        self.assertTrue(portal2.is_dir())
        self.assertEqual(calls, [(self.root / 'build/portal2-native', {'executable': 'portal2-native'}),
                                 (self.root / 'build/hl2/hl2-native', {'executable': 'hl2-native'})])
        self.assertEqual((hl2 / 'Contents/Resources/prep/engine.so').read_bytes(), b'hl2')
        self.assertEqual((portal2 / 'Contents/Resources/prep/engine.so').read_bytes(), b'\x7fELF')
        launcher = (hl2 / 'Contents/MacOS/launcher').read_text()
        self.assertIn('exec "$HERE/hl2-native"', launcher)
        self.assertIn(str(self.hl2_game), launcher)
        self.assertIn('export SteamAppId=220', launcher)
        self.assertNotIn(self.config['game_root'], launcher)
        self.assertIn('exec "$HERE/portal2-native"', (portal2 / 'Contents/MacOS/launcher').read_text())
        # The app's config snapshot is the game's merged view (language.py reads its game_root).
        snapshot = json.loads((hl2 / 'Contents/Resources/local.json').read_text())
        self.assertEqual((snapshot['game'], snapshot['game_root']), ('hl2', str(self.hl2_game)))
        self.assertNotIn('games', snapshot)

    def test_game_not_set_up_is_refused(self):
        with self.assertRaises(SystemExit) as raised:
            self.run_main('--game', 'hl2')
        self.assertIn('./setup.sh --game hl2', str(raised.exception))

    def test_hl2_without_its_build_is_refused(self):
        self.add_hl2()
        (self.root / 'build/hl2/hl2-native').unlink()
        with self.assertRaises(SystemExit) as raised:
            self.run_main('--game', 'hl2')
        self.assertIn('build_game.py --game hl2', str(raised.exception))

    def test_missing_prep_keeps_existing_app(self):
        app = self.run_main()
        (self.root / 'build/game/prep/layout.json').unlink()
        with self.assertRaises(SystemExit):
            self.run_main()
        self.assertTrue((app / 'Contents/MacOS/launcher').exists())


class BundleLibrariesTests(unittest.TestCase):
    def test_executable_keeps_only_the_frameworks_rpath(self):
        # build_game.py links with -rpath <host prefix>/lib; left in the app, it would load
        # the bundle (or Homebrew) from outside the app whenever it still exists.
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            (tmp / 'main.c').write_text('int main(void) { return 0; }\n')
            binary = tmp / 'portal2-native'
            subprocess.run(['clang', str(tmp / 'main.c'), '-Wl,-rpath,/opt/p2-prefix/lib', '-o', str(binary)], check=True)
            app = tmp / 'Test.app'
            (app / 'Contents/MacOS').mkdir(parents=True)
            make_app.bundle_libraries(app, binary, tmp / 'no-prefix')
            self.assertEqual(make_app.macho_rpaths(app / 'Contents/MacOS/portal2-native'), [make_app.FRAMEWORKS_RPATH])

    def test_rpaths_with_spaces(self):
        # The installer builds in ~/Library/Application Support/Portal 2 Natif Build.
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            (tmp / 'main.c').write_text('int main(void) { return 0; }\n')
            binary = tmp / 'a.out'
            prefix = '/Users/me/Library/Application Support/Portal 2 Natif Build/deps/lib'
            subprocess.run(['clang', str(tmp / 'main.c'), f'-Wl,-rpath,{prefix}', '-o', str(binary)], check=True)
            self.assertEqual(make_app.macho_rpaths(binary), [prefix])
            app = tmp / 'Test.app'
            (app / 'Contents/MacOS').mkdir(parents=True)
            make_app.bundle_libraries(app, binary, tmp / 'no-prefix')
            self.assertEqual(make_app.macho_rpaths(app / 'Contents/MacOS/portal2-native'), [make_app.FRAMEWORKS_RPATH])

    def test_sdl3_found_in_homebrew_keg_or_bundle_lib(self):
        with tempfile.TemporaryDirectory() as tmp:
            prefix = Path(tmp)
            with self.assertRaises(SystemExit):
                make_app.sdl3_library(prefix)
            (prefix / 'lib').mkdir()
            (prefix / 'lib/libSDL3.0.dylib').write_bytes(b'')
            self.assertEqual(make_app.sdl3_library(prefix), (prefix / 'lib/libSDL3.0.dylib').resolve())
            (prefix / 'opt/sdl3/lib').mkdir(parents=True)
            (prefix / 'opt/sdl3/lib/libSDL3.0.dylib').write_bytes(b'')
            self.assertEqual(make_app.sdl3_library(prefix), (prefix / 'opt/sdl3/lib/libSDL3.0.dylib').resolve())


if __name__ == '__main__':
    unittest.main()
