#!/usr/bin/env python3
"""Reject Valve game payloads, personal signing data, and credentials in Git.

Mirrors the publication boundary enforced across the Switch/Halo iOS port repos:
blocks game archives/binaries (.vpk/.bsp/.so/.dll/.asi/.sav/.ipa), signing
material (.mobileprovision/.p12/.p8/.pem/_CodeSignature), local configs,
personal paths, device UDIDs, and tokens across the working tree, staged index,
and reachable commit history.
"""
from __future__ import annotations

import argparse
import hashlib
from pathlib import Path, PurePosixPath
import re
import subprocess

ROOT = Path(__file__).resolve().parents[1]

ALLOWED_DOC_IMAGES = {
    'docs/images/iphone-ingame.jpg',
    'docs/images/iphone-menu.jpg',
}

FORBIDDEN_SUFFIXES = {
    '.vpk', '.bsp', '.vtf', '.vmt', '.mdl', '.wav', '.mp3', '.bik', '.sav',
    '.so', '.dll', '.asi', '.mix', '.flt', '.dylib', '.a', '.ipa', '.icns',
    '.car', '.metallib', '.air', '.spv', '.log',
    '.key', '.keys', '.pem', '.p12', '.p8', '.pfx', '.cer',
    '.mobileprovision', '.provisionprofile',
    '.png', '.jpg', '.jpeg',
}

FORBIDDEN_TOP_DIRS = {'build', 'deps', 'dist', 'debian-i386'}
FORBIDDEN_PARTS = {
    '_CodeSignature', 'DerivedData', 'node_modules', '.venv',
    'portal2-userdata', 'hl2-userdata', 'portal-userdata', 'l4d2-userdata',
}

FORBIDDEN_EXACT = {
    'config/local.json',
}

PLACEHOLDER_USER_PATHS = {
    b'/Users/u/',
    b'/Users/me/',
    b'/Users/you/',
    b'/Users/yourname/',
    b'/Users/user/',
}

# Synthetic devicectl parser test fixtures from upstream tests/test_setup_sh.py (by SHA-256).
UPSTREAM_TEST_UDID_HASHES = {
    '6eca9f87a219fcd545447794d6725383881f1b337f4dda13d5e97e553741f4b5',
    'ad86a68087baa6259dff200c7b292d5bd569b5bdb0918e9dfec91a716bfada83',
}

CREDENTIAL_PATTERNS = [
    ('GitHub credential', re.compile(rb'gh[opsu]_[A-Za-z0-9]{24,}')),
    ('AWS access identifier', re.compile(rb'AKIA[A-Z0-9]{16}')),
    ('private key', re.compile(rb'-----BEGIN (?:RSA |EC |OPENSSH )?PRIVATE KEY-----')),
]
USER_PATH_RE = re.compile(rb'/Users/[A-Za-z0-9_.-]+/')
UDID_RE = re.compile(rb'00008[0-9]{3}-[0-9A-Fa-f]{16}')


def violations(name: str, data: bytes, symlink: bool = False) -> list[str]:
    """Check candidate bytes without ever printing sensitive values."""
    path = PurePosixPath(name)
    found: list[str] = []
    if symlink:
        found.append('symlink needs explicit publication review')
    if name in FORBIDDEN_EXACT:
        found.append('private local configuration file')
    if name in ALLOWED_DOC_IMAGES:
        return found
    if path.suffix.lower() in FORBIDDEN_SUFFIXES or any(p.endswith('.app') for p in path.parts):
        found.append('forbidden payload/signing/output extension')
    if (path.parts and path.parts[0] in FORBIDDEN_TOP_DIRS) or any(p in FORBIDDEN_PARTS for p in path.parts):
        found.append('private or generated build path')
    if b'\0' in data:
        found.append('binary payload in source-only repository')
    for label, pattern in CREDENTIAL_PATTERNS:
        if pattern.search(data):
            found.append(label)
    for match in USER_PATH_RE.finditer(data):
        if match.group(0) not in PLACEHOLDER_USER_PATHS:
            found.append('personal absolute path')
            break
    for match in UDID_RE.finditer(data):
        if name == 'tests/test_setup_sh.py' and hashlib.sha256(match.group(0)).hexdigest() in UPSTREAM_TEST_UDID_HASHES:
            continue
        found.append('physical device identifier')
        break
    return found


def git(*args: str) -> bytes:
    return subprocess.check_output(['git', '-C', str(ROOT), *args])


def audit_current() -> tuple[int, list[tuple[str, str]]]:
    paths = set(git('ls-files', '-z', '--cached', '--others', '--exclude-standard').split(b'\0'))
    errors: list[tuple[str, str]] = []
    for raw in sorted(paths - {b''}):
        name = raw.decode()
        path = ROOT / name
        if not path.exists() and not path.is_symlink():
            continue
        data = str(path.readlink()).encode() if path.is_symlink() else path.read_bytes()
        errors += [(name, issue) for issue in violations(name, data, path.is_symlink())]
    return len(paths - {b''}), errors


def audit_staged() -> tuple[int, list[tuple[str, str]]]:
    errors: list[tuple[str, str]] = []
    count = 0
    for entry in git('ls-files', '--stage', '-z').split(b'\0'):
        if not entry:
            continue
        info, raw_name = entry.split(b'\t', 1)
        mode, oid, stage = info.split()
        name = raw_name.decode()
        count += 1
        if stage != b'0' or mode not in (b'100644', b'100755', b'120000'):
            errors.append((name, 'unmerged or non-blob index member'))
            continue
        data = git('cat-file', 'blob', oid.decode())
        errors += [(name, issue) for issue in violations(name, data, mode == b'120000')]
    return count, errors


def audit_history(rev_range: str = 'HEAD') -> tuple[int, list[tuple[str, str]]]:
    errors: list[tuple[str, str]] = []
    seen: set[tuple[bytes, bytes]] = set()
    count = 0
    for revision in git('rev-list', rev_range).decode().splitlines():
        for entry in git('ls-tree', '-r', '-z', revision).split(b'\0'):
            if not entry:
                continue
            info, name = entry.split(b'\t', 1)
            mode, kind, oid = info.split()
            if kind != b'blob':
                errors.append((name.decode(), 'non-blob repository member'))
                continue
            key = (name, oid)
            if key in seen:
                continue
            seen.add(key)
            count += 1
            data = git('cat-file', 'blob', oid.decode())
            errors += [(name.decode(), issue) for issue in violations(name.decode(), data, mode == b'120000')]
    return count, errors


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--staged', action='store_true', help='also scan exact staged index blobs')
    parser.add_argument('--history', nargs='?', const='--all', default=None,
                        help='also scan reachable commits (default: --all, or pass a rev range like origin/main..HEAD)')
    args = parser.parse_args()
    count, errors = audit_current()
    if args.staged:
        c, e = audit_staged()
        count += c
        errors += e
    if args.history:
        c, e = audit_history(args.history)
        count += c
        errors += e
    for name, issue in sorted(set(errors)):
        print(f'REJECT {name}: {issue}')
    if errors:
        raise SystemExit(1)
    print(f'Publication audit passed: {count} source candidates/blob versions checked')


if __name__ == '__main__':
    main()
