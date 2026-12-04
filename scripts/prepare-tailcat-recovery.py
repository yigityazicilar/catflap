#!/usr/bin/env python3
"""Prepare a local recovery kit from the audited pin and already cached Go modules.

Usage: python3 scripts/prepare-tailcat-recovery.py NEW_DIRECTORY GO_MOD_CACHE [...]
No network access, no credentials, no copying working-tree files. A cold build is
still required: cache contents alone are not proof of a usable recovery kit.
"""
import argparse
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess

ROOT = Path(__file__).resolve().parents[1]


def run(*args, binary=False):
    return subprocess.check_output(args, text=not binary, timeout=120)


def go_escape(s):
    # Go module proxy encoding is case-insensitive-filesystem safe.
    return ''.join('!' + c.lower() if 'A' <= c <= 'Z' else c for c in s)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('destination', type=Path)
    parser.add_argument('module_caches', type=Path, nargs='+')
    parser.add_argument('--upstream', type=Path, default=ROOT / '.build/tailcat-src')
    args = parser.parse_args()
    builder = ROOT / 'scripts/build-libtailcat.sh'
    pins = re.findall(r'^commit=([a-f0-9]{40})$', builder.read_text(), re.M)
    if len(pins) != 1:
        parser.error('expected exactly one full tailcat commit pin in build-libtailcat.sh')
    pin = pins[0]
    original = args.upstream.resolve(strict=True)
    caches = [(p / 'cache/download').resolve(strict=True) for p in args.module_caches]
    kit = args.destination.absolute()
    if kit.exists() or kit.is_symlink():
        parser.error('destination must be new; refusing to overwrite a backup')
    kit.mkdir(mode=0o700)
    # A failed or interrupted run deliberately has no manifest; never accept a partial kit.
    mirror = kit / 'tailcat.git'
    run('git', 'init', '--quiet', '--bare', str(mirror))
    run('git', '-C', str(mirror), '-c', 'protocol.allow=never', '-c', 'protocol.file.allow=always',
        'fetch', '--quiet', '--no-tags', '--depth=1', original.as_uri(), pin + ':refs/heads/pinned')
    run('git', '-C', str(mirror), 'symbolic-ref', 'HEAD', 'refs/heads/pinned')
    run('git', '-C', str(mirror), 'fsck', '--full', '--no-dangling')
    if run('git', '-C', str(mirror), 'rev-parse', 'HEAD').strip() != pin:
        raise RuntimeError('recovery mirror does not contain the build pin')
    sums = run('git', '-C', str(mirror), 'show', pin + ':go.sum')
    proxy = kit / 'proxy'; proxy.mkdir()
    files = {}
    def save(src, dest):
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(src, dest)
        files[str(dest.relative_to(kit))] = hashlib.sha256(dest.read_bytes()).hexdigest()
    for module, version in sorted({(m, v.removesuffix('/go.mod')) for m,v,_ in (line.split() for line in sums.splitlines() if line)}):
        if not module or any(part in ('', '.', '..') for part in module.split('/')) or '/' in version or not re.fullmatch(r'v[0-9][A-Za-z0-9.+~-]*', version):
            raise ValueError('unexpected module path or version in pinned go.sum')
        prefix = Path(go_escape(module)) / '@v'
        for ext in ('.info', '.mod', '.zip'):
            rel = prefix / (go_escape(version) + ext)
            for cache in caches:
                file = cache / rel
                if file.is_file() and not file.is_symlink() and file.resolve().is_relative_to(cache):
                    save(file, proxy / rel); break
    for rel in ('scripts/build-libtailcat.sh', 'Sources/CTailcat/tailcat.h', 'LICENSE', 'vendor/tailcat/LICENSE'):
        save(ROOT / rel, kit / 'catflap' / rel)
    licensing = run('git', '-C', str(mirror), 'show', pin + ':LICENSE', binary=True)
    if licensing != (kit/'catflap/vendor/tailcat/LICENSE').read_bytes():
        raise RuntimeError('vendored notice does not match the pinned source')
    manifest = {'format':1, 'tailcat_commit':pin, 'tailcat_tree':run('git','-C',str(mirror),'rev-parse','HEAD^{tree}').strip(),
                'mirror_scope':'pinned commit and tree; not full upstream history', 'files_sha256':files,
                'scope':'locally available module data for versions in pinned go.sum; verify each target by cold offline rebuild'}
    (kit/'manifest.json').write_text(json.dumps(manifest, sort_keys=True, indent=2)+'\n')
    print(f'Created {kit}; pinned {pin}; {len(files)} hashed files outside Git. Cold restore still required.')


if __name__ == '__main__':
    main()
