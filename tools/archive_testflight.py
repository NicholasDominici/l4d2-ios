#!/usr/bin/env python3
"""Package build/l4d2/ios/device/Left4Dead2.app into an Xcode .xcarchive and
optionally upload it to App Store Connect / TestFlight via xcodebuild.

Always forces GM Xcode (/Applications/Xcode.app) unless DEVELOPER_DIR is already
pointed at a non-beta Xcode, compiles an opaque 1024x1024 Assets.car via actool,
generates l4d2.dSYM, populates all DT* / Info.plist metadata Apple requires, and
copies the archive into ~/Library/Developer/Xcode/Archives/<YYYY-MM-DD>/.
"""
import argparse
import datetime
import json
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def gm_env():
    env = dict(os.environ)
    gm = Path('/Applications/Xcode.app/Contents/Developer')
    if gm.is_dir():
        env['DEVELOPER_DIR'] = str(gm)
    return env


def run(cmd, env, **kwargs):
    print('+', ' '.join(str(c) for c in cmd), flush=True)
    return subprocess.run(cmd, env=env, check=True, **kwargs)


def make_opaque_1024_icon(src_png: Path, dst_png: Path):
    """Flatten source icon PNG onto opaque dark background at 1024x1024 (no alpha)."""
    try:
        from PIL import Image
        im = Image.open(src_png).convert('RGBA').resize((1024, 1024), Image.Resampling.LANCZOS)
        bg = Image.new('RGBA', (1024, 1024), (14, 11, 11, 255))
        flat = Image.alpha_composite(bg, im).convert('RGB')
        flat.save(dst_png, format='PNG')
        return
    except ImportError:
        pass
    # Fallback using macOS sips (convert through lossless-quality JPEG to guarantee zero alpha)
    with tempfile.TemporaryDirectory() as tmp:
        jpg = Path(tmp) / 'flat.jpg'
        subprocess.run(['sips', '-z', '1024', '1024', '-s', 'format', 'jpeg', '-s', 'formatOptions', '100',
                        str(src_png), '--out', str(jpg)], check=True, capture_output=True)
        subprocess.run(['sips', '-s', 'format', 'png', str(jpg), '--out', str(dst_png)],
                       check=True, capture_output=True)


def compile_assets_car(app: Path, icon_png: Path, env: dict):
    with tempfile.TemporaryDirectory() as tmp:
        tmp_path = Path(tmp)
        xcassets = tmp_path / 'Assets.xcassets'
        iconset = xcassets / 'AppIcon.appiconset'
        iconset.mkdir(parents=True)
        (xcassets / 'Contents.json').write_text(json.dumps({
            'info': {'author': 'xcode', 'version': 1}
        }))
        opaque_1024 = iconset / 'AppIcon-1024.png'
        make_opaque_1024_icon(icon_png, opaque_1024)
        (iconset / 'Contents.json').write_text(json.dumps({
            'images': [{
                'filename': 'AppIcon-1024.png',
                'idiom': 'universal',
                'platform': 'ios',
                'size': '1024x1024',
            }],
            'info': {'author': 'xcode', 'version': 1},
        }, indent=2))
        partial_plist = tmp_path / 'assetcatalog_generated_info.plist'
        # Remove old loose icon files so actool generates clean canonical ones + Assets.car
        for old in app.glob('AppIcon*.png'):
            old.unlink()
        run([
            'xcrun', 'actool', str(xcassets),
            '--compile', str(app),
            '--output-format', 'human-readable-text',
            '--notices', '--warnings',
            '--app-icon', 'AppIcon',
            '--output-partial-info-plist', str(partial_plist),
            '--platform', 'iphoneos',
            '--minimum-deployment-target', '17.0',
            '--target-device', 'iphone',
            '--target-device', 'ipad',
            '--compress-pngs',
        ], env=env)
        return plistlib.loads(partial_plist.read_bytes()) if partial_plist.is_file() else {}


def xcode_dt_metadata(env: dict):
    xcode_app = Path(env['DEVELOPER_DIR']).parent.parent
    xcode_plist = plistlib.loads((xcode_app / 'Contents/Info.plist').read_bytes())
    ver_out = subprocess.check_output(['xcodebuild', '-version'], env=env, text=True)
    dt_xcode_build = xcode_plist.get('DTXcodeBuild', '')
    for line in ver_out.splitlines():
        if line.startswith('Build version '):
            dt_xcode_build = line.split()[-1].strip()
    sdk_ver = subprocess.check_output(
        ['xcrun', '--sdk', 'iphoneos', '--show-sdk-version'], env=env, text=True
    ).strip()
    sdk_build = subprocess.check_output(
        ['xcrun', '--sdk', 'iphoneos', '--show-sdk-build-version'], env=env, text=True
    ).strip()
    os_build = subprocess.check_output(['sw_vers', '-buildVersion'], text=True).strip()
    return {
        'BuildMachineOSBuild': os_build,
        'DTCompiler': 'com.apple.compilers.llvm.clang.1_0',
        'DTPlatformBuild': sdk_build,
        'DTPlatformName': 'iphoneos',
        'DTPlatformVersion': sdk_ver,
        'DTSDKBuild': sdk_build,
        'DTSDKName': f'iphoneos{sdk_ver}',
        'DTXcode': str(xcode_plist.get('DTXcode', '2720')),
        'DTXcodeBuild': dt_xcode_build,
    }


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('--app', type=Path, default=ROOT / 'build/l4d2/ios/device/Left4Dead2.app')
    ap.add_argument('--version', default='1.0')
    ap.add_argument('--build', default='1')
    ap.add_argument('--team', default=os.environ.get('APPLE_TEAM_ID', ''),
                    help='Apple Developer Team ID (or set APPLE_TEAM_ID)')
    ap.add_argument('--upload', action='store_true', help='Export and upload to App Store Connect')
    ap.add_argument('--export-only', action='store_true', help='Export App Store IPA locally without uploading')
    args = ap.parse_args()
    if (args.upload or args.export_only) and not args.team:
        sys.exit('Pass --team <TEAM_ID> or set APPLE_TEAM_ID for App Store Connect export/upload')

    env = gm_env()
    src_app = args.app.resolve()
    if not (src_app / 'Info.plist').is_file():
        sys.exit(f'App bundle missing: {src_app}')

    today = datetime.date.today().strftime('%Y-%m-%d')
    archive_dir = ROOT / 'build/l4d2/ios/Left4Dead2.xcarchive'
    if archive_dir.exists():
        shutil.rmtree(archive_dir)
    products_apps = archive_dir / 'Products/Applications'
    dsyms_dir = archive_dir / 'dSYMs'
    products_apps.mkdir(parents=True)
    dsyms_dir.mkdir(parents=True)

    dst_app = products_apps / src_app.name
    shutil.copytree(src_app, dst_app, symlinks=True)

    # Ensure syslibs files are non-executable plain data files
    syslibs = dst_app / 'syslibs'
    if syslibs.is_dir():
        for f in syslibs.iterdir():
            if f.is_file():
                os.chmod(f, 0o644)

    # Compile Assets.car with opaque 1024x1024 icon
    icon_candidates = [
        ROOT / 'build/l4d2/ios/device/icon/game.iconset/icon_512x512.png',
        dst_app / 'AppIcon60x60@3x.png',
    ]
    icon_src = next((p for p in icon_candidates if p.is_file()), None)
    if not icon_src:
        sys.exit('Could not locate source icon PNG to build Assets.car')
    icon_plist = compile_assets_car(dst_app, icon_src, env)

    # Update Info.plist with version, build, DT* keys, and compiled icon info
    info_path = dst_app / 'Info.plist'
    info = plistlib.loads(info_path.read_bytes())
    info.update(xcode_dt_metadata(env))
    info.update(icon_plist)
    info['CFBundleShortVersionString'] = args.version
    info['CFBundleVersion'] = args.build
    info['ITSAppUsesNonExemptEncryption'] = False
    info_path.write_bytes(plistlib.dumps(info, fmt=plistlib.FMT_BINARY))

    # Generate dSYM before signing
    exe_name = info['CFBundleExecutable']
    run(['dsymutil', str(dst_app / exe_name), '-o', str(dsyms_dir / f'{exe_name}.dSYM')], env=env)

    # Sign the archived .app with the Development signing profile & entitlements
    run([sys.executable, str(ROOT / 'ios/signing/sign.py'), str(dst_app)], env=env)

    # Inspect signing identity from codesign
    cs_out = subprocess.check_output(['codesign', '-dv', str(dst_app)], stderr=subprocess.STDOUT, text=True)
    signing_id = ''
    for line in cs_out.splitlines():
        if line.startswith('Authority=Apple Development:'):
            signing_id = line.split('=', 1)[1].strip()
            break

    archive_info = {
        'ApplicationProperties': {
            'ApplicationPath': f'Applications/{dst_app.name}',
            'Architectures': ['arm64'],
            'CFBundleIdentifier': info['CFBundleIdentifier'],
            'CFBundleShortVersionString': args.version,
            'CFBundleVersion': args.build,
            'SigningIdentity': signing_id,
            'Team': args.team,
        },
        'ArchiveVersion': 2,
        'CreationDate': datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None),
        'Name': 'Left4Dead2',
        'SchemeName': 'Left4Dead2',
    }
    (archive_dir / 'Info.plist').write_bytes(plistlib.dumps(archive_info))

    # Copy into Xcode Organizer's Archives directory too
    xcode_archives = Path.home() / 'Library/Developer/Xcode/Archives' / today
    xcode_archives.mkdir(parents=True, exist_ok=True)
    xcode_archive_dst = xcode_archives / 'Left4Dead2.xcarchive'
    if xcode_archive_dst.exists():
        shutil.rmtree(xcode_archive_dst)
    shutil.copytree(archive_dir, xcode_archive_dst, symlinks=True)
    print(f'Archive ready: {archive_dir}')
    print(f'Organizer copy: {xcode_archive_dst}')

    if args.upload or args.export_only:
        export_opts_path = ROOT / 'build/l4d2/ios/ExportOptions.plist'
        export_opts = {
            'method': 'app-store-connect',
            'destination': 'upload' if args.upload else 'export',
            'signingStyle': 'automatic',
            'teamID': args.team,
            'uploadSymbols': True,
            'manageAppVersionAndBuildNumber': False,
        }
        export_opts_path.write_bytes(plistlib.dumps(export_opts))
        export_out = ROOT / 'build/l4d2/ios/testflight-export'
        if export_out.exists():
            shutil.rmtree(export_out)
        export_out.mkdir(parents=True)
        run([
            'xcodebuild', '-exportArchive',
            '-archivePath', str(xcode_archive_dst),
            '-exportOptionsPlist', str(export_opts_path),
            '-exportPath', str(export_out),
            '-allowProvisioningUpdates',
        ], env=env)


if __name__ == '__main__':
    main()
