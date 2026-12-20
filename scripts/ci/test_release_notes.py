import subprocess
import tempfile
import unittest
from pathlib import Path

import release_notes as notes


def published(tag, **flags):
    return dict({'tag_name': tag, 'draft': False, 'prerelease': False}, **flags)


class NotesTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.git('init', '-q')
        self.git('config', 'user.name', 'Release Tests')
        self.git('config', 'user.email', 'test@example.org')
        self.git('config', 'commit.gpgsign', 'false')
        self.git('config', 'tag.gpgsign', 'false')
        self.env = dict(GITHUB_REPOSITORY='example/vhttpd', GITHUB_REF_NAME='v1.11.0')
        self.commit('src/config/base.v', 'old change', "old int @[toml: 'old']")
        self.git('tag', 'v1.9.0')
        self.git('tag', 'desktop-v1.0.0')

    def git(self, *args):
        return notes.git(self.root, *args).strip()

    def commit(self, path, subject, source=''):
        file = self.root / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(source or subject)
        self.git('add', path)
        self.git('commit', '-qm', subject)
        self.env['GITHUB_SHA'] = self.git('rev-parse', 'HEAD')

    def test_stable_ancestor_and_accepted_sha(self):
        self.commit('src/old.v', 'earlier feature')
        self.git('tag', '-a', 'v1.10.0', '-m', 'stable')
        self.commit('desktop/ui.v', 'desktop only')
        self.commit('design-docs/DESKTOP_PLAN.md', 'workbench plan')
        self.git('tag', 'v1.10.1')
        self.commit('src/api.v', 'fix: repair socket')
        self.git('tag', 'v1.10.2')
        accepted = self.env.copy()
        self.commit('src/new.v', 'after accepted build')
        self.git('tag', 'v1.10.3')
        releases = [published('v1.9.0'), published('desktop-v1.0.0'), published('v1.10.0'),
                    published('v1.10.1', draft=True), published('v1.10.2', prerelease=True),
                    published('v1.10.3'), published('v1.10.4-dev.g123'), published('v2.0.0')]
        body = notes.render(accepted, releases, self.root)
        self.assertIn('compare/v1.10.0...v1.11.0', body)
        self.assertIn('问题修复', body)
        self.assertIn('repair socket', body)
        self.assertIn('sha=' + accepted['GITHUB_SHA'], body)
        for text in ['desktop only', 'workbench plan', 'earlier feature', 'after accepted build']:
            self.assertNotIn(text, body)
        desktop = notes.render(dict(accepted, GITHUB_REF_NAME='desktop-v1.1.0'), releases, self.root)
        self.assertIn('desktop-v1.0.0...desktop-v1.1.0', desktop)
        self.assertIn('desktop only', desktop)
        self.assertNotIn('repair socket', desktop)

    def test_trailers_settings_and_noise(self):
        self.commit('src/config/base.v', 'feat: raw title\n\nRelease-Note: 新增代理预算\n'
                    'Upgrade-Note: 检查容量', "limit int @[toml: 'limit']\nos.getenv('PROXY_LIMIT')")
        self.commit('src/config/base_test.v', 'test: check limits', "os.getenv('TEST_ONLY')")
        self.commit('v.mod', 'Prepare vhttpd 1.11.0')
        body = notes.render(self.env, [published('v1.9.0')], self.root)
        for text in ['新增代理预算', '检查容量', '新增 TOML 字段 `limit`', '移除 TOML 字段 `old`',
                     '新增环境变量 `PROXY_LIMIT`', 'check limits', 'SHA256SUMS']:
            self.assertIn(text, body)
        for text in ['TEST_ONLY', 'raw title', 'Prepare vhttpd']:
            self.assertNotIn(text, body)

    def test_first_release_and_empty_diff(self):
        self.commit('src/f.v', 'fix: handle @everyone <img> [x](url)')
        body = notes.render(self.env, [], self.root)
        self.assertIn('首次发布', body)
        self.assertNotIn('@everyone', body)
        self.assertNotIn('<img>', body)
        self.assertNotIn('[x](url)', body)
        self.git('tag', 'v1.10.0')
        body = notes.render(self.env, [published('v1.10.0')], self.root)
        self.assertIn('没有文件差异', body)
        self.assertNotIn('handle', body)
