import csv
import io
import json
import unittest

from summarize import summarize


class SummaryTest(unittest.TestCase):
    def test_grouping_conditional_stage_and_slowest_requests(self):
        lines = ['unrelated\n']
        for n in range(1, 202):
            row = dict(listener='web', pipeline='example', status=500 if n == 201 else 200,
                       total_ns=n * 1000, stages_ns={'vjsx_gc': 2500} if n == 199 else {})
            lines.append('[http.profile] ' + json.dumps(row) + '\n')
        output = io.StringIO()
        summarize(lines, output)
        rows = {(r['status'], r['stage']): r for r in csv.DictReader(output.getvalue().splitlines())}
        total = rows['200', 'total']
        self.assertEqual([float(total[key]) for key in ('p50_us', 'p95_us', 'p99_us', 'tail_mean_us')],
                         [100, 190, 198, 199.5])
        self.assertEqual(rows['200', 'vjsx_gc']['tail_observed'], '1')
        self.assertEqual(rows['200', 'vjsx_gc']['observed'], '1')
        self.assertEqual(rows['500', 'total']['requests'], '1')
        self.assertNotIn(('500', 'vjsx_gc'), rows)

    def test_missing_or_truncated_logs_fail(self):
        for lines in ([], ['[http.profile] {']):
            with self.assertRaises(ValueError):
                summarize(lines, io.StringIO())
