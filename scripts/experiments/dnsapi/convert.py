"""Offline feasibility probe. Never source shell files or emit a network client."""
import argparse
import hashlib
import json
from pathlib import Path
import re

NAME = r'[a-zA-Z_]\w*'
VAR = re.compile(r'\$(?:\{(\w+)\}|(\w+))')
FEATURES = {
    'text_filters': r'\b(?:sed|awk|grep|cut|tr|jq)\s',
    'pipeline': r'(?<!\|)\|(?!\|)',
    'loops': r'^\s*(?:for|while|until)\s',
    'crypto': r'\b(?:_hmac|_digest|_sign|openssl)\s',
    'root_helper': r'\b_get_root\b',
    'http_helpers': r'\b(?:_get|_post)\s',
}


def expr(raw):
    """Only literal strings and simple parameter expansion. Never emit raw source."""
    parts = []
    for i, part in enumerate(VAR.split(raw)):
        if i % 3:
            if part:
                parts.append(f'(v[{json.dumps(part)}] ?? "")')
        else:
            part = part.replace(r'\"', '"')
            if any(c in part for c in '$`\\'):
                raise ValueError('expansion')
            if part:
                parts.append(json.dumps(part))
    return ' + '.join(parts) or '""'


def statement(line, functions):
    match = re.fullmatch
    if match(r'_(?:info|debug|err) [\w ]*"[^"`]*"', line) and '$(' not in line:
        return ''
    if match(r'_saveaccountconf_mutable (\w+) "\$\1"', line):
        return ''  # fixtures supply credentials, never persist them
    if line in ('return 0', 'return 1'):
        return 'return ' + ('true' if line.endswith('0') else 'false') + ';'
    if line in functions:
        return f'if (!await fn["{line}"]()) return false;'
    m = match(r'if ! (\w+); then', line)
    if m and m[1] in functions:
        return f'if (!await fn["{m[1]}"]()) {{'
    if line.startswith('if ') and line.endswith('; then'):
        terms = []
        for term in line[3:-6].split(' || '):
            m = match(r'\[ -z "\$(\w+)" \]', term)
            if m:
                terms.append(f'!v["{m[1]}"]')
                continue
            m = match(r'\[ "\$(\w+)" != "(\w+)" \]', term)
            if m:
                terms.append(f'v["{m[1]}"] !== "{m[2]}"')
                continue
            m = match(r'\[ "\$(\w+)" -ne 0 \]', term)
            if m:
                terms.append(f'Number(v["{m[1]}"]) !== 0')
                continue
            m = match(r"""_contains "(\$\w+|\$\{\w+\})" '([\w":]+)'""", term)
            if not m:
                raise ValueError('condition')
            terms.append(f'({expr(m[1])}).includes({json.dumps(m[2])})')
        return 'if (' + ' || '.join(terms) + ') {'
    m = match(r'_contains "\$(\w+)" "(\w+)" && return 0', line)
    if m:
        return f'if (v["{m[1]}"].includes("{m[2]}")) return true;'
    m = match(f'({NAME})=(.*)', line)
    if not m:
        raise ValueError('command')
    left, raw = m.groups()
    prefix = f'v["{left}"] = '
    if raw.startswith('"') and raw.endswith('"'):
        raw = raw[1:-1]
    elif not match(r'\$[12]|\$\{[^{}]+\}', raw):
        raise ValueError('unquoted assignment')
    m = match(r'\$\{(\w+):-\$\(_readaccountconf_mutable (\w+)\)\}', raw)
    if m:
        return prefix + f'v["{m[1]}"] || cfg["{m[2]}"] || "";'
    m = match(r'\$\{(\w+):-0\}', raw)
    if m:
        return prefix + f'v["{m[1]}"] || "0";'
    m = match(r'\$\(_get "([^"]+)"\)', raw)
    if m:
        return prefix + f'await request("GET", {expr(m[1])}, "");'
    m = match(r'\$\(_post "([^"]+)" "([^"]+)"(?: "" "POST")?\)', raw)
    if m:
        return prefix + f'await request("POST", {expr(m[2])}, {expr(m[1])});'
    if '"' in raw.replace(r'\"', ''):
        raise ValueError('quoting')
    return prefix + expr(raw) + ';'


def convert(name, body):
    functions = re.findall(rf'^({NAME})\(\) \{{$', body, re.M)
    if not {name + '_add', name + '_rm'} <= set(functions):
        raise ValueError('entry points')
    out = ['export async function simulate(op: "add" | "rm", fqdn: string, txt: string,',
           '  cfg: Record<string,string>, request: (method:string,url:string,body:string)=>Promise<string>) {',
           '  const v = Object.assign(Object.create(null), cfg, {"1":fqdn, "2":txt});',
           '  const fn: Record<string,()=>Promise<boolean>> = Object.create(null);']
    active = False
    depth = 0
    for n, raw in enumerate(body.splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith('#'):
            continue
        if not active:
            if line.endswith('() {') and line[:-4] in functions:
                active = True
                out.append(f'  fn["{line[:-4]}"] = async () => {{')
            elif re.fullmatch(rf'{NAME}="https://[\w./-]+"', line):
                out.append('  ' + statement(line, functions))
            else:
                raise ValueError(f'{n}: global')
            continue
        if line == '}' and not depth:
            active = False
            if not out[-1].startswith('    return '):
                out.append('    return true;')
            out.append('  };')
            continue
        if line == 'fi' and depth:
            depth -= 1
            code = '}'
        else:
            try:
                code = statement(line, functions)
            except ValueError as e:
                raise ValueError(f'{n}: {e}') from e
        if code:
            out.append('  ' * (2 + depth) + code)
            depth += int(code.endswith('{'))
    if active:
        raise ValueError('unclosed block')
    return '\n'.join(out + [f'  return await fn["{name}_" + op]();', '}', ''])


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('dnsapi', type=Path)
    parser.add_argument('output', type=Path, help='new directory, never reuse old outputs')
    args = parser.parse_args(argv)
    files = sorted(args.dnsapi.glob('dns_*.sh'))
    if not files:
        parser.error('no dnsapi scripts found')
    args.output.mkdir(parents=True)
    results = {}
    for path in files:
        if path.name == 'dns_myapi.sh':  # upstream tutorial only
            continue
        name = path.stem
        if not re.fullmatch(NAME, name):
            raise ValueError('unexpected filename')
        data = path.read_bytes()
        body = data.decode('utf8', errors='replace')
        body = re.sub(r"^\w+_info='[^']*'\s*$", lambda m: '\n' * m[0].count('\n'), body, flags=re.M)
        lines = '\n'.join(x for x in body.splitlines() if not x.strip().startswith('#'))
        row = results[name] = dict(sha256=hashlib.sha256(data).hexdigest(),
                                   features=[k for k, r in FEATURES.items() if re.search(r, lines, re.M)])
        try:
            code = convert(name, body)
        except ValueError as e:
            row['reject'] = str(e)
            continue
        header = f'// Offline experiment adapted from acme.sh dnsapi/{path.name} SHA256 {row["sha256"]}\n'
        (args.output / (name + '.mts')).write_text(header + code)
    (args.output / 'results.json').write_text(json.dumps(results, indent=2) + '\n')
    print(len(results), 'scripts, generated:', [k for k, v in results.items() if 'reject' not in v], flush=True)
    print({k: sum(k in v['features'] for v in results.values()) for k in FEATURES})


if __name__ == '__main__':
    main()
