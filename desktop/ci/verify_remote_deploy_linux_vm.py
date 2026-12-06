#!/usr/bin/env python3
"""Mac SSH -> empty Linux HOME -> CI package -> vjsx -> publish/restart.

Uses a private unprivileged sshd and an isolated HOME. Does not install services,
change user SSH configuration, or access any saved Desktop credentials.
"""
import argparse
import base64
import fcntl
import hashlib
import json
import os
from pathlib import Path
import shlex
import subprocess
import tempfile
import time


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--runtime', required=True)
    parser.add_argument('--host-test', type=Path, required=True)
    parser.add_argument('--sshd-tools', required=True)
    parser.add_argument('--component-install', action='store_true')
    parser.add_argument('--auto-takeover', action='store_true', help='Verify automatic Relay setup, reuse and rollback')
    parser.add_argument('--local-runtime', type=Path, help='Native host runtime for local takeover acceptance')
    parser.add_argument('--removal', action='store_true', help='Include app uninstall and runtime removal acceptance')
    parser.add_argument('--application-deploy', action='store_true')
    parser.add_argument('--upgrade-runtime')
    parser.add_argument('--failing-runtime')
    parser.add_argument('--output', type=Path)
    args = parser.parse_args()
    if args.removal or args.auto_takeover:
        args.component_install = True
    if args.auto_takeover and not args.local_runtime:
        parser.error('--auto-takeover requires --local-runtime')

    def vm(*cmd, data=None):
        return subprocess.check_output(['orb', '-m', 'ubuntu', *map(str, cmd)],
                                       input=data, text=True, stderr=subprocess.STDOUT)

    def py(code, *params, data=None):
        return vm('python3', '-c', code, *params, data=data)

    def read_vm_file(path):
        # Bound each Orb stdout transfer and verify it; large single responses
        # may be truncated without making the remote command fail.
        info = json.loads(py('from pathlib import Path;import hashlib,json,sys;'
                             'p=Path(sys.argv[1]);print(json.dumps([p.stat().st_size,hashlib.sha256(p.read_bytes()).hexdigest()]))', path))
        blocks = []
        for offset in range(0, info[0], 128 * 1024):
            encoded = py('import base64,sys;f=open(sys.argv[1],"rb");f.seek(int(sys.argv[2]));'
                         'print(base64.b64encode(f.read(131072)).decode())', path, offset).strip()
            blocks.append(base64.b64decode(encoded, validate=True))
        result = b''.join(blocks)
        assert len(result) == info[0] and hashlib.sha256(result).hexdigest() == info[1], 'Orb artifact transfer incomplete'
        return result

    root = py('import tempfile; print(tempfile.mkdtemp(prefix=".vhttpd-deploy-",dir="/home/guweigang"))').strip()
    sshd = None
    with tempfile.TemporaryDirectory(prefix='vhttpd-deploy-', dir='/private/tmp') as folder:
        local = Path(folder)
        try:
            setup = json.loads(py('import socket,json,getpass; sockets=[]\n'
                                  'for _ in range(3):\n s=socket.socket();s.bind(("127.0.0.1",0));sockets.append(s)\n'
                                  'print(json.dumps({"ports":[s.getsockname()[1] for s in sockets],"user":getpass.getuser()}))'))
            ssh_port, web, admin = setup['ports']
            subprocess.run(['/usr/bin/ssh-keygen', '-q', '-t', 'ed25519', '-N', '', '-f', str(local/'client')], check=True)
            vm('/usr/bin/ssh-keygen', '-q', '-t', 'ed25519', '-N', '', '-f', root+'/host')
            pub = py('from pathlib import Path; import sys; print(Path(sys.argv[1]).read_text())', root+'/host.pub').split()
            # ForceCommand supplies a genuinely empty HOME and no development PATH
            # to both scp and shell commands, without creating a system account.
            wrapper = f'''#!/bin/sh
export HOME={shlex.quote(root+'/home')}
export PATH=/usr/bin:/bin
unset VJS_QUICKJS_PATH VJS_QUICKJS_LIB_PATH VJSX_DIR VMODULES LD_LIBRARY_PATH
cd "$HOME"
exec /bin/sh -c "$SSH_ORIGINAL_COMMAND"
'''
            config = f'''Port {ssh_port}
ListenAddress 127.0.0.1
HostKey {root}/host
PidFile {root}/sshd.pid
AuthorizedKeysFile {root}/authorized_keys
SshdSessionPath {args.sshd_tools}/usr/lib/openssh/sshd-session
SshdAuthPath {args.sshd_tools}/usr/lib/openssh/sshd-auth
ForceCommand {root}/command
StrictModes yes
UsePAM no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
AllowUsers {setup['user']}
AllowTcpForwarding local
LogLevel VERBOSE
'''
            py('from pathlib import Path;import json,sys;root=Path(sys.argv[1]);(root/"home").mkdir();'
               '[(root/k).write_text(v) for k,v in json.load(sys.stdin).items()];(root/"command").chmod(0o700)',
               root, data=json.dumps({'command':wrapper, 'sshd_config':config, 'authorized_keys':(local/'client.pub').read_text()}))
            # Build the exact artifact layout used by GitHub CI, with native ELF
            # libraries. Build tools stay outside the isolated target HOME.
            repo = str(Path(__file__).resolve().parents[2])
            vm('/bin/bash', '-c', '''set -eu
mkdir -p "$1/package/vhttpd-linux-arm64/runtime" "$1/package/vhttpd-linux-arm64/admin"
cp "$2" "$1/package/vhttpd-linux-arm64/vhttpd"
cp -R "$3/admin/ui" "$1/package/vhttpd-linux-arm64/admin/ui"
bash "$3/scripts/bundle_runtime_libs.sh" "$1/package/vhttpd-linux-arm64/vhttpd" "$1/package/vhttpd-linux-arm64/runtime/libs"
tar -czf "$1/vhttpd-linux-arm64.tar.gz" -C "$1/package" vhttpd-linux-arm64
''', 'fixture', root, args.runtime, repo)
            archive = local/'vhttpd-linux-arm64.tar.gz'
            archive.write_bytes(read_vm_file(root+'/'+archive.name))
            subprocess.run(['/usr/bin/tar','-tzf',str(archive)],stdout=subprocess.DEVNULL,check=True)
            (local/(archive.name+'.sha256')).write_text(hashlib.sha256(archive.read_bytes()).hexdigest()+'  '+archive.name+'\n')
            # A distinct package with the same binary models separate development builds.
            second_dir = local/'second';second_dir.mkdir()
            second_archive = second_dir/archive.name
            vm('/bin/sh', '-c', 'if [ -n "$2" ]; then cp "$2" "$1/package/vhttpd-linux-arm64/vhttpd"; bash "$3/scripts/bundle_runtime_libs.sh" "$1/package/vhttpd-linux-arm64/vhttpd" "$1/package/vhttpd-linux-arm64/runtime/libs"; fi; printf fixture-second-build > "$1/package/vhttpd-linux-arm64/.fixture-build"; tar -czf "$1/second.tar.gz" -C "$1/package" vhttpd-linux-arm64', 'fixture', root, args.upgrade_runtime or '', repo)
            second_archive.write_bytes(read_vm_file(root+'/second.tar.gz'))
            (second_dir/(archive.name+'.sha256')).write_text(hashlib.sha256(second_archive.read_bytes()).hexdigest()+'  '+archive.name+'\n')
            failure_archive = None
            if args.failing_runtime:
                failure_dir=local/'failure';failure_dir.mkdir();failure_archive=failure_dir/archive.name
                vm('/bin/sh','-c','cp "$2" "$1/package/vhttpd-linux-arm64/vhttpd"; tar -czf "$1/failure.tar.gz" -C "$1/package" vhttpd-linux-arm64','fixture',root,args.failing_runtime)
                failure_archive.write_bytes(read_vm_file(root+'/failure.tar.gz'))
                (failure_dir/(archive.name+'.sha256')).write_text(hashlib.sha256(failure_archive.read_bytes()).hexdigest()+'  '+archive.name+'\n')
            for candidate in [second_archive] + ([failure_archive] if failure_archive else []):
                subprocess.run(['/usr/bin/tar','-tzf',str(candidate)],stdout=subprocess.DEVNULL,check=True)
            (local/'known_hosts').write_text(f'[127.0.0.1]:{ssh_port} ' + ' '.join(pub[:2]) + '\n' if args.component_install else '')
            (local/'changed_hosts').write_text(f'[127.0.0.1]:{ssh_port} '+ ' '.join((local/'client.pub').read_text().split()[:2])+'\n')
            (local/'ssh_config').write_text(f'''Host vhttpd-fixture
 HostName 127.0.0.1
 Port {ssh_port}
 User {setup['user']}
 IdentityFile {local}/client
 IdentitiesOnly yes
 UserKnownHostsFile {local}/known_hosts
 ProxyCommand /usr/bin/ssh -T -o BatchMode=yes -o StrictHostKeyChecking=yes orb /usr/bin/nc 127.0.0.1 %p
''')
            for name in ['ssh','scp']:
                (local/name).write_text('#!/bin/sh\nexec /usr/bin/'+name+(' -o LogLevel=DEBUG1 -E '+shlex.quote(str(local/'ssh-client.log')) if name=='ssh' else '')+' -F '+shlex.quote(str(local/'ssh_config'))+' "$@"\n')
                (local/name).chmod(0o700)
            with (local/'sshd.log').open('w') as log:
                sshd = subprocess.Popen(['orb','-m','ubuntu','/usr/bin/env',
                    'LD_LIBRARY_PATH='+args.sshd_tools+'/usr/lib/aarch64-linux-gnu',
                    args.sshd_tools+'/usr/sbin/sshd','-D','-e','-f',root+'/sshd_config'],stdout=log,stderr=log)
                time.sleep(1)
                assert sshd.poll() is None, (local/'sshd.log').read_text()
                env = dict(os.environ, VHTTPD_SERVER_TEST_AUTO_TAKEOVER='1' if args.auto_takeover else os.getenv('VHTTPD_SERVER_TEST_AUTO_TAKEOVER',''), VHTTPD_SERVER_TEST_LOCAL_RUNTIME=str(args.local_runtime.resolve()) if args.local_runtime else os.getenv('VHTTPD_SERVER_TEST_LOCAL_RUNTIME',''), VHTTPD_SERVER_TEST_REMOVAL='1' if args.removal else os.getenv('VHTTPD_SERVER_TEST_REMOVAL', ''), VHTTPD_SERVER_TEST_COMPONENT='1' if args.component_install else '', VHTTPD_SERVER_TEST_DEPLOY='1' if args.application_deploy else '', VHTTPD_SERVER_TEST_SSH=str(local/'ssh'), VHTTPD_SERVER_TEST_SCP=str(local/'scp'),
                           VHTTPD_SERVER_TEST_PACKAGE=str(archive), VHTTPD_SERVER_TEST_SECOND_PACKAGE=str(second_archive), VHTTPD_SERVER_TEST_UPGRADE='1' if args.upgrade_runtime else '', VHTTPD_SERVER_TEST_FAILURE_PACKAGE=str(failure_archive) if failure_archive else '', VHTTPD_SERVER_TEST_WEB=str(web), VHTTPD_SERVER_TEST_ADMIN=str(admin),
                           VHTTPD_SERVER_TEST_KNOWN_HOSTS=str(local/'known_hosts'), VHTTPD_SERVER_TEST_CHANGED_HOST=str(local/'changed_hosts'),
                           VHTTPD_DESKTOP_DATA_DIR=str(local/'registry'))
                subprocess.run([str(args.host_test.resolve())], env=env, check=True, timeout=420)
                result = json.loads(py('import urllib.request,json,sys;'
                    'print(json.dumps(json.load(urllib.request.urlopen("http://127.0.0.1:"+sys.argv[1]+"/",timeout=5))))',web))
                result = {'ok':True,'linux':vm('uname','-srm').strip(),'response':result,
                          'archive_sha256':hashlib.sha256(archive.read_bytes()).hexdigest(),
                          'coverage':['empty HOME','bundled ELF dependencies','SHA256','vjsx create/start','browser SSO',
                                      'cross-include validate/publish','manual restart','whole-project effectiveness','SSH session reuse',
                                      'first fingerprint cancel/confirm','changed fingerprint blocked','port conflict and same-instance retry', 'fresh-computer project discovery',
                                      'stale Admin token repair', 'cross-include discovery', 'browser Admin HTTP 200',
                                      'terminal project discovery', 'running process CLI token override', 'immutable multiversion packages', 'idempotent installation', 'explicit instance runtime binding', 'legacy runtime discovery', 'install preserves running boot']}
                if args.component_install:
                    result['coverage'] = ['Desktop SSH session', 'runtime install initializes empty environment', 'admin-only readiness', 'independent component install', 'two apps one process', 'environment credentials and data preserved', 'stale preview refusal', 'detached install', 'startup failure rollback', 'retry after rollback']
                if args.auto_takeover:
                    result['coverage'] += ['private SSH Relay setup', 'whole-project config publish/restart/effectiveness', 'identity-bound takeover start/stop', 'existing connection reuse without restart', 'remote setup compensation', 'failed local restart rollback', 'cross include preservation']
                if args.removal or os.getenv('VHTTPD_SERVER_TEST_REMOVAL') == '1':
                    result['coverage'] += ['app uninstall identity guard', 'nested include detach', 'whole-project uninstall publish/restart/effectiveness', 'other apps/source/data preserved', 'bound runtime removal blocked', 'unused runtime archived']
                if args.application_deploy:
                    result['coverage'] += ['local source and binary/static assets', 'cross-include app deployment', 'remote ports/auth/env/data preservation', 'stale preview refusal', 'SSH-disconnected deployment completion', 'warmup failure whole-app automatic rollback', 'fixed source retry and managed-file deletion']
                if args.upgrade_runtime:
                    result['coverage'] += ['target-binary whole-project preflight', 'stop and upgrade actual service', 'SSH disconnect during detached upgrade', 'reconnect discovers persisted outcome', 'target startup failure automatic rollback', 'same configuration revision after rollback']
                if args.output:
                    args.output.parent.mkdir(parents=True,exist_ok=True)
                    args.output.write_text(json.dumps(result,indent=2)+'\n')
                print('PASS remote deployment acceptance')
        except BaseException:
            if (local/'sshd.log').exists(): print((local/'sshd.log').read_text()[-2500:])
            if (local/'ssh-client.log').exists(): print((local/'ssh-client.log').read_text()[-4500:])
            print(py('from pathlib import Path;import sys;root=Path(sys.argv[1]);'
                     'print("\\n".join(p.read_text()[-2000:] for p in root.rglob("process.log")))',root))
            raise
        finally:
            py('import os,signal,shutil,sys;from pathlib import Path;root=Path(sys.argv[1]);\n'
               'for path in Path("/proc").glob("[0-9]*/exe"):\n'
               ' try:\n'
               '  if int(path.parent.name)!=os.getpid() and str(path.resolve()).startswith(str(root)+"/") and path.resolve().name=="vhttpd": os.kill(int(path.parent.name),signal.SIGTERM)\n'
               ' except (FileNotFoundError,ProcessLookupError,PermissionError): pass\n'
               'shutil.rmtree(root)',root)
            if sshd:
                sshd.terminate()
                try: sshd.wait(timeout=5)
                except subprocess.TimeoutExpired: sshd.kill();sshd.wait()


if __name__ == '__main__':
    # Discovery intentionally scans all same-user processes in the VM. Separate
    # fixture HOMEs therefore still share an inventory: serialize these runs.
    fd = os.open('/private/tmp/vhttpd-linux-vm-deploy-acceptance.lock',
                 os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, 'r+') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        main()
