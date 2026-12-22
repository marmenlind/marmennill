"""Offline checks for the matched workload, measurement and published tables."""
import json
import sys
import unittest
from collections import Counter
from pathlib import Path
from unittest.mock import Mock

SUITE = Path(__file__).resolve().parent / "cross_language"
sys.path.insert(0, str(SUITE))
from run_cross_language import Session, Startup, digest, markdown, members, memory, summarize
from workload import PROJECTS, STEADY, correct, edited, language_id, position, production, production_lines, typed


class ProtocolTest(unittest.TestCase):
    def test_exact_signatures(self):
        examples = [
            ("var x []*proxyPkg.Proxy", "[]*proxyPkg.Proxy"),
            ("x : LavinMQ::Server+", "LavinMQ::Server"),
            ("let mut x: Broker", "Broker"),
            ("(variable) x: list[str]", "list[str]"),
            ("(*Handle)", "*Handle"),
            ("const x: string[]", "string[]"),
        ]
        for signature, expected in examples:
            with self.subTest(signature=signature):
                def answer(line):
                    return {"contents": {"value": "```\n" + line + "\n```\n" + expected}}
                self.assertTrue(typed("x", expected, answer(signature)))
                for bad in ("x", "x: any", "x: unknown", "y: " + expected, signature + " | null"):
                    self.assertFalse(typed("x", expected, answer(bad)))
        # Unfenced Markdown prose must not match a bare type line.
        prose = {"contents": {"kind": "markdown", "value": "Returns a count.\nInt32\nSee docs."}}
        self.assertFalse(typed("x", "Int32", prose))
        self.assertTrue(typed("x", "Int32", {"contents": {"kind": "markdown", "value": "x : Int32"}}))
        self.assertTrue(typed("x", "Int32", {"contents": {"kind": "plaintext", "value": "Int32"}}))

    def test_links_and_cross_file_references(self):
        root = Path.cwd().resolve()
        a, b = root / "a.go", root / "b.go"
        span = {"start": {"line": 2, "character": 4}, "end": {"line": 2, "character": 8}}
        link = {"targetUri": b.as_uri(), "targetSelectionRange": span}
        p = {"method": "definition", "targets": [(b, 3)]}
        self.assertTrue(correct(root, "go", p, [link]))
        self.assertFalse(correct(root, "go", p, dict(link, targetUri=a.as_uri())))
        p = {"method": "references", "symbol": "List", "sites": [(a, 2, 4), (b, 2, 4)]}
        refs = [{"uri": f.as_uri(), "range": span} for f in (a, b, root / "a_test.go")]
        self.assertTrue(correct(root, "go", p, refs))
        self.assertFalse(correct(root, "go", p, refs[:1]))
        self.assertFalse(correct(root, "go", p, refs + refs[:1]))

    def test_shift_and_counts(self):
        body = edited("f() {\n  a.b()\n}\n", {"before": 2, "text": "x = f()\nx\n# note"})
        self.assertEqual(position(body, 5, "b"), {"line": 4, "character": 4})
        self.assertFalse(production("src/foo.test.ts", "ts", ["src"]))
        self.assertFalse(production("x_test.go", "go", ["."]))
        self.assertFalse(production("examples/x.rs", "rs", ["src"]))
        self.assertTrue(production("src/testament.ts", "ts", ["src"]))
        for ext, block in (("zig", ["test foo {"]), ("rs", ["#[cfg(test)]", "mod tests {"])):
            lines = ["before", "", *block, "  if x {", "  }", "}", "after"]
            self.assertEqual(list(production_lines(lines, ext)), ["before", "", "after"])

    def test_simultaneous_rss(self):
        # A compiler starts its own group and its children are not direct children.
        table = {7: (1, 7, 7), 8: (7, 8, 8), 9: (8, 8, 8), 10: (1, 7, 7), 11: (1, 11, 11)}
        self.assertEqual(members(7, table), {7, 8, 9, 10})
        stats = memory([[0, 10000000, 0, 0], [25, 1000000, 8000000, 11000000]])
        self.assertEqual(stats, dict(peak_tree_mb=12, peak_parent_mb=10,
                                     peak_child_mb=8, peak_children_mb=11))

    def test_both_dirty_replies_required(self):
        client = Mock(root=Path.cwd(), language="python", files={"f.py": "original"})
        client.ms.return_value = 10
        client.args.verbose = False
        client.requests.return_value = [
            (17, {"result": {"contents": "x: int"}}), (15, {"result": None})]
        probe = dict(file="f.py", body="changed", edit={}, queries=[
            dict(method="hover", params={}, symbol="x", expect="int"),
            dict(method="definition", params={}, targets=[])])
        row = Session.query(client, probe)
        self.assertFalse(row["hit"])
        self.assertEqual([r["ms"] for r in row["replies"]], [7, 5])
        self.assertEqual([r["hit"] for r in row["replies"]], [True, False])
        stats = summarize([row], [{"method": "dirty"}])
        self.assertEqual(stats["hits"], 0)
        self.assertEqual(stats["latency_ms"]["dirty"], dict(n=1, p50=7, p95=7))
        self.assertEqual([c.args for c in client.change.call_args_list],
                         [("f.py", "changed"), ("f.py", "original")])

    def test_only_verified_replies_contribute_latency(self):
        probes = [{"method": m} for m in ("hover", "definition", "references", "completion", "rename")]
        rows = [dict(hit=hit, replies=[dict(method=p["method"], ms=ms, hit=hit)])
                for p, hit, ms in zip(probes, [True, False, False, True, True], [23, .01, 500, 35, .02])]
        stats = summarize(rows, probes)
        self.assertEqual(stats["latency_ms"]["steady"], dict(n=2, p50=23, p95=35))
        self.assertEqual(stats["latency_ms"]["dirty"], dict(n=0, p50=None, p95=None))

    def test_readiness_requires_progress(self):
        s = Startup("rust", [])
        s.observe("experimental/serverStatus", {"quiescent": True}, 10)
        self.assertIsNone(s.settled(1000))
        for token, name in enumerate(["Indexing", "cargo check"]):
            s.observe("$/progress", {"token": token, "value": {"kind": "begin", "title": name}}, 20+token)
        s.observe("$/progress", {"token": 88, "value": {"kind": "end"}}, 30)
        s.observe("$/progress", {"token": 0, "value": {"kind": "end"}}, 40)
        self.assertIsNone(s.settled(1000))
        s.observe("$/progress", {"token": 1, "value": {"kind": "end"}}, 100)
        self.assertIsNone(s.settled(849))
        self.assertEqual(s.settled(850), 100)
        s = Startup("crystal_marmennill", [])
        s.observe("$/progress", {"token": "workspace/compile/1", "value": {"kind": "begin", "title": "Compiling"}}, 10)
        s.observe("$/progress", {"token": "workspace/compile/1", "value": {"kind": "end", "message": "Superseded."}}, 50)
        self.assertIsNone(s.ready)
        s.observe("$/progress", {"token": "workspace/compile/2", "value": {"kind": "begin", "title": "Compiling"}}, 60)
        s.observe("$/progress", {"token": "workspace/compile/2", "value": {"kind": "end", "message": "Cancelled."}}, 80)
        self.assertIsNone(s.ready)
        s.observe("marmennill/projectStatus", {"state": "warm_stale"}, 100)
        self.assertIsNone(s.settled(1000))
        s.observe("marmennill/projectStatus", {"state": "ready"}, 1100)
        self.assertEqual(s.restore, ["warm_stale", 100])
        self.assertEqual(s.settled(2000), 1100)
        s = Startup("python", ["a", "b"])
        s.observe("textDocument/publishDiagnostics", {"uri": "a", "diagnostics": []}, 100)
        self.assertIsNone(s.settled(1000))
        s = Startup("zig", ["a"])
        s.observe("$/progress", {"token": 7, "value": {"kind": "begin", "title": "Loading build configuration"}}, 10)
        s.observe("textDocument/publishDiagnostics", {"uri": "a", "diagnostics": []}, 100)
        s.observe("$/progress", {"token": 7, "value": {"kind": "end", "message": "Success"}}, 200)
        self.assertIsNone(s.settled(1000, 900))
        self.assertEqual(s.settled(1650, 900), 200)


class PublicationTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.report = json.loads((SUITE / "results/0.21.0.json").read_text())

    def test_matched_probes(self):
        self.assertEqual(self.report["projects"].keys(), PROJECTS.keys())
        self.assertEqual(len(PROJECTS), 7)
        self.assertEqual(len(set(map(language_id, PROJECTS))), 6)
        crystal = json.loads((SUITE.parent / "results/0.21.0.json").read_text())
        self.assertEqual(self.report["sha256"]["marmennill"], crystal["sha256"]["marmennill"])
        setup = (SUITE / "setup_ecosystem.sh").read_text()
        for lang, data in self.report["projects"].items():
            with self.subTest(language=lang):
                self.assertIn(f'checkout {data["project"]} {data["sha"]}', setup)
                path = SUITE / "probes" / f"{lang}.json"
                self.assertEqual(data["probe_sha256"], digest(path))
                probes = json.loads(path.read_text())
                self.assertEqual(len({p["file"] for p in probes}), 5)
                self.assertEqual(sum("diagnostic" in p for p in probes), 1)
                self.assertIn("actions", data["warm"])
                self.assertIn("diagnostic", data["warm"])
                self.assertEqual(Counter(p["method"] for p in probes), dict(
                    definition=6, hover=6, typeDefinition=4, references=4, completion=4, rename=2, dirty=4))
                cold = data["cold"]
                self.assertEqual(len(cold["probes"]), 30)
                for p, row in zip(probes, cold["probes"]):
                    methods = [p["method"]]
                    if p["method"] == "dirty":
                        self.assertEqual(len(p["edit"]["text"].splitlines()), 3)
                        self.assertGreaterEqual(p["below"]["line"], p["edit"]["before"])
                        methods = ["hover", "definition"]
                    if p["method"] == "references":
                        self.assertGreaterEqual(len(p["expect"]), 3)
                        self.assertGreaterEqual(len({s.split(":")[0] for s in p["expect"]}), 2)
                    self.assertEqual([r["method"] for r in row["replies"]], methods)
                    self.assertEqual(row["hit"], all(r["hit"] for r in row["replies"]))
                for key, value in summarize(cold["probes"], probes).items():
                    self.assertEqual(cold[key], value)
                for phase, methods in (("steady", STEADY), ("dirty", ("dirty",))):
                    correct = [r for p, row in zip(probes, cold["probes"]) if p["method"] in methods
                               for r in row["replies"] if r["hit"]]
                    self.assertEqual(cold["latency_ms"][phase]["n"], len(correct))

    def test_lifecycle_and_memory(self):
        for name, data in self.report["projects"].items():
            for phase in ("cold", "warm"):
                with self.subTest(language=name, phase=phase):
                    session = data[phase]
                    self.assertEqual(session["exit_code"], 0)
                    self.assertNotIn("shutdown_error", session)
                    self.assertTrue(session["events"])
                    self.assertLessEqual(session["ready_ms"], session["analysis_ms"])
                    first = next(n for n in session["navigation"] if n["hit"])
                    self.assertAlmostEqual(session["first_ms"], first["at_ms"] + first["replies"][0]["ms"])
                    for key, expected in memory(session["rss_samples"]).items():
                        self.assertEqual(session[key], expected)
                    if phase == "cold":
                        self.assertGreaterEqual(session["probes"][0]["at_ms"], session["analysis_ms"])
                        self.assertGreaterEqual(session["peak_tree_mb"], session["tree_mb"])

    def test_published_charts_and_markdown(self):
        published = (SUITE.parent / "CROSS_LANGUAGE.md").read_text(encoding="utf-8")
        self.assertFalse(any(line.startswith("|") for line in published.splitlines()))
        for stem in ("cross-language-scorecard", "cross-language-features"):
            for theme in ("light", "dark"):
                self.assertIn(f"./assets/{stem}-{theme}.svg", published)

        md_rows = [line for line in markdown(self.report).splitlines() if line.startswith("|")]
        self.assertEqual(len(md_rows), 5 * (len(PROJECTS) + 2))

        sys.path.insert(0, str(SUITE.parent))
        import charts
        generated = charts.build_all(xlang_report=self.report)
        scorecard = generated["cross-language-scorecard-light.svg"]
        features = generated["cross-language-features-light.svg"]
        for needle in ("474.1 ms", "1,934.8 MB", "3,352.3 MB", "1,691.4 MB"):
            self.assertIn(needle, scorecard)
        for needle in ("30/30", "25/30", "127.1 ms", "42.2 MB", "17.4 MB", "21a0b11", "6a3d2ad", "3e85c6c", "6d8c856", "d1be912"):
            self.assertIn(needle, features)


if __name__ == "__main__":
    unittest.main()
