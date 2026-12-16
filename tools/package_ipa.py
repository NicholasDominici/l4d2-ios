#!/usr/bin/env python3
"""Package a built iPhone/iPad .app into a sideloadable ZIP32 IPA and .sha256.

Designed for AltStore, SideStore, Sideloadly, and LiveContainer:
  - Produces a slim standard ZIP32 Payload/<App>.app archive (no multi-GB game
    assets inside the IPA, avoiding AltStore/SideStore >4 GiB ZIP64 errors).
  - With --require-unsigned, refuses any bundle signing material (_CodeSignature,
    embedded.mobileprovision), private keys, game archives, or symlinks.
  - Optionally exports the companion Documents/ data folders (game/, prep/,
    linux/) using zero-copy APFS clones (--export-data DIR) for Files/Finder copy.
"""
from __future__ import annotations

import argparse
import hashlib
import os
import plistlib
import shutil
import stat
import subprocess
import sys
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import games  # noqa: E402
import localconfig  # noqa: E402

FORBIDDEN_EXTENSIONS = {
    '.vpk', '.bsp', '.wav', '.mp3', '.bik', '.sav',
    '.p12', '.p8', '.pem', '.key', '.pfx', '.cer',
    '.mobileprovision', '.provisionprofile',
}


def package(app: Path, output: Path, require_unsigned: bool = False) -> tuple[Path, str]:
    app = app.resolve()
    info_path = app / 'Info.plist'
    if not info_path.is_file():
        raise ValueError(f'{app} is not a valid .app bundle (missing Info.plist)')
    info = plistlib.loads(info_path.read_bytes())
    platforms = info.get('CFBundleSupportedPlatforms')
    if platforms != ['iPhoneOS']:
        raise ValueError(f'Only an iPhoneOS device app can be packaged as an IPA (got {platforms!r})')
    executable = info.get('CFBundleExecutable')
    if not executable or not (app / executable).is_file():
        raise ValueError(f'Missing CFBundleExecutable {executable!r} in {app}')

    entries = sorted(app.rglob('*'))
    for path in entries:
        if path.is_symlink():
            raise ValueError(f'Refusing to package symlink inside app bundle: {path.relative_to(app)}')
        if not path.is_file():
            continue
        rel = path.relative_to(app)
        if path.suffix.lower() in FORBIDDEN_EXTENSIONS:
            raise ValueError(f'Refusing to package forbidden file {rel}')
        if require_unsigned and ('_CodeSignature' in rel.parts or path.suffix.lower() == '.mobileprovision'):
            raise ValueError(f'Unsigned IPA must not contain signing material: {rel}')

    if require_unsigned and (app / '_CodeSignature').exists():
        raise ValueError('Unsigned IPA must not contain _CodeSignature')

    dirs = [p for p in entries if p.is_dir()]
    files = [p for p in entries if p.is_file()]
    exe_path = (app / executable).resolve()
    if not (stat.S_IMODE(exe_path.stat().st_mode) & 0o111):
        exe_path.chmod(0o755)
    output = output.resolve()
    output.parent.mkdir(parents=True, exist_ok=True)
    if output.exists():
        output.unlink()

    # Standard ZIP32 (allowZip64=False) ensures compatibility with AltStore & SideStore.
    # Include explicit directory entries and full POSIX file-type bits (S_IFDIR / S_IFREG)
    # so Apple's ditto / BOMCopier and sideloaders preserve +x on CFBundleExecutable.
    with zipfile.ZipFile(output, 'w', compression=zipfile.ZIP_DEFLATED, allowZip64=False) as archive:
        app_mtime = zipfile.ZipInfo.from_file(app, f'Payload/{app.name}/').date_time
        for dir_arcname in ['Payload/', f'Payload/{app.name}/'] + [
            f'{(Path("Payload") / app.name / d.relative_to(app)).as_posix()}/' for d in dirs
        ]:
            dzi = zipfile.ZipInfo(dir_arcname, date_time=app_mtime)
            dzi.create_system = 3
            dzi.compress_type = zipfile.ZIP_STORED
            dzi.external_attr = ((stat.S_IFDIR | 0o755) << 16) | 0x10
            archive.writestr(dzi, b'')
        for path in files:
            arcname = (Path('Payload') / app.name / path.relative_to(app)).as_posix()
            zi = zipfile.ZipInfo.from_file(path, arcname)
            st = path.stat()
            zi.create_system = 3
            zi.compress_type = zipfile.ZIP_DEFLATED
            zi.external_attr = ((stat.S_IFREG | stat.S_IMODE(st.st_mode)) & 0xFFFF) << 16
            archive.writestr(zi, path.read_bytes())

    digest = hashlib.sha256(output.read_bytes()).hexdigest()
    sha_path = output.with_suffix(output.suffix + '.sha256')
    sha_path.write_text(f'{digest}  {output.name}\n')
    print(f'IPA: {output} ({output.stat().st_size / (1024 * 1024):.1f} MiB)\nSHA-256: {digest}')
    return output, digest


def _clone_tree(src: Path, dst: Path) -> None:
    if dst.exists():
        shutil.rmtree(dst)
    dst.parent.mkdir(parents=True, exist_ok=True)
    if sys.platform == 'darwin':
        if subprocess.run(['/bin/cp', '-cR', str(src), str(dst)], capture_output=True).returncode == 0:
            return
        if dst.exists():
            shutil.rmtree(dst)
    shutil.copytree(src, dst)


def export_companion_data(dest: Path, game_name: str | None = None) -> Path:
    """Export companion Documents/ folders (prep/, linux/, game/) for Files/Finder copy."""
    config = localconfig.for_game(game_name)
    profile = games.profile(config)
    root = Path(__file__).resolve().parent.parent
    prep = (root / profile['build_dir'] / 'prep').resolve()
    game_root = Path(config.get('game_root', '')).expanduser().resolve()
    linux_root = Path(config.get('linux_root', '')).expanduser().resolve()
    if not prep.is_dir():
        raise ValueError(f'Missing prepared modules folder: {prep} (run gameprep/build first)')
    if not game_root.is_dir() or not linux_root.is_dir():
        raise ValueError('Missing game_root or linux_root in config/local.json')

    dest = dest.resolve()
    dest.mkdir(parents=True, exist_ok=True)
    _clone_tree(prep, dest / 'prep')
    _clone_tree(linux_root, dest / 'linux')
    game_dst = dest / 'game'
    if game_dst.exists():
        shutil.rmtree(game_dst)
    game_dst.mkdir(parents=True, exist_ok=True)
    for rel in profile.get('ios_data', ()):
        src_item = game_root / rel
        if src_item.is_dir():
            _clone_tree(src_item, game_dst / rel)
        elif src_item.is_file():
            dst_item = game_dst / rel
            dst_item.parent.mkdir(parents=True, exist_ok=True)
            if sys.platform != 'darwin' or subprocess.run(['/bin/cp', '-c', str(src_item), str(dst_item)],
                                                          capture_output=True).returncode != 0:
                shutil.copy2(src_item, dst_item)
    print(f'Companion data ready: {dest} (copy prep/, linux/, and game/ into Files -> On My iPhone -> {profile["ios_name"]})')
    return dest


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('app', type=Path, nargs='?', help='built iPhoneOS .app bundle to package')
    ap.add_argument('output', type=Path, nargs='?', help='destination .ipa path')
    ap.add_argument('--require-unsigned', action='store_true',
                    help='reject _CodeSignature, embedded.mobileprovision, and signing material')
    ap.add_argument('--export-data', type=Path,
                    help='export companion prep/, linux/, and game/ folders to this directory')
    games.add_argument(ap)
    args = ap.parse_args()
    if not args.app and not args.export_data:
        ap.error('specify <app> <output.ipa> and/or --export-data <dir>')
    if args.app:
        if not args.output:
            ap.error('missing output .ipa path')
        package(args.app, args.output, require_unsigned=args.require_unsigned)
    if args.export_data:
        export_companion_data(args.export_data, args.game)


if __name__ == '__main__':
    main()
