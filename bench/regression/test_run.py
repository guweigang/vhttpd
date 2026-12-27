import contextlib
import io
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch
import run
from run import alerts, metrics, summarize


class Statistics(unittest.TestCase):
    def setUp(self):
        data = 'resources 10485760 2 3500000 2500000\nwindow 1000000000 200000000\n'
        self.base = metrics(data + str(list(range(100, 0, -1))), 100)

    def test_units_and_nearest_rank(self):
        self.assertEqual(self.base, dict(p50_ns=50, p95_ns=95, p99_ns=99, ops_s=100,
                                        cpu_ns_op=2000000, peak_rss_mib=10, gc_count=2,
                                        gc_ms=3.5, max_gc_ms=2.5))

    def test_missing_or_inconsistent_samples_fail(self):
        with self.assertRaises(ValueError):
            metrics('resources 1000 1 1 1\nwindow 10 3\n[1]', 2)
        with self.assertRaises(ValueError):
            metrics('resources 1000 1 1 2\nwindow 10 3\n[1]', 1)

    def test_spike_does_not_alert(self):
        spike = dict(self.base, p95_ns=1000)
        self.assertFalse(alerts(self.base, summarize([self.base, spike, self.base])))

    def test_sustained_regression(self):
        degraded = dict(self.base, p95_ns=130, ops_s=70, gc_ms=6, peak_rss_mib=14,
                        cpu_ns_op=2600000, p99_ns=150)
        self.assertEqual(set(alerts(self.base, summarize([degraded,self.base,degraded]))),
                         {'ops_s','p95_ns','p99_ns','gc_ms','peak_rss_mib','cpu_ns_op'})

    def test_gc_noise_floor(self):
        self.assertFalse(alerts(dict(self.base,gc_ms=0),dict(self.base,gc_ms=0.8)))


class Comparison(unittest.TestCase):
    def test_warning_and_strict_exit_preserve_artifact(self):
        def sample(cmd, **kwargs):
            ns = 10 if Path(cmd[0]).name == 'base' else 30
            output = f'resources 10000 0 0 0\nwindow 100 50\n[{ns}]'
            return subprocess.CompletedProcess(cmd, 0, stdout=output)

        with tempfile.TemporaryDirectory() as tmp, contextlib.ExitStack() as stack:
            report = Path(tmp)/'result.json'
            args = ['run', '--base', 'HEAD', '--rounds', '3', '--out', str(report)]
            stack.enter_context(patch.dict(os.environ, GITHUB_STEP_SUMMARY=''))
            stack.enter_context(patch('sys.argv', args))
            stack.enter_context(patch.object(run, 'CASES', {'probe': 1}))
            stack.enter_context(patch.object(run, 'setup', return_value=({}, {})))
            stack.enter_context(patch.object(run, 'output', return_value=''))
            stack.enter_context(patch.object(run, 'build'))
            stack.enter_context(patch.object(run, 'snapshot', side_effect=lambda r,s,d: d.mkdir()))
            stack.enter_context(patch('platform.platform', return_value='test'))
            stack.enter_context(patch.object(subprocess, 'run', side_effect=sample))
            log = stack.enter_context(contextlib.redirect_stdout(io.StringIO()))
            run.main()
            self.assertIn('::warning', log.getvalue())
            report.unlink()
            args.append('--strict')
            with self.assertRaises(SystemExit) as error:
                run.main()
            self.assertEqual(error.exception.code, 2)
            self.assertEqual(json.loads(report.read_text())['regressions']['probe'],
                             ['p95_ns', 'p99_ns'])


if __name__ == '__main__':
    unittest.main()
