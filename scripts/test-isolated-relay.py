#!/usr/bin/env python3
"""Linux CLI transfer through a real DERP server. No host routes, DNS or trust changes."""
import argparse
import contextlib
from datetime import datetime, timedelta, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import signal
import socket
import ssl
import subprocess as sp
import sys
import tempfile
import time
from typing import Any
import urllib.request

HOST = 'relay.catflap.test'
REPLACEMENT = 'replacement.catflap.test'
SIZE = 512 * 1024


def check(ok, why):
    if not ok:
        raise RuntimeError(why)


def wait(fn, seconds, why):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        result = fn()
        if result:
            return result
        time.sleep(.1)
    raise RuntimeError(why)


def quiet(*args, data=None):
    sp.run(args, input=data, check=True, stdout=sp.DEVNULL, stderr=sp.DEVNULL, timeout=15)


@contextlib.contextmanager
def child(args, agent=False, expected=None):
    # Report only known safe startup errors, never raw transport logs or credentials.
    log = tempfile.TemporaryFile()
    proc = sp.Popen(args, stdin=sp.DEVNULL, stdout=sp.DEVNULL, stderr=log)
    try:
        yield proc
    finally:
        if proc.poll() is None:
            proc.terminate()
        try:
            status = proc.wait(timeout=12)
        except sp.TimeoutExpired:
            proc.kill()
            proc.wait()
            raise RuntimeError('fixture child did not stop on TERM') from None
        log.seek(0); output = log.read(8192); log.close()
        errors = (b'Cannot access the device identity.', b'Cannot access the local store.', b'Data path must be an owner-controlled directory or regular file.', b'Cannot reach the agent control channel.', b'An agent is already running for this data directory.', b'Fatal error', b'Signal 11')
        diagnostics = [e.decode() for e in errors if e in output]
        check(status in (expected or ((0,) if agent else (0, -signal.SIGTERM))), f'abnormal fixture child exit {status}: {diagnostics}')


def fixture(root, binary, derper, managed):
    # These operations must never touch an existing namespace (even in a CI container).
    check(os.getpid() == 1 and os.getuid() == 0, 'not namespace init')
    for name in ('net', 'mnt', 'user'):
        check(os.readlink('/proc/self/ns/' + name) != os.environ['CATFLAP_OUTER_' + name], 'namespace unchanged: ' + name)

    check([i['ifname'] for i in json.loads(sp.check_output(['ip', '-j', 'link']))] == ['lo'], 'unexpected interface')
    quiet('ip', 'link', 'set', 'lo', 'up')
    for af in ('-4', '-6'):
        check(not sp.check_output(['ip', af, 'route', 'show', 'default']).strip(), 'default route present')
    (root / 'hosts').write_text(f'127.0.0.1 localhost {HOST}\n127.0.0.2 {REPLACEMENT}\n::1 localhost\n')
    quiet('mount', '--bind', str(root / 'hosts'), '/etc/hosts')
    quiet('nft', '-f', '-', data=(b'add table inet relay_fixture\n'
                                 b'add chain inet relay_fixture out { type filter hook output priority 0; policy accept; }\n'
                                 b'add rule inet relay_fixture out meta l4proto udp counter drop\n'))
    for key in list(os.environ):
        if key.lower().endswith('_proxy') or key.startswith(('CATFLAP_', 'XDG_', 'TS_')) or key in ('DISPLAY','WAYLAND_DISPLAY','DBUS_SESSION_BUS_ADDRESS'):
            os.environ.pop(key)
    os.environ.update(HOME=str(root), CATFLAP_PLATFORM='off', SSL_CERT_FILE=str(root / 'trust.pem'), NO_PROXY='*')
    for host in (HOST, REPLACEMENT):
        quiet('openssl', 'req', '-new', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1', '-subj', '/CN=' + host,
              '-addext', 'subjectAltName=DNS:' + host, '-keyout', str(root / (host + '.key')), '-out', str(root / (host + '.crt')))
    (root / 'trust.pem').write_bytes(b''.join((root / (h + '.crt')).read_bytes() for h in (HOST, REPLACEMENT)))
    tls = ssl.create_default_context(cafile=os.environ['SSL_CERT_FILE'])

    def counters(host):
        try:
            with urllib.request.urlopen('https://' + host + '/debug/vars', context=tls, timeout=2) as response:
                table = json.load(response)['derp']
            return [table[k] for k in ('bytes_received', 'bytes_sent')]
        except OSError:
            return None

    def cli(device, *args, expect_json=True, timeout=25, probe=False) -> Any:
        cmd = [binary, *args, '--data-dir', str(device)] + (['--json'] if expect_json else [])
        # Never print the command line/JSON: an invitation is a bearer secret.
        try:
            result = sp.run(cmd, capture_output=True, timeout=timeout)
        except sp.TimeoutExpired:
            raise RuntimeError('CLI timed out: ' + args[0]) from None
        if probe and result.returncode:
            return None
        check(result.returncode == 0, f'{args[0]} exited {result.returncode}')
        return json.loads(result.stdout) if expect_json else None

    def pairing_status(device, target):
        def query():
            state = cli(device, 'pair', 'status')
            check(state['state'] != 'failed', 'pairing failed before ' + target)
            return state if state['state'] == target else None
        return wait(query, 55, 'timed out waiting for pairing: ' + target)

    a, b = root / 'a', root / 'b'
    for device in (a, b):
        cli(device, 'set-relay', HOST, expect_json=False)
    params = [derper, '-a=127.0.0.1:443', '-hostname=' + HOST, '-http-port=-1', '-stun=false', '-certmode=manual', '-certdir=' + str(root), '-c=' + str(root / 'derper.json'), '-mesh-psk-file=', '-home=blank']

    @contextlib.contextmanager
    def agents_up():
        with contextlib.ExitStack() as stack:
            for device in (a, b):
                stack.enter_context(child([binary, 'agent', '--data-dir', str(device)], agent=True))
                wait(lambda: cli(device, 'status', probe=True), 12, 'agent did not start')
            yield

    def transfer(host, sender, receiver, phase):
        source = sender / f'{phase}.bin'
        source.write_bytes(os.urandom(SIZE)); digest = hashlib.sha256(source.read_bytes()).hexdigest()
        before = counters(host); sent = cli(sender, 'send', '--file', str(source), timeout=85)
        check(sent.get('status') == 'ok' and sent.get('sha256') == digest, 'sender did not confirm digest')
        rows = cli(receiver, 'history', '--search', source.name)
        check(len(rows) == 1 and rows[0].get('direction') == 'received' and rows[0].get('sha256') == digest, 'receiver record mismatch')
        received = Path(rows[0]['path']).resolve(strict=True)
        check(received.is_relative_to(receiver / 'inbox') and hashlib.sha256(received.read_bytes()).hexdigest() == digest, 'on-disk receipt mismatch')
        after = counters(host)
        if before is None or after is None:
            raise RuntimeError('lost relay metrics during transfer')
        growth = [y-x for x, y in zip(before, after)]
        check(min(growth) >= SIZE, 'file delivery was not accounted for by the relay')
        print(json.dumps(dict(phase=phase, bytes=SIZE, sha256=digest, relay_increase=growth)), flush=True)

    with child(params):
        wait(lambda: counters(HOST), 12, 'no authenticated TLS metrics from local relay')
        with agents_up():
            for device in (a, b):
                cli(device, 'inbox', '--set', str(device / 'inbox'))
            cli(a, 'pair', 'start'); invitation = pairing_status(a, 'waiting')['code']
            cli(b, 'pair', 'join', invitation)
            first, second = (pairing_status(d, 'confirm')['digits'] for d in (a, b))
            check(first == second and bool(re.fullmatch('[0-9]{6}', first)), 'confirmation mismatch')
            cli(a, 'pair', 'confirm'); cli(b, 'pair', 'confirm')
            peers = {d: pairing_status(d, 'paired')['device_id'] for d in (a,b)}
            transfer(HOST, a, b, 'fresh')
        with agents_up():
            transfer(HOST, b, a, 'restarted')

    if managed:
        def offline(ip):
            with socket.socket() as probe:
                check(probe.connect_ex((ip, 443)) != 0, 'expected dead relay is still reachable')

        def exchange(host, suffix):
            files = {d: root / (d.name + suffix + '.location') for d in (a,b)}
            def step(d, *args):
                cli(d, 'migrate-relay', *args, expect_json=False)
            # A moves while B is stopped and untouched. B returns later with the old pair.
            step(a, 'select', host); step(a, 'export', peers[a], files[a])
            step(b, 'select', host); step(b, 'import', peers[b], files[a])
            step(b, 'export', peers[b], files[b]); step(a, 'import', peers[a], files[b])

        offline('127.0.0.1'); offline('127.0.0.2'); exchange(REPLACEMENT, 'cutover')
        keys = {}
        for d in (a,b):
            # The operator receives only public keys, not the local private key store.
            result = sp.run([binary, 'relay-keys', '--data-dir', str(d)], capture_output=True, timeout=8)
            check(result.returncode == 0, 'public-key export failed')
            keys[d] = json.loads(result.stdout)
            check(all(re.fullmatch('nodekey:[0-9a-f]{64}', keys[d][k]) for k in ('server','client')), 'not a public node key')
        expiry = (datetime.now(timezone.utc) + timedelta(days=1)).strftime('%Y-%m-%dT%H:%M:%SZ')
        state = root / 'managed'; state.mkdir(mode=0o700)
        for ext in ('.crt', '.key'):
            os.link(root / (REPLACEMENT + ext), state / (REPLACEMENT + ext))
        def policy(devices):
            lines = []
            for d in devices:
                lines.append(f'entitlement {d.name} {expiry} 2 128')
                lines.extend(f'register {d.name} {expiry} {keys[d][k]}' for k in ('server','client'))
            candidate = state / 'next'
            with os.fdopen(os.open(candidate, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), 'w') as out:
                out.write('\n'.join(lines) + '\n')
            quiet(managed, 'check', str(candidate)); candidate.replace(state / 'policy')

        policy((a,b))
        gated = [managed, 'serve', '-state', str(state), '-derper', derper, '-hostname', REPLACEMENT, '-listen', '127.0.0.2:443']
        with child(gated, expected=(0,1)) as supervisor:
            wait(lambda: counters(REPLACEMENT), 12, 'managed relay unavailable')
            with agents_up():
                transfer(REPLACEMENT, a, b, 'migrated')
            with agents_up():
                transfer(REPLACEMENT, b, a, 'migrated-restarted')
                policy((a,)); check(supervisor.wait(timeout=8) == 1, 'supervisor did not close revoked sessions')
        offline('127.0.0.2')
        with child(gated):
            wait(lambda: counters(REPLACEMENT), 12, 'managed relay did not restart')
            with agents_up():
                result = sp.run([binary, 'pair', 'check', peers[b], '--data-dir', str(b), '--json'], capture_output=True, timeout=75)
                check(result.returncode == 1 and json.loads(result.stdout).get('state') == 'failed', 'revoked device not refused by live relay')
                check(counters(REPLACEMENT) is not None, 'revocation check ran against a dead server')
        exchange(HOST, 'return')
        with child(params):
            wait(lambda: counters(HOST), 12, 'self-hosted relay did not restart')
            with agents_up():
                transfer(HOST, b, a, 'self-hosted-after-revocation')
        print('PASS: offline cutover, registered delivery after restart, revoked offline on running relay, self-hosted rollback')
    print('PASS: both agents and relay stopped; both receipts verified')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('catflap', type=Path); parser.add_argument('derper', type=Path)
    parser.add_argument('--managed', type=Path, help='Also migrate an existing pair to this managed-relay supervisor and revoke its access.')
    parser.add_argument('--inside', type=Path, help=argparse.SUPPRESS)
    args = parser.parse_args(); binary, derper = (str(p.resolve(strict=True)) for p in (args.catflap, args.derper))
    if args.inside:
        fixture(args.inside, binary, derper, str(args.managed.resolve(strict=True)) if args.managed else None)
    else:
        check(sys.platform.startswith('linux') and os.geteuid() != 0, 'run as a regular Linux user; no sudo')
        env = os.environ.copy()
        for ns in ('net','mnt','user'):
            env['CATFLAP_OUTER_' + ns] = os.readlink('/proc/self/ns/' + ns)
        with tempfile.TemporaryDirectory(prefix='cf-r-') as scratch:
            check(len(os.fsencode(Path(scratch) / 'a/control.sock')) < 108,
                  'TMPDIR is too long for a Linux agent control socket; select a shorter private scratch directory')
            argv = ['unshare', '--user', '--map-root-user', '--net', '--mount', '--propagation', 'private', '--pid', '--fork', '--kill-child', '--mount-proc', sys.executable, __file__, binary, derper, '--inside', scratch]
            if args.managed:
                argv += ['--managed', str(args.managed.resolve(strict=True))]
            raise SystemExit(sp.run(argv, env=env, timeout=360 if args.managed else 260).returncode)


if __name__ == '__main__':
    main()
