#!/usr/bin/env python3
"""First app pair and payload through a registered-key derper, in fresh Linux namespaces."""
import argparse
import base64
import contextlib
import ctypes
import datetime
import hashlib
import json
import os
from pathlib import Path
import re
import signal
import ssl
import subprocess as sp
import sys
import tempfile
import urllib.request
from typing import Any

HOST = 'relay.catflap.test'
SIZE = 512 * 1024
PREFIX = 'catflap-managed-pair-1.'


def check(condition, why):
    if not condition:
        raise RuntimeError(why)


def quiet(*args, data=None):
    result = sp.run(args, input=data, stdout=sp.DEVNULL, stderr=sp.DEVNULL, timeout=15)
    check(not result.returncode, 'namespace or fixture initialization failed: ' + Path(args[0]).name)


@contextlib.contextmanager
def child(cmd, interactive=False):
    proc = sp.Popen(cmd, stdin=sp.PIPE if interactive else sp.DEVNULL,
                    stdout=sp.PIPE if interactive else sp.DEVNULL, stderr=sp.DEVNULL)
    try:
        yield proc
    finally:
        if proc.returncode is None:
            proc.terminate()
        try:
            proc.wait(timeout=12)
        except sp.TimeoutExpired:
            proc.kill(); proc.wait()
            raise RuntimeError('child did not stop') from None
        finally:
            if proc.stdin is not None:
                proc.stdin.close()
            if proc.stdout is not None:
                proc.stdout.close()
        if not interactive:
            check(proc.returncode == 0, 'agent or supervisor did not exit cleanly')


@contextlib.contextmanager
def socket_creation(directory):
    # Install the watch before starting the process. Wait for a creation event rather than
    # repeatedly running CLI commands while the agent initializes its database and socket.
    libc = ctypes.CDLL(None, use_errno=True)
    fd = libc.inotify_init1(os.O_CLOEXEC)
    check(fd >= 0, 'inotify init failed')
    try:
        check(libc.inotify_add_watch(fd, bytes(directory), 0x100) >= 0, 'inotify watch failed')
        yield
        while not (directory / 'control.sock').is_socket():
            os.read(fd, 16384)
    finally:
        os.close(fd)


def run(root, binary, derper, supervisor, low_space):
    os.umask(0o077)
    os.environ.update(HOME=str(root), TMPDIR=str(root), CATFLAP_PLATFORM='off', NO_PROXY='*',
                      SSL_CERT_FILE=str(root / (HOST + '.crt')))
    (root / 'hosts').write_text('127.0.0.1 localhost ' + HOST + '\n::1 localhost\n')
    quiet('mount', '--bind', root / 'hosts', '/etc/hosts')
    quiet('nft', '-f', '-', data=b'add table inet managed_fixture\n'
          b'add chain inet managed_fixture out { type filter hook output priority 0; policy accept; }\n'
          b'add rule inet managed_fixture out meta l4proto udp counter drop\n')
    quiet('openssl', 'req', '-new', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1',
          '-subj', '/CN=' + HOST, '-addext', 'subjectAltName=DNS:' + HOST,
          '-keyout', root / (HOST + '.key'), '-out', os.environ['SSL_CERT_FILE'])
    tls = ssl.create_default_context(cafile=os.environ['SSL_CERT_FILE'])

    def counters():
        with urllib.request.urlopen('https://' + HOST + '/debug/vars', context=tls, timeout=3) as response:
            stats = json.load(response)['derp']
        return [stats[k] for k in ('bytes_received', 'bytes_sent')]

    def cmd(device, *args):
        return [binary, *args, '--data-dir', str(device)]

    def cli(device, *args, as_json=True, fail=None, raw=False, timeout=45) -> Any:
        # Commands, invites, digits, stdout and stderr stay private even on a timeout.
        args = [*args, '--json'] if as_json else list(args)
        result = sp.run(cmd(device, *args), stdin=sp.DEVNULL, capture_output=True, timeout=timeout)
        if fail is not None:
            check(result.returncode != 0 and fail in result.stdout + result.stderr, 'missing refusal: ' + args[0])
            return
        check(result.returncode == 0, 'CLI failed: ' + args[0])
        return json.loads(result.stdout) if as_json or raw else None

    def line(proc, pattern):
        while data := proc.stdout.readline():
            match = re.search(pattern, data.strip())
            if match:
                return match.group(1).decode()
        raise RuntimeError('expected interactive pairing step did not occur')

    a, b, c = devices = [root / letter for letter in 'abc']
    expiry = (datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(hours=1)).strftime('%Y-%m-%dT%H:%M:%SZ')
    registrations = []; keys = {}
    cli(a, 'relay-keys', '--enroll-pairing', as_json=False, fail=b'identity')
    for device in devices:
        cli(device, 'set-relay', HOST, as_json=False)
        old = cli(device, 'relay-keys', as_json=False, raw=True)
        keys[device] = public = cli(device, 'relay-keys', '--enroll-pairing', as_json=False, raw=True)
        check(set(old) == {'client', 'server'} and set(public) == set(old) | {'pairing'}
              and old.items() <= public.items() and len(set(public.values())) == 3
              and all(re.fullmatch(r'nodekey:[0-9a-f]{64}', k) for k in public.values()), 'public key contract')
        registrations += [f'entitlement {device.name} {expiry} 3 160']
        registrations += [f'register {device.name} {expiry} {key}' for key in public.values()]
    (root / 'policy').write_text('\n'.join(registrations) + '\n')
    quiet(supervisor, 'check', root / 'policy')
    with contextlib.ExitStack() as stack:
        stack.enter_context(child([supervisor, 'serve', '-state', root, '-derper', derper,
                                   '-hostname', HOST, '-listen', '127.0.0.1:443']))
        for d in devices:
            with socket_creation(d):
                stack.enter_context(child(cmd(d, 'agent')))
            check(cli(d, 'status')['paired_devices'] == 0, 'not a fresh identity')
        cli(a, 'relay-keys', '--enroll-pairing', as_json=False, fail=b'already running')
        cli(a, 'pair', 'start', fail=b'Managed pairing requires')
        legacy = 'catflap-pair-1.' + base64.urlsafe_b64encode(b'{"a":"unused","k":"unused"}').decode().rstrip('=')
        cli(b, 'pair', 'join', legacy, fail=b'Managed pairing requires')
        for d in (a, b):
            cli(d, 'inbox', '--set', str(d / 'inbox'))
        args = ['pair', 'start', '--recipient', keys[b]['pairing']]
        first = cli(a, *args)['code']
        cli(a, 'pair', 'decline')
        with child(cmd(a, *args), interactive=True) as owner:
            offered = line(owner, rb'^(catflap-managed-pair-1\..+)$')
            check(first != offered and offered.startswith(PREFIX + keys[b]['pairing'] + '.'), 'invitation not fresh or recipient-bound')
            cli(a, *args, fail=b'already in progress')
            cli(c, 'pair', 'join', offered, fail=b'registered public pairing key')
            # Even relabeling the public recipient cannot change the listener's allowlist.
            other = offered.replace(PREFIX + keys[b]['pairing'], PREFIX + keys[c]['pairing'], 1)
            cli(c, 'pair', 'join', other, as_json=False, fail=b'Cannot reach')
            cli(b, 'pair', 'join', first, as_json=False, fail=b'Cannot reach')
            check(cli(a, 'pair', 'status')['state'] == 'waiting', 'wrong key or stale PSK consumed invite')
            with child(cmd(b, 'pair', 'join', offered), interactive=True) as joiner:
                digits = rb'Both devices must show: ([0-9]{6})$'
                check(line(owner, digits) == line(joiner, digits), 'digits differed')
                assert owner.stdin is not None and joiner.stdin is not None
                owner.stdin.write(b'yes\n'); owner.stdin.flush()
                line(owner, rb'(Confirmed here)\. Waiting for the other device\.$')
                check(all(cli(d, 'status')['paired_devices'] == 0 for d in devices), 'one confirmation stored a device')
                joiner.stdin.write(b'yes\n'); joiner.stdin.flush()
                check(joiner.wait(timeout=95) == 0 and owner.wait(timeout=10) == 0, 'pair did not complete')
        check(all(cli(d, 'status')['paired_devices'] == 1 for d in (a, b)), 'app pair missing')
        cli(c, 'send', '--now', '--text', 'fixture', fail=b'No paired device')
        check(cli(c, 'status')['paired_devices'] == 0, 'registration created app pair')
        source = a / 'managed-first.bin'; source.write_bytes(os.urandom(SIZE))
        digest = hashlib.sha256(source.read_bytes()).hexdigest()
        peer_id = cli(b, 'status')['device_id']
        start = counters()
        check(cli(a, 'pair', 'check', peer_id)['state'] == 'ok', 'permanent authenticated Open failed')
        before = counters(); open_growth = [y-x for x, y in zip(start, before)]
        check(min(open_growth) > 0, 'Open not accounted for by relay')
        # Keep the real transfer flags in both runs. A 128 MiB tmpfs cannot meet the
        # receiver's 1 GiB reserve, even though Open and relay admission already work.
        fs = os.statvfs(b / 'inbox'); free = fs.f_bavail * fs.f_frsize
        check((free < 1024**3 + SIZE) == low_space, 'unexpected inbox capacity')
        result = sp.run(cmd(a, 'send', '--now', '--file', str(source), '--json'),
                        stdin=sp.DEVNULL, capture_output=True, timeout=85)
        sent = json.loads(result.stdout); after = counters()
        if result.returncode or low_space:
            row = sent.get('transfer') or sent
            status = row.get('status'); status = status if status in {'failed', 'waiting', 'unconfirmed', 'ok'} else 'other'
            error = {'The other device refused it: not enough free space there.': 'receiver_no_space',
                     'Cannot read that file.': 'source_unreadable', 'The file changed after it was queued.': 'source_changed',
                     'Transfer interrupted. Retry is available.': 'interrupted'}.get(sent.get('error'), 'other')
            print(json.dumps(dict(phase='first-managed-send', exit=result.returncode, status=status,
                                  error_class=error, keep=row.get('keep') is True, open_relay_increase=open_growth,
                                  inbox_free_bytes=free, low_space_witness=low_space)), flush=True)
            check(low_space and result.returncode == 1 and status == 'failed' and error == 'receiver_no_space',
                  'unexpected first send result')
            check(not (b / 'inbox' / source.name).exists(), 'unexpected low-space receipt')
            return
        check(sent.get('status') == 'ok' and sent.get('sha256') == digest, 'sender digest mismatch')
        rows = cli(b, 'history', '--search', source.name)
        check(len(rows) == 1 and rows[0].get('direction') == 'received' and rows[0].get('sha256') == digest, 'receiver history mismatch')
        received = Path(rows[0]['path']).resolve(strict=True)
        check(received.is_relative_to(b / 'inbox') and hashlib.sha256(received.read_bytes()).hexdigest() == digest, 'receiver file mismatch')
        growth = [y-x for x, y in zip(before, after)]
        check(min(growth) >= SIZE, 'relay did not account for the payload')
        # A new invitation must not overwrite the already-paired permanent identity either.
        duplicate = cli(a, *args)['code']
        cli(b, 'pair', 'join', duplicate, as_json=False, fail=b'broke the pairing protocol')
        check(all(cli(d, 'status')['paired_devices'] == 1 for d in (a, b)), 'duplicate changed pair count')
    print(json.dumps(dict(phase='fresh-managed', bytes=SIZE, sha256_match=True, relay_increase=growth,
                          registered_nodes=9, open_relay_increase=open_growth, clean_exit=True)))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('catflap', 'derper', 'supervisor'):
        parser.add_argument(name, type=Path)
    parser.add_argument('--low-space-witness', action='store_true', help='Prove receiver reserve refusal instead of delivery.')
    parser.add_argument('--inside', action='store_true', help=argparse.SUPPRESS)
    args = parser.parse_args()
    bins = [str(p.resolve(strict=True)) for p in (args.catflap, args.derper, args.supervisor)]
    if not args.inside:
        check(sys.platform.startswith('linux') and os.geteuid() != 0, 'run on Linux without sudo')
        env = {'PATH': os.environ['PATH'], 'LANG': 'C'}
        for ns in ('user', 'mnt', 'net'):
            env['OUTER_' + ns] = os.readlink('/proc/self/ns/' + ns)
        status = sp.run(['unshare', '--user', '--map-root-user', '--net', '--mount', '--propagation', 'private',
                         '--pid', '--fork', '--kill-child', '--mount-proc', sys.executable, __file__, *bins, '--inside',
                         *(['--low-space-witness'] if args.low_space_witness else [])], env=env, timeout=330)
        raise SystemExit(status.returncode)
    check(os.getpid() == 1 and os.getuid() == 0 and all(os.readlink('/proc/self/ns/' + ns) != os.environ['OUTER_' + ns]
          for ns in ('user', 'mnt', 'net')), 'isolation required')
    check([i['ifname'] for i in json.loads(sp.check_output(['ip', '-j', 'link']))] == ['lo'], 'unexpected interface')
    quiet('ip', 'link', 'set', 'lo', 'up')
    for af in ('-4', '-6'):
        check(not sp.check_output(['ip', af, 'route', 'show', 'default']).strip(), 'default route present')
    # Short private socket paths; scratch, trust, and keys vanish with this mount namespace.
    quiet('mount', '-t', 'tmpfs', '-o', 'mode=0700,size=' + ('128M' if args.low_space_witness else '2G'), 'tmpfs', '/tmp')
    def expired(*_):
        raise RuntimeError('fixture deadline reached')
    signal.signal(signal.SIGALRM, expired); signal.alarm(300)
    with tempfile.TemporaryDirectory(dir='/tmp') as scratch:
        run(Path(scratch), *bins, low_space=args.low_space_witness)


if __name__ == '__main__':
    try:
        main()
    except sp.TimeoutExpired:
        sys.exit('fixture subprocess timed out')  # TimeoutExpired includes the command, possibly an invite.
    except RuntimeError as exc:
        sys.exit(str(exc))  # Fixture diagnostics are fixed labels, never subprocess output.
    except Exception as exc:
        sys.exit('fixture setup or I/O failed: ' + type(exc).__name__)
