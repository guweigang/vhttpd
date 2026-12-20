"""Build release notes from the accepted Git history without executing commit text."""
from collections import Counter
from pathlib import Path
import re
import subprocess

ROOT = Path(__file__).resolve().parents[2]
AREAS = {'src/executor': '执行器', 'src/worker': 'Worker 调度', 'src/ws': 'WebSocket',
         'src/config': '配置解析', 'src': '服务运行时', 'desktop': '工作台',
         'src/feishu': '飞书集成', 'admin/ui': '管理界面', 'tests/e2e': '端到端测试',
         'scripts/ci': '构建与发布', '.github/workflows': '持续集成'}


def git(root, *args):
    return subprocess.check_output(['git', *args], cwd=root).decode('utf-8', 'replace')


def previous_release(tag, sha, releases, root=ROOT):
    """Ignore unpublished tags, other products and unrelated release branches."""
    prefix, version = tag.rsplit('v', 1)
    current = tuple(map(int, version.split('.')))
    candidates = []
    for release in releases:
        name = release['tag_name']
        match = re.fullmatch(prefix + r'v(\d+)\.(\d+)\.(\d+)', name)
        if not match or release['draft'] or release['prerelease']:
            continue
        number = tuple(map(int, match.groups()))
        if number < current:
            candidates.append((number, name))
    for _, name in sorted(candidates, reverse=True):
        result = subprocess.run(['git', 'merge-base', '--is-ancestor', 'refs/tags/' + name, sha],
                                cwd=root)
        if result.returncode == 0:
            return name
        if result.returncode != 1:
            result.check_returncode()
    return None


def plain(text):
    # A commit subject must not inject a link, HTML, mention or CI ownership marker.
    text = ' '.join(text.split())
    if len(text) > 240:
        text = text[:239] + '…'
    return re.sub(r'([\\`*_\[\]<>~|])', r'\\\1', text.replace('@', '＠').replace('&', '&amp;'))


def category(subject):
    kind = re.split(r'[:(!]', subject, maxsplit=1)[0].lower()
    if re.match(r'^[\w-]+(?:\([^)]+\))?!:', subject):
        return '升级注意事项'
    if kind in ('fix', 'bugfix', 'hotfix', 'revert'):
        return '问题修复'
    if kind in ('perf', 'performance'):
        return '性能优化'
    if kind in ('test', 'tests', 'bench', 'docs'):
        return '测试与文档'
    if kind in ('ci', 'build', 'chore', 'release'):
        return '构建与发布'
    return '功能与改进'


def settings(root, revision):
    # Compare names at the two endpoints so moves and repeated annotations cancel out.
    result = subprocess.run(['git', 'grep', '-h', '-E', 'toml:|os[.]getenv', revision,
                             '--', 'src/*.v', ':(exclude)src/*_test.v'],
                            cwd=root, stdout=subprocess.PIPE)
    if result.returncode not in (0, 1):
        result.check_returncode()
    source = '\n'.join(line for line in result.stdout.decode('utf-8', 'replace').splitlines()
                       if not line.lstrip().startswith('//'))
    return (set(re.findall(r"@\[toml:\s*'([\w.-]+)'", source)),
            set(re.findall(r"os\.getenv\('([A-Z][A-Z0-9_]+)'\)", source)))


def configuration_changes(root, base, sha):
    lines = []
    for label, before, after in zip((' TOML 字段', '环境变量'), settings(root, base), settings(root, sha)):
        for action, keys in [('新增', after - before), ('移除', before - after)]:
            if keys:
                names = '、'.join(f'`{key}`' for key in sorted(keys)[:12])
                suffix = f' 等 {len(keys)} 项' if len(keys) > 12 else ''
                lines.append(f'- {action}{label} {names}{suffix}')
    return lines


def render(env, releases, root=ROOT):
    tag, sha = env['GITHUB_REF_NAME'], env['GITHUB_SHA']
    repo = 'https://github.com/' + env['GITHUB_REPOSITORY']
    if git(root, 'rev-parse', '--is-shallow-repository').strip() != 'false':
        raise ValueError('Release notes require full Git history and tags')
    previous = previous_release(tag, sha, releases, root)
    base = 'refs/tags/' + previous if previous else None
    revision = f'{base}..{sha}' if base else sha
    # Scope both the history and the net diff. A mixed commit can affect both products.
    paths = (['desktop', 'design-docs/DESKTOP*', '.github/workflows/workbench*', '.github/workflows/release.yml',
              'scripts/ci/*release*'] if tag.startswith('desktop-') else
             [':(exclude)desktop', ':(exclude)design-docs/DESKTOP*', ':(exclude)website',
              ':(exclude).github/workflows/workbench*'])
    tree = base or git(root, 'hash-object', '-t', 'tree', '/dev/null').strip()
    files = git(root, 'diff', '--name-only', '-z', tree, sha, '--', *paths)
    changed = list(filter(None, files.split('\0')))
    areas = Counter('/'.join(p.split('/')[:2]) if p.count('/') >= 2 else p.split('/')[0]
                    for p in changed)
    fmt = ('%H%x00%s%x00%(trailers:key=Release-Note,valueonly,unfold)'
           '%x00%(trailers:key=Upgrade-Note,valueonly,unfold)')
    log = git(root, 'log', '--no-merges', '-z', '--format=' + fmt, revision, '--', *paths)
    fields = log.split('\0')[:-1]
    groups = {key: [] for key in ('升级注意事项', '功能与改进', '性能优化', '问题修复',
                                   '构建与发布', '测试与文档')}
    seen = set()
    for index in range(0, len(fields), 4):
        commit, subject, notes, upgrades = fields[index:index + 4]
        entries = [('升级注意事项', line) for line in upgrades.splitlines()]
        if notes.strip():
            entries.extend((category(subject), line) for line in notes.splitlines())
        elif not re.match(r'(?i)^(prepare (vhttpd|workbench) v?\d+\.\d+\.\d+$|fixup! |squash! )', subject):
            entries.append((category(subject), subject))
        for group, entry in entries:
            entry = plain(entry)
            if entry and entry not in seen:
                seen.add(entry)
                groups[group].append(f'- {entry} ([{commit[:8]}]({repo}/commit/{commit}))')

    comparison = (f'[完整变更 {previous} → {tag}]({repo}/compare/{previous}...{tag})'
                  if previous else f'[首次发布的代码记录]({repo}/commits/{sha})')
    lines = [f'## {tag} 更新摘要', '', comparison, '']
    if changed:
        highlights = '、'.join(plain(AREAS.get(area, area)) for area, _ in areas.most_common(5))
        lines += [f'本次涉及 {len(changed)} 个文件，主要变更集中在{highlights}。', '']
        if base and not tag.startswith('desktop-'):
            groups['升级注意事项'][:0] = configuration_changes(root, base, sha)
    else:
        lines += ['与上一版相比，本产品范围内没有文件差异。', '']
    for group, items in groups.items():
        if items and changed:
            lines += ['### ' + group, '', *items[:12], '']
            if len(items) > 12:
                lines += [f'另有 {len(items) - 12} 条，见上方完整变更。', '']
    lines += ['### 下载与安装', '',
              f'请先核对 [SHA256SUMS]({repo}/releases/download/{tag}/SHA256SUMS)，'
              f'再按[中文安装说明]({repo}/releases/download/{tag}/INSTALL-zh.txt)操作。',
              'macOS 包未经 Apple 签名或公证，首次打开可能触发系统提示。', '',
              f'<!-- vhttpd-stable-ci sha={sha} -->', '']
    return '\n'.join(lines)
