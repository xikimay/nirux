from contextlib import redirect_stdout
from io import StringIO
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

from scripts import performance_report


class PerformanceReportTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)

    def test_comparison_only_flags_large_changes(self):
        baseline = self.root / "previous.json"
        groups = ["History", "Files", "Memory", "Checkpoint", "CI log", "Usage", "iPhone"]

        def report(values, commit):
            log = "unrelated output\n" + "".join(f"NIRUX_PERF|{g} · a|{n}|{n+1}\n" for g, n in zip(groups, values))
            with redirect_stdout(StringIO()) as out:
                performance_report.timings(log, baseline, commit)
            return out.getvalue()

        self.assertNotIn("**Review", report([1] * 7, "first"))
        summary = report([1.3, 0.8, 2, 1, 1, 1, 1], "second")
        self.assertIn("Compared with first", summary)
        self.assertLess(summary.index("Memory ·"), summary.index("History ·"))
        self.assertEqual(summary.count("**Review"), 1)
        self.assertIn("**Review +100.0%**", summary)
        self.assertIn("-20.0%", summary)
        saved = baseline.read_text()
        with self.assertRaises(ValueError):
            report([1], "partial")
        self.assertEqual(baseline.read_text(), saved)

    def test_coverage_keeps_selection_index_and_reports_peaks(self):
        log = """SF:/repo/Sources/App/File.swift
DA:5,0
DA:7,99
DA:8,1200
DA:9,18446744073709551615
SF:/repo/NiruxCore/Sources/Core/Other.swift
DA:2,100
SF:/repo/Sources/App/Unused.swift
DA:3,0
"""
        index = subprocess.run(
            ["awk", "-v", "class=Example", "-v", f"counts={self.root}/counts",
             "-f", str(Path(__file__).with_name("coverage-index.awk"))],
            input=log, text=True, capture_output=True, check=True,
            env={**os.environ, "GITHUB_WORKSPACE": "/repo"},
        )
        self.assertEqual(index.stdout, "Sources/App/File.swift Example\nSources/Core/Other.swift Example\n")
        (self.root / "second").write_text("700 6 Another Sources/App/File.swift\n")
        with redirect_stdout(StringIO()) as out:
            performance_report.coverage(self.root, "https://example.org")
        summary = out.getvalue()
        self.assertIn("1,200 | [Sources/App/File.swift:8]", summary)
        self.assertIn("NiruxCore/Sources/Core/Other.swift#L2", summary)
        self.assertNotIn("Another", summary)
        self.assertNotIn("Unused", summary)
