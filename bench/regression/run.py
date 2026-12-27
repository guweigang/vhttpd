"""Same-machine paired comparison. Only the application sources vary."""
import argparse
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import re
import shutil
import statistics
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
HTTP = (HERE / 'handler.js').is_file()
PROJECT = 'vhttpd' if HTTP else 'pollydb'
CASES = ({'lease_idle': 30000, 'lease_busy': 30000, 'dispatch': 1000} if HTTP else
         {'point': 30000, 'range32': 2000, 'update': 300})
FLAGS = ['-prod', '-nocache', '-w', '-cc', 'cc', '-gc', 'boehm', '-d', 'use_bundled_libgc']
if HTTP:
    FLAGS += '-d build_quickjs -d vjsx_sqlite -d vhttpd_upload -d vhttpd_openssl_context -d use_openssl -enable-globals'.split()


def output(*args, cwd=ROOT):
    return subprocess.check_output(args, cwd=cwd, text=True).strip()


def revision(repo, ref='HEAD'):
    return output('git', 'rev-parse', '--verify', '--end-of-options', ref+'^{commit}', cwd=repo)


def snapshot(repo, sha, dest):
    dest.mkdir(parents=True)
    with tempfile.TemporaryFile() as archive:
        subprocess.run(['git', 'archive', sha], stdout=archive, cwd=repo, check=True)
        archive.seek(0)
        subprocess.run(['tar', '-xf', '-'], cwd=dest, stdin=archive, check=True)


def pin(key):
    lock = ROOT / ('scripts/ci/toolchain.env' if HTTP else '.github/workflows/build.yml')
    matches = re.findall(r'(?m)^\s*'+key+r'[:=] *([a-f0-9]{40})$', lock.read_text())
    if len(matches) != 1:
        raise SystemExit('Missing or ambiguous dependency pin: '+key)
    return matches[0]


def setup(temp):
    v = Path(shutil.which('v') or 'v').resolve()
    sha = pin('V_COMMIT' if HTTP else 'V_REF')
    version = output(v, 'version')
    if revision(v.parent) != sha or not version.endswith(' '+sha[:7]):
        raise SystemExit('Expected V '+sha+', found '+version)
    subprocess.run(['git', 'diff', '--exit-code', '--quiet', 'HEAD', '--', 'vlib', 'cmd/v'],
                   cwd=v.parent, check=True)
    env = dict(os.environ, VMODULES=str(temp/'modules'), V_MACOS_V3_NO_FALLBACK='1')
    env.pop('VFLAGS', None)
    name = 'vjsx' if HTTP else 'vmarkdown'
    dep = pin('VJSX_COMMIT' if HTTP else 'RELEASE_VMARKDOWN_REVISION')
    extra = {}
    if HTTP:
        path = Path(os.environ.get('VJSX_DIR', ROOT/'.deps/vjsx')).resolve()
        env['VJS_QUICKJS_PATH'] = str(Path(os.environ.get('VJS_QUICKJS_PATH', ROOT/'.deps/quickjs')).resolve())
        if not (Path(env['VJS_QUICKJS_PATH'])/'quickjs.h').is_file():
            raise SystemExit('Prepare QuickJS with the pinned vhttpd toolchain first')
        env['VJSX_DIR'] = str(temp/'modules'/name)
    else:
        path = Path(os.environ.get('VMARKDOWN_DIR', Path.home()/'.vmodules/vmarkdown'))
    snapshot(path, dep, temp/'modules'/name)
    if HTTP:
        sdk = Path(env['VJSX_DIR'])
        quickjs = (sdk/'.quickjs-version').read_text().strip()
        if not re.fullmatch('[a-f0-9]{40}', quickjs):
            raise ValueError('Invalid QuickJS pin')
        snapshot(env['VJS_QUICKJS_PATH'], quickjs, temp/'quickjs')
        subprocess.run(['bash', sdk/'scripts/patch-quickjs.sh', temp/'quickjs'], check=True)
        env['VJS_QUICKJS_PATH'] = str(temp/'quickjs')
        extra['quickjs'] = quickjs
    return env, {'v': sha, name: dep, **extra, 'flags': FLAGS,
                 'cc': output('cc','--version').splitlines()[0]}


def build(source, binary, env):
    flags = FLAGS.copy()
    if HTTP:
        paths = [output(sys.executable, 'scripts/prepare-v-'+mod+'.py', cwd=source)
                 for mod in ('upload','openssl')]
        paths += [str(source/'src'), str(Path(env['VJSX_DIR']).parent), '@vlib', '@vmodules']
        flags += ['-path', '|'.join(paths)]
    cmd = ['v', *flags, '-o', str(binary), 'bench/regression']
    subprocess.run(cmd, cwd=source, env=env, check=True, timeout=900)


def metrics(text, count):
    lines = text.strip().splitlines()
    res, window, raw = lines[-3:]
    if not res.startswith('resources ') or not window.startswith('window '):
        raise ValueError('missing resource counters')
    rss, cycles, paused, longest = map(int, res.removeprefix('resources ').split())
    elapsed, cpu = map(int, window.removeprefix('window ').split())
    times = sorted(json.loads(raw))
    if (len(times) != count or times[0] < 0 or min(elapsed, rss) <= 0 or
            min(cpu, cycles, paused, longest) < 0 or longest > paused):
        raise ValueError('invalid benchmark output')
    return {
        'ops_s': count*1e9/elapsed, 'cpu_ns_op': cpu/count, 'peak_rss_mib': rss/2**20,
        'gc_count': cycles, 'gc_ms': paused/1e6, 'max_gc_ms': longest/1e6,
        **{f'p{p}_ns': times[math.ceil(count*p/100)-1] for p in (50, 95, 99)}
    }


def summarize(rounds):
    return {k: statistics.median(r[k] for r in rounds) for k in rounds[0]}


def alerts(base, current):
    # Ignore sub-millisecond changes in total GC time and tiny RSS shifts.
    slow = [k for k, (ratio, floor) in {
        'p95_ns': (1.25, 0), 'p99_ns': (1.35, 0), 'cpu_ns_op': (1.25, 0),
        'peak_rss_mib': (1.25, 2), 'gc_ms': (1.5, 1)
    }.items() if current[k] > max(base[k]*ratio, base[k]+floor)]
    if current['ops_s'] < base['ops_s']*.8:
        slow.append('ops_s')
    return slow


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('--base', help='Git commit to compare against using this harness')
    ap.add_argument('--rounds', type=int, default=5)
    ap.add_argument('--out', type=Path, default=ROOT/'performance.json')
    ap.add_argument('--strict', action='store_true', help='exit 2 on a regression')
    args = ap.parse_args()
    if args.rounds < 1 or (args.strict and not args.base) or (args.base and args.rounds < 3):
        ap.error('comparison needs at least three rounds and strict mode needs a baseline')
    refs = {'current': revision(ROOT)}
    if args.base:
        refs['base'] = revision(ROOT, args.base)
    data = {case: {key: [] for key in refs} for case in CASES}
    with tempfile.TemporaryDirectory(prefix=PROJECT+'-perf-') as tmp:
        temp = Path(tmp)
        env, toolchain = setup(temp)
        if args.base:
            base = temp/'baseline'
            snapshot(ROOT, refs['base'], base)
            dest = base/'bench/regression'
            if dest.exists():
                shutil.rmtree(dest)
            shutil.copytree(HERE, dest)
            build(base, temp/'base', env)
        build(ROOT, temp/'current', env)
        for i in range(args.rounds):
            for case, count in CASES.items():
                for key in list(refs)[::(-1 if i % 2 == 0 else 1)]:
                    with tempfile.TemporaryDirectory(dir=temp) as run_dir:
                        if HTTP:
                            shutil.copy(HERE/'handler.js', run_dir)
                        result = subprocess.run([str(temp/key),case], text=True, stdout=subprocess.PIPE,
                                                cwd=run_dir, check=True, timeout=120, env=env)
                        data[case][key].append(metrics(result.stdout, count))
    summary = {case: {key: summarize(values) for key,values in group.items()}
               for case,group in data.items()}
    regressions = {}
    for case, group in summary.items():
        current = group['current']
        print(case, {k: round(v, 3) for k, v in current.items()})
        if args.base:
            for k in alerts(group['base'], current):
                message = f"{case} {k}: {group['base'][k]:.3f} -> {current[k]:.3f}"
                print('::warning title=Performance regression::'+message)
                regressions.setdefault(case, []).append(k)
    harness = hashlib.sha256()
    for source in sorted(HERE.iterdir()):
        if source.suffix in ('.v', '.h', '.js') or source.name == 'run.py':
            harness.update(source.name.encode()+b'\0'+source.read_bytes())
    report = {'harness_sha256': harness.hexdigest(), 'schema': 1, 'project': PROJECT, 'commits': refs, 'platform': platform.platform(),
              'dirty': bool(output('git','status','--porcelain','--untracked-files=no')),
              'toolchain': toolchain, 'operations': CASES, 'runs': data, 'medians': summary,
              'regressions': regressions}
    if os.getenv('GITHUB_STEP_SUMMARY'):
        with open(os.environ['GITHUB_STEP_SUMMARY'], 'a') as stream:
            print(f"## {PROJECT} · {args.rounds} runs per revision", file=stream)
            print("|Case|Revision|ops/s|P50 ns|P95 ns|P99 ns|CPU ns/op|Peak MiB|GC stops|GC ms|Max GC ms|", file=stream)
            print("|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|", file=stream)
            for case, group in summary.items():
                for key, row in group.items():
                    values = [row[m] for m in ('ops_s','p50_ns','p95_ns','p99_ns','cpu_ns_op',
                                                'peak_rss_mib','gc_count','gc_ms','max_gc_ms')]
                    print('', case, key+' '+refs[key][:10], *[round(v,3) for v in values], '', sep='|', file=stream)
    args.out.write_text(json.dumps(report, indent=2, allow_nan=False)+'\n')
    if args.strict and regressions:
        sys.exit(2)


if __name__ == '__main__':
    main()
