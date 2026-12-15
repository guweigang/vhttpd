"""Compare four reviewed, hash-pinned shell fixtures with generated VJSX requests."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import tempfile

from convert import main as convert

PINS = {
    'he_ddns': '9cdda212d1a09ba472f85d734b38bfce754d0530022c3999d226fb96f88c5ffa',
    'doapi': 'c4dd1df118d093bc8212bbd29b302ac4831708381bd56f7a02bb13805550f3ff',
    'tele3': 'db245951f908e1817daf1a282f5d69a264d865098228ba4c48693e28b8c5cb0c',
    'technitium': '6e6b4700da4c3b0afb7d459fdbe6bc612add23683117a83082084019d13a2c3a',
}
# No real credentials, network utilities, config files or acme.sh runtime.
STUBS = r"""
_info() { :; }
_debug() { :; }
_err() { :; }
_readaccountconf_mutable() { :; }
_saveaccountconf_mutable() { :; }
_contains() { case "$1" in *"$2"*) return 0;; *) return 1;; esac; }
_get() { printf 'GET\t%s\t\n' "$1" >&2; printf '%s' "$REPLY"; }
_post() { printf 'POST\t%s\t%s\n' "$2" "$1" >&2; printf '%s' "$REPLY"; }
"""
CASES = {
    'he_ddns': ({'HE_DDNS_KEY': 'fake'}, 'good'),
    'doapi': ({'DO_LETOKEN': 'fake'}, 'success'),
    'tele3': ({'TELE3_Key': 'fake', 'TELE3_Secret': 'fake'}, 'success'),
    'technitium': ({'Technitium_Server': 'https://dns.invalid', 'Technitium_Token': 'fake'}, '{"status":"ok"}'),
}
RUNNER = """
let count = 0;
for (const [name, op, cfg, reply, expected, calls] of cases) {
  const seen = [];
  const result = await providers[name](op, "_acme-challenge.example.org", "abc_D-123", cfg,
    async (method,url,body) => { seen.push([method,url,body]); return reply; });
  if (result !== expected || JSON.stringify(seen) !== JSON.stringify(calls))
    throw Error(JSON.stringify({name,op,reply,result,expected,seen,calls}));
  count++;
}
console.log("VJSX matched shell fixtures:", count);
"""


def verify(source, output):
    vectors = []
    imports = []
    for name, digest in PINS.items():
        data = (source / f'dns_{name}.sh').read_bytes()
        if hashlib.sha256(data).hexdigest() != digest:
            raise ValueError(f'{name}: unreviewed source, refusing execution')
        imports.append(f'import {{simulate as {name}}} from "./dns_{name}.mts";')
        cfg, reply = CASES[name]
        tests = [('add', cfg, reply), ('rm', cfg, reply), ('add', cfg, 'failed'),
                 ('rm', cfg, 'failed')]
        if name == 'he_ddns':
            tests.append(('add', cfg, 'nochg'))
        if name == 'technitium':
            tests.append(('rm', {**cfg, 'Technitium_Expirty_Ttl': '30'}, reply))
        for op, settings, response in tests:
            # Execute only the verified bytes. All transport is intercepted in STUBS.
            script = STUBS + data.decode() + f'\ndns_{name}_{op} _acme-challenge.example.org abc_D-123\n'
            result = subprocess.run(['/bin/sh', '-c', script], timeout=3, text=True,
                                    capture_output=True, env={'PATH': '/nonexistent', 'REPLY': response, **settings})
            calls = [line.split('\t') for line in result.stderr.splitlines()]
            if result.returncode not in (0, 1) or any(len(c) != 3 for c in calls):
                raise RuntimeError(result.stderr)
            if (op == 'add' and len(calls) != 1) or (calls and (result.returncode == 0) != (response != 'failed')):
                raise RuntimeError('unexpected reference behavior')
            vectors.append([name, op, settings, response, result.returncode == 0, calls])
    runner = output / 'verify.mts'
    runner.write_text('\n'.join(imports) + '\nconst providers = {' + ','.join(PINS) +
                      '};\nconst cases = ' + json.dumps(vectors) + ';\n' + RUNNER)
    subprocess.run(['vjsx', 'run', '-r', 'node', str(runner)], check=True, timeout=20)
    bundle = output / 'verify.vjsx'
    subprocess.run(['vjsx', 'compile', '--bundle', '-r', 'node', str(runner), '-o', str(bundle)],
                   check=True, timeout=20)
    subprocess.run(['vjsx', 'run', '-r', 'node', str(bundle)], check=True, timeout=20)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('dnsapi', type=Path)
    source = parser.parse_args().dnsapi.resolve()
    with tempfile.TemporaryDirectory() as tmp:
        output = Path(tmp) / 'generated'
        convert([str(source), str(output)])
        verify(source, output)
