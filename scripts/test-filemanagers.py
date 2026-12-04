#!/usr/bin/env python3
"""Disposable Linux file-manager checks; never installs into the real HOME or /usr.

Exec checks cover the expanded-argv / actual CLI control boundary, NOT native
Thunar/Nemo/Caja/Dolphin menu rendering or their field-expansion engines.
GLib parses key-file values and static command quoting; selection expansion is
explicitly modelled per format, never claimed to be a file-manager parser.
"""
import argparse
import base64
import configparser
import ctypes
import ctypes.util
import hashlib
import json
import os
from pathlib import Path
import shutil
import signal
import socket
import subprocess
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parents[1]
APP = 'io.github.yigityazicilar.Catflap'
DROPINS = {
    'thunar': ('Thunar/sendto/catflap.desktop', 'thunar-catflap.desktop'),
    'nemo': ('nemo/actions/catflap.nemo_action', 'catflap.nemo_action'),
    'caja': ('file-manager/actions/catflap.desktop', 'caja-catflap.desktop'),
}

def desktop_quote(argument):
    """DesktopEntry.quote in Sources/CatflapLinux/Settings/Autostart.swift."""
    if all(c.isalpha() or c.isdigit() or c in '/-_.+' for c in argument):
        return argument
    quoted = '"' + ''.join('\\' + c if c in '"`$\\' else c for c in argument.replace('%', '%%')) + '"'
    return quoted.replace('\\', '\\\\').replace('\n', '\\n').replace('\r', '\\r').replace('\t', '\\t')

def service_menu(executable, devices):
    """ServiceMenu.contents in Sources/CatflapLinux/Actions/ServiceMenu.swift."""
    program = desktop_quote(str(executable))
    names = [f'device{i}' for i in range(len(devices))] + ['choose']
    text = ('[Desktop Entry]\nType=Service\nName=Send with Catflap\nMimeType=all/all;\n'
            f'X-KDE-Submenu=Send with Catflap\nIcon={APP}\nActions=' + ';'.join(names) + ';\n')
    for index, (name, device) in enumerate(devices):
        text += f'\n[Desktop Action device{index}]\nName={name}\nIcon=computer\nExec={program} send --to {device} %f\n'
    return text + f'\n[Desktop Action choose]\nName=Choose in Catflap\u2026\nIcon={APP}\nExec={program} ui invoke attach %F\n'

def app_autostart(executable):
    """The entry Settings writes (Autostart.set in Sources/CatflapLinux/Settings/Autostart.swift)."""
    return ('[Desktop Entry]\nType=Application\nName=Catflap\nComment=Send text and files between your own machines\n'
            f'Exec={desktop_quote(str(executable))} agent\nIcon={APP}\nTerminal=false\nNoDisplay=true\n'
            'X-GNOME-Autostart-enabled=true\nX-KDE-autostart-phase=2\n')

def nemo_expand(command, paths, escaped=True):
    """Nemo's %F under Quote=double (libnemo-private/nemo-action.c, get_path/insert_quote):
    each path in double quotes, separated by spaces. Since Nemo 5.4.3 the path's " and \\
    are escaped (eel_str_escape_double_quoted_content); earlier releases inserted it raw."""
    def quoted(path):
        return path.replace('\\', '\\\\').replace('"', '\\"') if escaped else path
    assert command.count('%F') == 1
    return command.replace('%F', ' '.join('"' + quoted(p) + '"' for p in paths))

class EntryConfig(configparser.ConfigParser):
    def optionxform(self, optionstr: str) -> str:
        return optionstr

class GLib:
    def __init__(self):
        self.lib = ctypes.CDLL(ctypes.util.find_library('glib-2.0'))
        signatures = {
            'g_key_file_new': (ctypes.c_void_p, []),
            'g_key_file_load_from_file': (ctypes.c_int, [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_int, ctypes.POINTER(ctypes.c_void_p)]),
            'g_key_file_get_string': (ctypes.c_void_p, [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_char_p, ctypes.POINTER(ctypes.c_void_p)]),
            'g_key_file_free': (None, [ctypes.c_void_p]),
            'g_error_free': (None, [ctypes.c_void_p]),
            'g_free': (None, [ctypes.c_void_p]),
            'g_strfreev': (None, [ctypes.POINTER(ctypes.c_char_p)]),
            'g_shell_parse_argv': (ctypes.c_int, [ctypes.c_char_p, ctypes.POINTER(ctypes.c_int), ctypes.POINTER(ctypes.POINTER(ctypes.c_char_p)), ctypes.POINTER(ctypes.c_void_p)]),
        }
        for name, (result, args) in signatures.items():
            fn = getattr(self.lib, name); fn.restype = result; fn.argtypes = args

    def parse(self, text):
        """g_shell_parse_argv, which g_spawn_command_line_async applies to Nemo's command."""
        error = ctypes.c_void_p(); count = ctypes.c_int(); argv = ctypes.POINTER(ctypes.c_char_p)()
        try:
            if not self.lib.g_shell_parse_argv(os.fsencode(text), ctypes.byref(count), ctypes.byref(argv), ctypes.byref(error)):
                return None
            try: return [os.fsdecode(argv[i]) for i in range(count.value)]
            finally: self.lib.g_strfreev(argv)
        finally:
            if error.value: self.lib.g_error_free(error)

    def exec_value(self, path, section):
        """The Exec string after key-file unescaping, before any field expansion."""
        keyfile = self.lib.g_key_file_new(); error = ctypes.c_void_p()
        try:
            assert self.lib.g_key_file_load_from_file(keyfile, os.fsencode(path), 0, ctypes.byref(error)), 'invalid key file'
            value = self.lib.g_key_file_get_string(keyfile, section.encode(), b'Exec', ctypes.byref(error))
            assert value and not error.value, 'invalid key-file Exec escaping'
            try: return os.fsdecode(ctypes.string_at(value))
            finally: self.lib.g_free(value)
        finally:
            if error.value: self.lib.g_error_free(error)
            self.lib.g_key_file_free(keyfile)

    def entries(self, path):
        ini = EntryConfig(interpolation=None, strict=True)
        ini.read(path)
        keyfile = self.lib.g_key_file_new()
        error = ctypes.c_void_p()
        try:
            assert self.lib.g_key_file_load_from_file(keyfile, os.fsencode(path), 0, ctypes.byref(error)), 'invalid key file'
            result = []
            for section in ini.sections():
                if 'Exec' not in ini[section]: continue
                value = self.lib.g_key_file_get_string(keyfile, section.encode(), b'Exec', ctypes.byref(error))
                assert value and not error.value, 'invalid key-file Exec escaping'
                try: text = ctypes.string_at(value)
                finally: self.lib.g_free(value)
                count = ctypes.c_int(); argv = ctypes.POINTER(ctypes.c_char_p)()
                assert self.lib.g_shell_parse_argv(text, ctypes.byref(count), ctypes.byref(argv), ctypes.byref(error)), 'invalid static Exec quoting'
                try: result.append([os.fsdecode(argv[i]) for i in range(count.value)])
                finally: self.lib.g_strfreev(argv)
            assert result, 'no Exec entries found'
            return result
        finally:
            if error.value: self.lib.g_error_free(error)
            self.lib.g_key_file_free(keyfile)

class Boundary:
    def __init__(self, directory):
        self.directory = directory; directory.mkdir(mode=0o700)
        self.path = directory/'control.sock'
        assert len(os.fsencode(self.path)) < 108, 'fixture socket path too long'
        self.listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.listener.bind(str(self.path)); os.chmod(self.path, 0o600)
        self.listener.listen(); self.listener.settimeout(.1)
        self.stop_event = threading.Event(); self.requests = []; self.errors = []
        self.thread = threading.Thread(target=self.serve); self.thread.start()

    def serve(self):
        try:
            while not self.stop_event.is_set():
                try: client, _ = self.listener.accept()
                except socket.timeout: continue
                with client:
                    client.settimeout(5); raw = b''
                    while not raw.endswith(b'\n'):
                        part = client.recv(65536)
                        if not part: raise RuntimeError('incomplete control frame')
                        raw += part
                    request = json.loads(raw); self.requests.append(request)
                    command = request['command']
                    if command == 'devices':
                        payload = [{'id':'fixture-device','name':'Fixture','build':'test','paired_at':'2020-01-01T00:00:00Z'}]
                    else: payload = {}
                    ok = command != 'transfers.send'
                    response = {'ok':ok, 'payload':base64.b64encode(json.dumps(payload).encode()).decode(), 'exit_code':0 if ok else 1}
                    if not ok: response['error'] = 'Synthetic recording boundary; transfer not performed.'
                    client.sendall(json.dumps(response).encode()+b'\n')
        except BaseException as error: self.errors.append(type(error).__name__)

    def close(self):
        self.stop_event.set(); self.thread.join(timeout=6); self.listener.close()
        assert not self.thread.is_alive() and not self.errors, 'recording boundary cleanup failed'


def main():
    parser = argparse.ArgumentParser(); parser.add_argument('--binary', required=True)
    args = parser.parse_args(); binary = Path(args.binary).resolve(); assert binary.is_file()
    os.umask(0o077)
    result = {'classification':'headless-recording-boundary; expanded-Exec model, not native GUI', 'commands':[], 'exec_entries':[], 'installer':{}, 'failure':None, 'phase':'setup'}
    fixture = Path(tempfile.mkdtemp(prefix='fm', dir=os.environ.get('TMPDIR')))
    env = {'PATH':'/usr/bin:/bin', 'CATFLAP_PLATFORM':'off', 'HOME':str(fixture/'h'), 'TMPDIR':str(fixture/'t')}
    for name, child in [('XDG_CONFIG_HOME','c'),('XDG_DATA_HOME','d'),('XDG_CACHE_HOME','k'),('XDG_RUNTIME_DIR','r')]: env[name] = str(fixture/child)
    for key in ['HOME','TMPDIR','XDG_CONFIG_HOME','XDG_DATA_HOME','XDG_CACHE_HOME','XDG_RUNTIME_DIR']: Path(env[key]).mkdir(mode=0o700)
    agents = []; boundary = None; cleanup_errors = []; forced = []

    def command(argv, category, expected=0):
        child = subprocess.Popen([str(x) for x in argv], cwd=fixture, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            fields = Path(f'/proc/{child.pid}/stat').read_text().rsplit(')',1)[1].split(); ticks = int(fields[19])
        except (FileNotFoundError, ProcessLookupError): ticks = None
        try: out, err = child.communicate(timeout=30)
        except subprocess.TimeoutExpired:
            forced.append(child.pid); child.kill(); child.communicate(timeout=5); raise
        result['commands'].append({'category':category,'pid':child.pid,'start_ticks':ticks,'exit_code':child.returncode,'reaped':True,'stdout_sha256':hashlib.sha256(out).hexdigest(),'stderr_sha256':hashlib.sha256(err).hexdigest()})
        assert child.returncode == expected, category+' unexpected status'
        return out

    def invoke(argv, selection, category, real_agent=None):
        assert boundary is not None
        program = argv[0]
        if program == 'catflap': program = str(binary)
        # Desktop Entry %% is literal %. Nemo/Caja executable prefixes with %
        # are refused by the installer rather than guessing their token parser.
        program = program.replace('%%', '%')
        assert Path(program).is_file(), 'Exec executable missing'
        field = argv[-1]; assert field in ('%F','%f'), 'unexpected selection field'
        groups = [selection] if field == '%F' else [[p] for p in selection]
        for paths in groups:
            before = len(boundary.requests)
            call = [program,*argv[1:-1],*paths,'--data-dir',str(real_agent or boundary.directory),'--json']
            is_send = argv[1] == 'send'
            # Headless AgentRuntime refuses panel actions with usage status 64;
            # the JSON error distinguishes that honest agent response from parsing.
            code = 1 if is_send else 64 if real_agent else 0
            out = command(call, category, code)
            if real_agent:
                reply = json.loads(out)
                if is_send: assert reply.get('ok') is False and 'No paired device' in reply.get('error','')
                else: assert reply['error'] == 'This command is not available yet.'
                continue
            requests = boundary.requests[before:]
            routed = [x for x in requests if x['command'] == ('transfers.send' if is_send else 'ui.invoke')]
            assert len(routed) == 1, 'wrong control request cardinality'
            sent = routed[0]['arguments']
            if not is_send: assert sent.get('files','').split('\n') == paths, 'attach order/cardinality changed'
            else:
                key = 'folders' if Path(paths[0]).is_dir() else 'files'
                assert sent.get(key,'').split('\n') == paths, 'send path classification changed'
        result['exec_entries'].append({'category':category,'field':field,'selection_count':len(selection),'invocations':len(groups),'real_headless_agent':bool(real_agent)})

    try:
        glib = GLib(); installer = ROOT/'packaging/linux/install.sh'
        result['phase'] = 'manifest-stage'
        listed = command(['bash',installer,'--list','--prefix','/usr','--binary',binary], 'list').decode().splitlines()
        assert len(listed) == len(set(listed)), 'duplicate common manifest row'
        for rel,_ in DROPINS.values(): assert listed.count('/usr/share/'+rel) == 1
        stage = fixture/'stage'
        command(['bash',installer,'--destdir',stage,'--prefix','/usr','--binary',binary], 'stage')
        staged = sorted('/'+str(p.relative_to(stage)) for p in stage.rglob('*') if p.is_file())
        assert staged == sorted(listed), 'stage/list manifest mismatch'
        result['installer'].update(list_count=len(listed),stage_matches_list=True,payload_paths=listed)
        modes = {str(p.relative_to(stage)): oct(p.stat().st_mode & 0o777) for p in stage.rglob('*') if p.is_file()}
        assert all(mode == ('0o755' if path in ('usr/bin/catflap','usr/lib/catflap/catflap') else '0o644') for path,mode in modes.items()), 'staged payload mode changed'
        result['installer']['staged_modes'] = modes

        result['phase'] = 'private-install'
        prefix = fixture/'prefix space \'quote" $`&;|'
        assert prefix.is_relative_to(fixture)
        data = Path(env['XDG_DATA_HOME']); config = Path(env['XDG_CONFIG_HOME'])
        sentinels = [data/'nemo/actions/unrelated.nemo_action',data/'Thunar/sendto/unrelated.desktop',data/'file-manager/actions/unrelated.desktop',data/'catflap/history-sentinel',config/'autostart/unrelated.desktop']
        for sentinel in sentinels: sentinel.parent.mkdir(parents=True,exist_ok=True); sentinel.write_bytes(b'synthetic unrelated sentinel\n')
        hashes = {str(p):hashlib.sha256(p.read_bytes()).hexdigest() for p in sentinels}
        # A mistakenly reintroduced process-name killer cannot reach host processes.
        guard = fixture/'guards'; guard.mkdir()
        for name in ['pkill','killall']:
            tool = guard/name; tool.write_text('#!/bin/sh\nprintf attempted > "'+str(fixture/'signal-attempt')+'"\nexit 99\n'); tool.chmod(0o700)
        env['PATH'] = str(guard)+':/usr/bin:/bin'
        command(['bash',installer,'--prefix',prefix,'--binary',binary], 'install')
        installed = prefix/'bin/catflap'; assert installed.is_file()
        command([installed,'version'], 'installed-version')
        assert (config/'autostart'/f'{APP}.desktop').is_file()
        result['installer']['private_install'] = True

        result['phase'] = 'expanded-exec'
        names = ['space name', "single'quote", 'double"quote', '$(touch injected)', '`touch injected`', ';touch injected', '-dash', 'literal%F', 'a directory']
        selection = [str(fixture/name) for name in names]
        for path in selection[:-1]: Path(path).write_text('synthetic')
        Path(selection[-1]).mkdir()
        boundary = Boundary(fixture/'b')
        for format_name,(rel,template) in DROPINS.items():
            for location,path in [('template',ROOT/'packaging/linux/filemanagers'/template),('staged',stage/'usr/share'/rel),('installed',data/rel)]:
                entries = glib.entries(path); assert len(entries)==1 and entries[0][1:]==['ui','invoke','attach','%F']
                if location=='installed': assert entries[0][0] == str(installed), 'installed executable quoting changed'
                invoke(entries[0], selection, format_name+'-'+location)

        # Nemo builds one command string and splits it with g_shell_parse_argv, so a name
        # that closes the quote could add arguments. Nemo >= 5.4.3 (every V1 target ships
        # 6.x) escapes it; prove each crafted selection still yields exactly its own paths,
        # and that the same names WOULD inject under the older, unescaped expansion.
        breakout = fixture/'breakout" "'; (breakout/'decoy').mkdir(parents=True)
        crafted = [*selection, str(fixture/'x" "y'), str(fixture/'back\\" "slash'), str(fixture/'trailing\\'),
                   str(breakout/'decoy'), str(fixture/'quote "$HOME" `id`')]
        for path in crafted[len(selection):]:
            if not Path(path).exists(): Path(path).write_text('synthetic')
        nemo_ini = EntryConfig(interpolation=None, strict=True); nemo_ini.read(ROOT/'packaging/linux/filemanagers/catflap.nemo_action')
        assert nemo_ini['Nemo Action'].get('Quote') == 'double', 'the Nemo model assumes Quote=double'
        for location,path in [('template',ROOT/'packaging/linux/filemanagers/catflap.nemo_action'),('installed',data/DROPINS['nemo'][0])]:
            command_text = glib.exec_value(path, 'Nemo Action')
            static = glib.parse(command_text.replace('%F', ''))
            argv = glib.parse(nemo_expand(command_text, crafted))
            assert argv == [*static, *crafted], 'Nemo expansion added, merged or lost a selected path'
            unescaped = glib.parse(nemo_expand(command_text, crafted, escaped=False))
            assert unescaped != argv, 'the unescaped control did not inject: the model checks nothing'
            invoke([*static, '%F'], crafted, 'nemo-crafted-'+location)
        result['nemo_quote_model'] = {'nemo_min_version':'5.4.3','crafted_paths':len(crafted),'unescaped_control_injects':True}
        # Generated menus may be reused read-only for installer-only fixes.
        # Parse their ORIGINAL quoting and assert the original executable path
        # before rebinding only argv[0] to this run's unchanged binary fixture.
        menu_dir = Path(os.environ.get('CATFLAP_FILEMANAGER_MENU_DIR', ROOT/'.build/filemanager-menus'))
        menu_source_root = Path(os.environ.get('CATFLAP_FILEMANAGER_MENU_SOURCE_ROOT', ROOT))
        quoted_program = fixture/'catflap space \'quote" $`&;%\\'
        result['generated_menu_inputs'] = {name: hashlib.sha256((menu_dir/name).read_bytes()).hexdigest() for name in ['ordinary.desktop','quoted.desktop']}
        def menu_entries(name):
            entries = glib.entries(menu_dir/name)
            expected = menu_source_root/'.build/debug/catflap' if name == 'ordinary.desktop' else menu_source_root/'.build/filemanager-menus'/quoted_program.name
            for entry in entries:
                assert entry[0].replace('%%','%') == str(expected), 'generated menu executable path changed'
                entry[0] = str(binary if name == 'ordinary.desktop' else quoted_program).replace('%','%%')
            return entries
        assert not quoted_program.exists(); quoted_program.symlink_to(binary)
        try:
            for name in ['ordinary.desktop','quoted.desktop']:
                entries = menu_entries(name); assert len(entries)==2
                for index,entry in enumerate(entries): invoke(entry, selection, 'dolphin-'+name+'-'+str(index))
        finally: quoted_program.unlink()
        for bad in ['relative.txt','smb://remote/file',str(fixture/'one\ntwo'),str(fixture/'one\rtwo')]:
            before = len(boundary.requests)
            command([binary,'ui','invoke','attach',bad,'--data-dir',boundary.directory,'--json'], 'attach-refusal',64)
            command([binary,'send','--to','fixture-device',bad,'--data-dir',boundary.directory,'--json'], 'send-refusal',64)
            assert len(boundary.requests)==before, 'unsupported path reached control boundary'
        assert not (fixture/'injected').exists(), 'selection ran a shell command'

        result['phase'] = 'real-headless-agent'
        # App/autostart Exec entries also launch the actual binary, never the user agent.
        launch_entries = [glib.entries(prefix/'share/applications'/f'{APP}.desktop')[0],glib.entries(config/'autostart'/f'{APP}.desktop')[0]]
        for index,entry in enumerate(launch_entries):
            assert entry==[str(installed),'agent']
            agent_dir=fixture/('a'+str(index)); agent_dir.mkdir()
            agent=subprocess.Popen([*entry,'--data-dir',str(agent_dir)],cwd=fixture,env=env,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL);agents.append(agent)
            deadline=time.monotonic()+10
            while not (agent_dir/'control.sock').exists() and agent.poll() is None and time.monotonic()<deadline: time.sleep(.02)
            assert agent.poll() is None and (agent_dir/'control.sock').exists(), 'headless agent startup failed'
            for format_name,(rel,_) in DROPINS.items(): invoke(glib.entries(data/rel)[0],selection,format_name+'-real-agent',agent_dir)
            for menu_index,entry in enumerate(menu_entries('ordinary.desktop')):
                invoke(entry,selection,'dolphin-real-agent-'+str(menu_index),agent_dir)
            agent.terminate(); assert agent.wait(timeout=10)==0;agents.remove(agent)
            command([installed,'erase-identity','--data-dir',agent_dir], 'erase-fixture-identity')
        result['installer']['app_and_autostart_exec_observed']=True

        result['phase'] = 'uninstall'
        # The installer re-renders what the agent writes, so check this model against the
        # Swift generator's own output before using it to seed the agent's Dolphin menu.
        fixture_device = [('Fixture device', 'fixture-device')]
        for name in ['ordinary.desktop','quoted.desktop']:
            generator = menu_source_root/'.build/debug/catflap' if name == 'ordinary.desktop' else menu_source_root/'.build/filemanager-menus'/quoted_program.name
            assert (menu_dir/name).read_text() == service_menu(generator, fixture_device), 'Dolphin menu model differs from ServiceMenu.contents'
        agent_executable = (prefix/'lib/catflap/catflap').resolve(strict=True)
        dolphin = data/'kio/servicemenus'/f'{APP}.desktop'; dolphin.parent.mkdir(parents=True,exist_ok=True)
        dolphin.write_text(service_menu(agent_executable, [('Fixture device', 'fixture-device'), ('Desk', 'fixture-2')]))
        command(['bash',installer,'--uninstall','--prefix',prefix], 'uninstall')
        for rel,_ in DROPINS.values(): assert not (data/rel).exists()
        for owned in [installed,prefix/'lib/catflap',config/'autostart'/f'{APP}.desktop',dolphin]:assert not owned.exists()
        assert all(hashlib.sha256(Path(p).read_bytes()).hexdigest()==h for p,h in hashes.items()), 'unrelated sentinel changed'
        assert not (fixture/'signal-attempt').exists(), 'installer attempted broad process signalling'
        command(['bash',installer,'--prefix',prefix,'--binary',binary,'--no-autostart'], 'no-autostart-install')
        assert not (config/'autostart'/f'{APP}.desktop').exists()
        # Settings' own entry for this quoted prefix is this prefix's to remove.
        (config/'autostart'/f'{APP}.desktop').write_text(app_autostart((prefix/'lib/catflap/catflap').resolve(strict=True)))
        command(['bash',installer,'--uninstall','--prefix',prefix], 'second-uninstall')
        assert not (config/'autostart'/f'{APP}.desktop').exists(), 'the agent-written autostart entry was left behind'
        result['installer'].update(uninstall_owned_only=True,sentinels_unchanged=len(sentinels),no_autostart_observed=True,no_process_name_signalling=True)
        result['phase']='complete'
    except BaseException as error:
        result['failure']={'type':type(error).__name__,'reason':str(error) if isinstance(error,AssertionError) else 'details omitted'}
    finally:
        for agent in agents:
            if agent.poll() is None:
                agent.terminate()
                try: agent.wait(timeout=10)
                except subprocess.TimeoutExpired:forced.append(agent.pid);agent.kill();agent.wait(timeout=5)
        if boundary:
            try: boundary.close()
            except BaseException as error:cleanup_errors.append(type(error).__name__)
        try: shutil.rmtree(fixture)
        except BaseException as error: cleanup_errors.append(type(error).__name__)
        result['cleanup']={'fixture_removed':not fixture.exists(),'server_joined':boundary is None or not boundary.thread.is_alive(),'forced_live':forced,'errors':cleanup_errors}
    result['passed']=result['failure'] is None and not forced and not cleanup_errors and result['cleanup']['fixture_removed']
    result['command_count']=len(result['commands']);result['exec_entry_count']=len(result['exec_entries'])
    print(json.dumps(result,indent=2))
    return 0 if result['passed'] else 1

if __name__ == '__main__':
    raise SystemExit(main())
