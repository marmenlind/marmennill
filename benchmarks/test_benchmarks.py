"""Small protocol fixtures. No project downloads or server binaries needed."""
import json
import unittest
from collections import Counter
from pathlib import Path

from probe import HERE, edited, matches, position
from run_benchmarks import markdown, percentile


class ProbeTest(unittest.TestCase):
    def setUp(self):
        self.root = Path.cwd().resolve()
        self.uri = (self.root / "some file.cr").as_uri()

    def test_positions(self):
        source = '  "🦦" + lock + lock\n'
        with self.assertRaises(ValueError):
            position(source, 1, "lock")
        self.assertEqual(position(source, 1, "lock", 1), {"line": 0, "character": 9})
        self.assertEqual(position(source, 1, "lock", 2), {"line": 0, "character": 16})
        self.assertEqual(edited(source, {"before": 1, "text": "a = 1\nb = a"}), "  a = 1\n  b = a\n" + source)

    def test_target_link(self):
        probe = {"method": "definition", "expect": "some file.cr:4"}
        link = {"targetUri": self.uri, "targetSelectionRange": {"start": {"line": 3}}}
        self.assertTrue(matches(self.root, probe, [link]))
        link["targetUri"] = (self.root / "other.cr").as_uri()
        self.assertFalse(matches(self.root, probe, [link]))

    def test_exact_type_and_completion(self):
        probe = {"method": "hover", "symbol": "conn", "expect": "DB::Connection"}
        for label, ok in [("conn : DB::Connection+", True), ("DB::Connection", True),
                          ("conn : DB::Connection | Nil", False), ("conn : DB::ConnectionBuilder", False)]:
            reply = {"contents": {"kind": "markdown", "value": f"```crystal\n{label}\n```"}}
            self.assertEqual(matches(self.root, probe, reply), ok)
        probe = {"method": "completion", "symbol": "run"}
        self.assertTrue(matches(self.root, probe, {"items": [{"label": "run(x)"}]}))
        self.assertFalse(matches(self.root, probe, [{"label": "runner"}]))

    def test_rename_checks_all_ranges_and_new_text(self):
        sites = [{"line": n, "character": 4} for n in (1, 2)]
        probe = {"method": "rename", "file": "some file.cr", "symbol": "db", "sites": sites}
        edits = [{"range": {"start": s, "end": dict(s, character=6)}, "newText": "renamed_db"} for s in sites]
        reply = {"documentChanges": [{"textDocument": {"uri": self.uri}, "edits": edits}]}
        self.assertTrue(matches(self.root, probe, reply))
        edits[0]["newText"] = "other"
        self.assertFalse(matches(self.root, probe, reply))
        edits.pop(0)
        self.assertFalse(matches(self.root, probe, reply))


class ReportTest(unittest.TestCase):
    def setUp(self):
        self.reports = [json.loads((HERE / "results" / name).read_text())
                        for name in ("0.21.0.json", "crystalino-lavinmq.json")]

    def test_scored_probes(self):
        for project, sessions in self.reports[0]["projects"].items():
            fixture = HERE / "probes" / (project.replace("-", "_") + ".json")
            probes = json.loads(fixture.read_text())
            features = ["dirty" if "edit" in p else p["method"] for p in probes]
            for session in sessions + self.reports[1]["projects"].get(project, []):
                if session.get("failure"):
                    continue
                totals = Counter(f for f, p in zip(features, probes) if p["method"] in session["providers"])
                misses = Counter(features[i - 1] for i in session["misses"])
                self.assertEqual(session["accuracy"], {
                    f: {"total": n, "hits": n - misses[f]} for f, n in totals.items()
                })

    def test_published_results(self):
        published = (HERE / "RESULTS.md").read_text()
        for report in self.reports:
            for row in markdown(report).splitlines():
                if row.startswith("|"):
                    self.assertIn(row, published)
            for sessions in report["projects"].values():
                for session in sessions:
                    for phase, samples in session["samples"].items():
                        summary = session["latency_ms"][phase]
                        self.assertEqual(summary["n"], len(samples))
                        self.assertEqual(summary["p50"], percentile(samples, .50))
                        self.assertEqual(summary["p95"], percentile(samples, .95))
