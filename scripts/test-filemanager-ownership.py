#!/usr/bin/env python3
"""Bounded, disposable installer ownership/refusal checks; no build or GUI.

Run unchanged before and after installer fixes. JSON contains metadata only.
Each case has private HOME/XDG and prefixes. Setup errors are not bug witnesses.
"""
import argparse
import ctypes
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
DROPINS = ('Thunar/sendto/catflap.desktop', 'nemo/actions/catflap.nemo_action',
           'file-manager/actions/catflap.desktop')
APP = 'io.github.yigityazicilar.Catflap'
DEVICES = [('Synthetic laptop', 'synthetic-device-1'), ('Synthetic desk', 'synthetic-device-2')]


def app_program(prefix):
    """The executable the installed agent names in what it writes (/proc/self/exe)."""
    program = os.path.realpath(Path(prefix)/'lib/catflap/catflap')
    assert re.fullmatch(r'[A-Za-z0-9/._+-]+', program), 'fixture prefix needs no Exec quoting'
    return program


def app_autostart(prefix):
    """Settings' autostart entry (Sources/CatflapLinux/Settings/Autostart.swift)."""
    return ('[Desktop Entry]\nType=Application\nName=Catflap\nComment=Send text and files between your own machines\n'
            f'Exec={app_program(prefix)} agent\nIcon={APP}\nTerminal=false\nNoDisplay=true\n'
            'X-GNOME-Autostart-enabled=true\nX-KDE-autostart-phase=2\n')


def service_menu(prefix, devices=DEVICES):
    """Dolphin's menu as the agent writes it (Sources/CatflapLinux/Actions/ServiceMenu.swift)."""
    program = app_program(prefix)
    names = [f'device{i}' for i in range(len(devices))] + ['choose']
    text = ('[Desktop Entry]\nType=Service\nName=Send with Catflap\nMimeType=all/all;\n'
            f'X-KDE-Submenu=Send with Catflap\nIcon={APP}\nActions=' + ';'.join(names) + ';\n')
    for index, (name, device) in enumerate(devices):
        text += f'\n[Desktop Action device{index}]\nName={name}\nIcon=computer\nExec={program} send --to {device} %f\n'
    return text + f'\n[Desktop Action choose]\nName=Choose in Catflap\u2026\nIcon={APP}\nExec={program} ui invoke attach %F\n'


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def verdict(result):
    return (bool(result['cases']) and all(c['passed'] for c in result['cases'])
            and not result['cleanup']['errors'] and not result['cleanup']['forced_live']
            and result['cleanup']['fixture_removed'])


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--binary', required=True)
    args = parser.parse_args()
    binary = Path(args.binary).resolve(strict=True)
    # Bash process substitutions can outlive the shell as short-lived zombies.
    # Adopt/reap only our descendants instead of treating killpg(0) as live-state proof.
    assert ctypes.CDLL(None).prctl(36, 1, 0, 0, 0) == 0, 'subreaper unavailable'
    os.umask(0o077)
    fixture = Path(tempfile.mkdtemp(prefix='fo', dir=os.environ.get('TMPDIR')))
    result = {'classification': 'disposable-installer-only', 'cases': [], 'commands': [],
              'cleanup': {'errors': [], 'forced_live': [], 'fixture_removed': False},
              'binary_sha256': digest(binary), 'installer_sha256': digest(ROOT/'packaging/linux/install.sh'),
              'test_sha256': digest(Path(__file__))}
    active = {}

    def check(condition, name, **facts):
        active['assertions'].append({'name': name, 'passed': bool(condition), **facts})
        if not condition:
            raise AssertionError(name)

    def command(env, cwd, arguments, category, expected=None):
        argv = ['bash', str(ROOT/'packaging/linux/install.sh'), *map(str, arguments)]
        child = subprocess.Popen(argv, cwd=cwd, env=env, stdout=subprocess.PIPE,
                                 stderr=subprocess.PIPE, start_new_session=True)
        row = {'case': active['name'], 'category': category, 'pid': child.pid, 'start_ticks': None,
               'timeout': False, 'reaped': False}
        result['commands'].append(row)
        try:
            try:
                row['start_ticks'] = int(Path(f'/proc/{child.pid}/stat').read_text().rsplit(')', 1)[1].split()[19])
            except FileNotFoundError:
                pass
            try:
                out, err = child.communicate(timeout=30)
            except subprocess.TimeoutExpired:
                row['timeout'] = True
                os.killpg(child.pid, signal.SIGTERM)
                try:
                    out, err = child.communicate(timeout=5)
                except subprocess.TimeoutExpired:
                    result['cleanup']['forced_live'].append(child.pid)
                    os.killpg(child.pid, signal.SIGKILL)
                    out, err = child.communicate(timeout=5)
            row.update(exit_code=child.returncode, reaped=True,
                       stdout_sha256=hashlib.sha256(out).hexdigest(), stderr_sha256=hashlib.sha256(err).hexdigest())
            check(not row['timeout'], category+'-bounded')
            if expected is not None:
                check(child.returncode == expected, category+'-status', expected=expected, actual=child.returncode)
            return child.returncode
        finally:
            if child.poll() is None:
                child.terminate()
                try:
                    child.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    result['cleanup']['forced_live'].append(child.pid)
                    os.killpg(child.pid, signal.SIGKILL)
                    child.wait(timeout=5)
            # Give exiting process substitutions a bounded drain and reap their
            # adopted zombies. A persistent group still fails teardown.
            row['orphan_reaps'] = []
            def group_drained(limit):
                deadline = time.monotonic() + limit
                while True:
                    while True:
                        try: pid, status = os.waitpid(-child.pid, os.WNOHANG)
                        except ChildProcessError: break
                        if not pid: break
                        row['orphan_reaps'].append({'pid': pid, 'status': status})
                    try: os.killpg(child.pid, 0)
                    except ProcessLookupError: return True
                    if time.monotonic() >= deadline: return False
                    time.sleep(.01)
            row['group_absent'] = group_drained(5)
            if not row['group_absent']:
                result['cleanup']['errors'].append('installer-group-leftover')
                os.killpg(child.pid, signal.SIGTERM)
                row['group_absent'] = group_drained(5)
                if not row['group_absent']:
                    result['cleanup']['forced_live'].append(child.pid)
                    os.killpg(child.pid, signal.SIGKILL)
                    row['group_absent'] = group_drained(5)

    def run_case(name, body):
        nonlocal active
        active = {'name': name, 'phase': 'setup', 'assertions': [], 'passed': False, 'failure': None}
        result['cases'].append(active)
        base = fixture/str(len(result['cases']))
        base.mkdir()
        env = {'PATH': '/usr/bin:/bin', 'CATFLAP_PLATFORM': 'off'}
        for key, short in [('HOME', 'h'), ('TMPDIR', 't'), ('XDG_CONFIG_HOME', 'c'),
                           ('XDG_DATA_HOME', 'd'), ('XDG_CACHE_HOME', 'k'), ('XDG_RUNTIME_DIR', 'r')]:
            (base/short).mkdir()
            env[key] = str(base/short)
        try:
            body(base, env)
            active['passed'] = True
        except BaseException as error:
            active['failure'] = {'type': type(error).__name__,
                                 'assertion': str(error) if isinstance(error, AssertionError) else None}

    def install(base, env, prefix, category='install', cwd=None, expect: int | None = 0, autostart=False):
        flags = [] if autostart else ['--no-autostart']
        return command(env, cwd or base, ['--prefix', prefix, '--binary', binary, *flags], category, expect)

    def uninstall(base, env, prefix, category='uninstall'):
        return command(env, base, ['--uninstall', '--prefix', prefix], category, 0)

    def entries(env):
        return [Path(env['XDG_DATA_HOME'])/p for p in DROPINS]

    def snapshot(paths):
        return [digest(p) if p.is_file() and not p.is_symlink() else None for p in paths]

    def cross(base, env, never=False):
        a, b = base/'a', base/'b'
        if not never:
            install(base, env, a, 'install-A')
        install(base, env, b, 'install-B')
        paths = entries(env)
        before = snapshot(paths)
        check(all(before), 'B-actions-present')
        # New canonical installs replace older canonical installs, not custom files.
        check(all(str(b/'bin/catflap') in p.read_text() for p in paths), 'B-current-owner')
        active['phase'] = 'deciding'
        uninstall(base, env, a, 'uninstall-A')
        after = snapshot(paths)
        check(before == after, 'other-owner-actions-preserved', before=before, after=after)
        check((b/'bin/catflap').is_file(), 'B-executable-preserved')
        uninstall(base, env, b, 'uninstall-B')
        check(all(not p.exists() for p in paths), 'selected-owner-actions-removed')

    def reinstall(base, env):
        a = base/'a'
        install(base, env, a)
        paths = entries(env); before = snapshot(paths)
        active['phase'] = 'deciding'
        install(base, env, a, 'reinstall')
        check(before == snapshot(paths), 'reinstall-in-place-identical')
        check(all((p.stat().st_mode & 0o777) == 0o644 for p in paths), 'action-modes-644')
        uninstall(base, env, a)
        check(all(not p.exists() for p in paths), 'owner-uninstall-removes-actions')

    def customized(base, env, existing=False):
        a = base/'a'; paths = entries(env)
        if existing:
            install(base, env, a)
        for p in paths:
            p.parent.mkdir(parents=True, exist_ok=True)
            if existing:
                with p.open('a') as stream:
                    stream.write('# user customization\n')
            else:
                p.write_text('synthetic foreign same-name entry\n')
        before = snapshot(paths)
        active['phase'] = 'deciding'
        install(base, env, a)
        check(before == snapshot(paths), 'same-name-install-preserves-content')
        uninstall(base, env, a)
        check(before == snapshot(paths), 'same-name-uninstall-preserves-content')

    def collision(base, env, kind):
        paths = entries(env); sentinels = []
        for i, p in enumerate(paths):
            p.parent.mkdir(parents=True, exist_ok=True)
            target = base/('foreign'+str(i))
            if kind == 'parent-symlink':
                target.mkdir(); p.parent.rmdir(); p.parent.symlink_to(target, target_is_directory=True)
                sentinel = target/p.name; sentinel.write_text('synthetic outside entry\n')
            elif kind == 'directory':
                p.mkdir(); sentinel = p/'sentinel'; sentinel.write_text('synthetic directory collision\n')
            else:
                target.write_text('synthetic symlink target\n'); p.symlink_to(target)
                sentinel = target
            sentinels.append(sentinel)
        before = [digest(p) for p in sentinels]
        active['phase'] = 'deciding'
        install(base, env, base/'a')
        check(before == [digest(p) for p in sentinels], 'collision-install-preserves-target')
        uninstall(base, env, base/'a')
        check(before == [digest(p) for p in sentinels], 'collision-uninstall-preserves-target')
        check(all(p.is_dir() if kind == 'directory' else p.parent.is_symlink() if kind == 'parent-symlink' else p.is_symlink() for p in paths), 'collision-object-preserved')

    def refusal(base, env, char, shape):
        bad = base/('bad'+char+'component'); bad.mkdir()
        cwd, option = base, str(bad/'local')
        effective = bad/'local'
        if shape == 'cwd':
            cwd, option = bad, 'local'
        elif shape == 'parent-link':
            (base/'alias').symlink_to(bad, target_is_directory=True)
            option = str(base/'alias/local')
        elif shape == 'executable-parent':
            effective = base/'local'; effective.mkdir()
            (effective/'bin').symlink_to(bad, target_is_directory=True)
            option = str(effective)
        active['phase'] = 'deciding'
        status = install(base, env, option, cwd=cwd, expect=None)
        no_payload = not (effective/'lib/catflap').exists() and all(not p.exists() for p in entries(env))
        check(status == 64 and no_payload, 'effective-prefix-refused-before-payload', actual_status=status, no_payload=no_payload)

    def foreign_uninstall(base, env):
        paths = entries(env)
        for p in paths:
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text('synthetic foreign same-name entry\n')
        before = snapshot(paths)
        active['phase'] = 'deciding'
        uninstall(base, env, base/'never-installed')
        check(before == snapshot(paths), 'foreign-uninstall-preserves-content')

    def relative_positive(base, env):
        cwd = base/'working space'; cwd.mkdir()
        real = base/'canonical'; real.mkdir()
        (cwd/'alias').symlink_to(real, target_is_directory=True)
        install(base, env, 'alias/local', cwd=cwd)
        before = snapshot(entries(env))
        active['phase'] = 'deciding'
        install(base, env, real/'local', 'same-canonical-prefix-reinstall')
        check(before == snapshot(entries(env)), 'canonical-alias-reinstall-identical')
        uninstall(base, env, real/'local')
        check(all(not p.exists() for p in entries(env)), 'canonical-owner-uninstall')

    def default_xdg(base, env):
        for key in ('XDG_DATA_HOME', 'XDG_CONFIG_HOME'):
            del env[key]
        command(env, base, ['--binary', binary, '--no-autostart'], 'default-install', 0)
        paths = [Path(env['HOME'])/'.local/share'/p for p in DROPINS]
        check(all(snapshot(paths)), 'default-actions-present')
        active['phase'] = 'deciding'
        command(env, base, ['--uninstall'], 'default-uninstall', 0)
        check(all(not p.exists() for p in paths), 'default-owner-uninstall')

    def object_identity(path):
        if not os.path.lexists(path):
            return {'kind': 'absent'}
        info = path.lstat()
        row = {'device': info.st_dev, 'inode': info.st_ino,
               'mode': oct(info.st_mode & 0o777)}
        if path.is_symlink():
            row.update(kind='symlink', target=os.readlink(path))
        elif path.is_file():
            row.update(kind='file', sha256=digest(path))
        else:
            row.update(kind='directory' if path.is_dir() else 'other')
        return row

    def xdg_symlink(base, env, operation, shape, ending='\n'):
        # Each case has its own root: an ordinary alias must not accidentally
        # mask the LF bug when dirname command substitution strips newlines.
        target = base/'target'; target.mkdir()
        safe_data = target if shape == 'root' else target/'data'
        safe_data.mkdir(exist_ok=True)
        env['XDG_DATA_HOME'] = str(safe_data)
        owner = base/'owner'
        if operation != 'create':
            install(base, env, owner, 'safe-seed-install')
            check(all(snapshot(entries(env))), 'recognized-seed-all-actions-present')
            check(all(str(owner/'bin/catflap') in p.read_text() for p in entries(env)),
                  'recognized-seed-selected-owner')
        sentinel = safe_data/'unrelated-sentinel'
        sentinel.write_bytes(b'synthetic unrelated XDG sentinel\n')
        alias = base/('alias'+ending)
        alias.symlink_to(target, target_is_directory=True)
        stripped = Path(str(alias).rstrip('\n'))
        if ending:
            check(not os.path.lexists(stripped), 'newline-stripped-alias-absent')
        env['XDG_DATA_HOME'] = str(alias if shape == 'root' else alias/'data')
        paths = entries(env)
        before = [object_identity(p) for p in paths]
        link_before = object_identity(alias); sentinel_before = object_identity(sentinel)
        check(all(p['kind'] == ('absent' if operation == 'create' else 'file') for p in before),
              'operation-precondition', before=before)
        active['phase'] = 'deciding'
        if operation == 'uninstall':
            uninstall(base, env, owner, 'symlink-uninstall')
        else:
            install(base, env, base/'replacement', 'symlink-'+operation)
        after = [object_identity(p) for p in paths]
        link_after = object_identity(alias); sentinel_after = object_identity(sentinel)
        # Save every action's outcome before raising, so one changed path does
        # not hide evidence for the other two actions.
        active['preservation'] = {
            'operation': operation, 'shape': shape, 'xdg_data_home': env['XDG_DATA_HOME'],
            'actions': [{'path': rel, 'before': a, 'after': b, 'preserved': a == b}
                        for rel, a, b in zip(DROPINS, before, after)],
            'symlink_before': link_before, 'symlink_after': link_after,
            'sentinel_before': sentinel_before, 'sentinel_after': sentinel_after,
            'stripped_alias_absent': not ending or not os.path.lexists(stripped)}
        check(link_before == link_after, 'ancestor-symlink-identity-preserved')
        check(sentinel_before == sentinel_after, 'unrelated-sentinel-preserved')
        check(not ending or not os.path.lexists(stripped), 'stripped-alias-still-absent')
        # The data folder's own ancestors are resolved (Fedora Atomic's /home -> var/home),
        # so the actions are managed in the real folder the link names, never beside it.
        real = [safe_data/rel for rel in DROPINS]
        if operation == 'uninstall':
            check(all(p['kind'] == 'absent' for p in after), 'symlink-uninstall-owner-actions-removed', after=after)
        else:
            check(all(p['kind'] == 'file' for p in after), 'symlink-'+operation+'-all-three-actions-written', after=after)
            check(all(str(base/'replacement'/'bin/catflap') in p.read_text() for p in real),
                  'symlink-'+operation+'-written-in-the-resolved-folder')
            if operation == 'replace':
                check(all(a != b for a, b in zip(before, after)), 'symlink-replace-all-three-actions-replaced')

    def real_xdg(base, env, shape):
        data = base/('real\n' if shape != 'ordinary' else 'real')
        if shape == 'ancestor':
            data = data/'data'
        data.mkdir(parents=True)
        env['XDG_DATA_HOME'] = str(data)
        a, b = base/'a', base/'b'
        sentinel = data/'unrelated'; sentinel.write_bytes(b'synthetic real-directory sentinel\n')
        before_sentinel = object_identity(sentinel)
        active['phase'] = 'deciding'
        install(base, env, a, 'real-xdg-create')
        paths = entries(env)
        check(all(snapshot(paths)), 'real-xdg-all-actions-created')
        before = snapshot(paths)
        install(base, env, b, 'real-xdg-replace')
        after = snapshot(paths)
        check(all(x and y and x != y for x,y in zip(before, after)), 'real-xdg-all-actions-replaced')
        check(all(str(b/'bin/catflap') in p.read_text() for p in paths), 'real-xdg-current-owner')
        uninstall(base, env, a, 'real-xdg-foreign-uninstall')
        check(after == snapshot(paths), 'real-xdg-foreign-owner-preserved')
        uninstall(base, env, b, 'real-xdg-owner-uninstall')
        check(all(not os.path.lexists(p) for p in paths), 'real-xdg-all-owner-actions-removed')
        check(before_sentinel == object_identity(sentinel), 'real-xdg-sentinel-preserved')

    def dangling_xdg(base, env, shape):
        target = base/'missing'
        if shape == 'direct':
            links = entries(env)
            for p in links:
                p.parent.mkdir(parents=True, exist_ok=True)
                p.symlink_to(target)
        else:
            alias = base/'dangling'; alias.symlink_to(target, target_is_directory=True)
            env['XDG_DATA_HOME'] = str(alias if shape == 'root' else alias/'data')
            links = [alias]
        before = [object_identity(p) for p in links]
        active['phase'] = 'deciding'
        install(base, env, base/'a', 'dangling-install')
        uninstall(base, env, base/'a', 'dangling-uninstall')
        check(before == [object_identity(p) for p in links], 'dangling-identities-preserved')
        check(not os.path.lexists(target), 'dangling-target-not-created')

    # The autostart entry and Dolphin's menu are shared by every prefix too, so they follow
    # the actions' rule: complete bytes rendered for the selected prefix, no links followed.
    def autostart_path(env):
        return Path(env['XDG_CONFIG_HOME'])/'autostart'/f'{APP}.desktop'

    def dolphin_path(env):
        return Path(env['XDG_DATA_HOME'])/'kio/servicemenus'/f'{APP}.desktop'

    def autostart_cross(base, env, never=False):
        a, b = base/'a', base/'b'
        if not never:
            install(base, env, a, 'install-A', autostart=True)
        install(base, env, b, 'install-B', autostart=True)
        path = autostart_path(env)
        check(path.is_file() and str(b/'bin/catflap') in path.read_text(), 'B-autostart-current-owner')
        before = object_identity(path)
        active['phase'] = 'deciding'
        uninstall(base, env, a, 'uninstall-A')
        check(before == object_identity(path), 'other-owner-autostart-preserved')
        uninstall(base, env, b, 'uninstall-B')
        check(not os.path.lexists(path), 'selected-owner-autostart-removed')

    def autostart_customized(base, env):
        a = base/'a'
        install(base, env, a, autostart=True)
        path = autostart_path(env)
        with path.open('a') as stream:
            stream.write('# user customization\n')
        before = object_identity(path)
        active['phase'] = 'deciding'
        install(base, env, a, 'reinstall', autostart=True)
        check(before == object_identity(path), 'customized-autostart-install-preserved')
        uninstall(base, env, a)
        check(before == object_identity(path), 'customized-autostart-uninstall-preserved')

    def app_written(base, env):
        # Entries the installed agent wrote itself: Settings' autostart switch and the
        # per-device Dolphin menu. Only their own prefix's uninstall removes them.
        a = base/'a'
        install(base, env, a)
        files = [(autostart_path(env), app_autostart(a)), (dolphin_path(env), service_menu(a))]
        for path, text in files:
            path.parent.mkdir(parents=True, exist_ok=True); path.write_text(text)
        before = [object_identity(p) for p, _ in files]
        active['phase'] = 'deciding'
        uninstall(base, env, base/'never-installed', 'foreign-uninstall')
        check(before == [object_identity(p) for p, _ in files], 'app-written-foreign-uninstall-preserved')
        install(base, env, base/'b', 'install-B')
        check(before == [object_identity(p) for p, _ in files], 'app-written-other-install-preserved')
        uninstall(base, env, a, 'owner-uninstall')
        check(all(not os.path.lexists(p) for p, _ in files), 'app-written-owner-uninstall-removed')

    def dolphin_foreign(base, env, kind):
        a = base/'a'
        install(base, env, a)
        path = dolphin_path(env); path.parent.mkdir(parents=True, exist_ok=True)
        if kind == 'other-prefix':
            other = base/'b'; install(base, env, other, 'install-B')
            path.write_text(service_menu(other))
        elif kind == 'customized':
            path.write_text(service_menu(a) + '# user customization\n')
        else:
            path.write_text('synthetic foreign same-name menu\n')
        before = object_identity(path)
        active['phase'] = 'deciding'
        uninstall(base, env, a)
        check(before == object_identity(path), 'dolphin-'+kind+'-preserved')

    def shared_symlink(base, env, which, shape):
        a = base/'a'
        path = autostart_path(env) if which == 'autostart' else dolphin_path(env)
        outside = base/'outside'; outside.mkdir()
        owned = app_autostart if which == 'autostart' else service_menu
        if shape == 'parent-symlink':
            path.parent.parent.mkdir(parents=True, exist_ok=True)
            path.parent.symlink_to(outside, target_is_directory=True)
            sentinel = outside/path.name
            link = path.parent
        else:
            path.parent.mkdir(parents=True, exist_ok=True)
            sentinel = outside/'target.desktop'
            path.symlink_to(sentinel)
            link = path
        install(base, env, a, 'seed-install')
        # The link's target holds exactly what this prefix would own, so only the link
        # itself can be what keeps the installer from writing or removing it.
        sentinel.write_text(owned(a))
        before = [object_identity(link), object_identity(sentinel)]
        active['phase'] = 'deciding'
        install(base, env, a, 'symlink-install', autostart=True)
        check(before == [object_identity(link), object_identity(sentinel)], which+'-'+shape+'-install-preserved')
        uninstall(base, env, a)
        check(before == [object_identity(link), object_identity(sentinel)], which+'-'+shape+'-uninstall-preserved')

    try:
        run_case('autostart-cross-prefix', lambda b,e: autostart_cross(b,e))
        run_case('autostart-never-installed-prefix', lambda b,e: autostart_cross(b,e,True))
        run_case('autostart-customized', autostart_customized)
        run_case('app-written-autostart-and-dolphin', app_written)
        for kind in ('other-prefix', 'customized', 'foreign'):
            run_case('dolphin-'+kind, lambda b,e,k=kind: dolphin_foreign(b,e,k))
        for which in ('autostart', 'dolphin'):
            for shape in ('symlink', 'parent-symlink'):
                run_case(which+'-'+shape, lambda b,e,w=which,s=shape: shared_symlink(b,e,w,s))
        run_case('cross-prefix', lambda b,e: cross(b,e))
        run_case('never-installed-prefix', lambda b,e: cross(b,e,True))
        run_case('same-prefix-reinstall', reinstall)
        run_case('relative-safe-symlink-prefix', relative_positive)
        run_case('default-xdg', default_xdg)
        run_case('foreign-uninstall', foreign_uninstall)
        run_case('foreign-same-name', customized)
        run_case('customized-owned-entry', lambda b,e: customized(b,e,True))
        for kind in ('symlink', 'parent-symlink', 'directory'):
            run_case('collision-'+kind, lambda b,e,k=kind: collision(b,e,k))
        for label, char in [('percent','%'), ('tab','\t'), ('newline','\n'), ('carriage-return','\r')]:
            for shape in ('cwd', 'parent-link', 'executable-parent', 'raw'):
                run_case('refusal-'+label+'-'+shape, lambda b,e,c=char,s=shape: refusal(b,e,c,s))
        for shape in ('root', 'ancestor'):
            for operation in ('create', 'replace', 'uninstall'):
                run_case('terminal-LF-symlink-'+shape+'-'+operation,
                         lambda b,e,o=operation,s=shape: xdg_symlink(b,e,o,s))
                run_case('ordinary-symlink-'+shape+'-'+operation,
                         lambda b,e,o=operation,s=shape: xdg_symlink(b,e,o,s,''))
        for shape in ('ordinary', 'root', 'ancestor'):
            run_case('real-xdg-'+shape, lambda b,e,s=shape: real_xdg(b,e,s))
        for shape in ('direct', 'root', 'ancestor'):
            run_case('dangling-xdg-'+shape, lambda b,e,s=shape: dangling_xdg(b,e,s))
    finally:
        try:
            shutil.rmtree(fixture)
        except BaseException as error:
            result['cleanup']['errors'].append(type(error).__name__)
        result['cleanup']['fixture_removed'] = not fixture.exists()
    result['passed'] = verdict(result)
    result['case_count'] = len(result['cases'])
    result['command_count'] = len(result['commands'])
    print(json.dumps(result, indent=2))
    return 0 if result['passed'] else 1


if __name__ == '__main__':
    raise SystemExit(main())
