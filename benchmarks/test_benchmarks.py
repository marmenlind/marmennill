"""Offline checks for the protocol, frozen workload and published comparison."""
import hashlib
import json
import math
import tempfile
import unittest
from collections import Counter
from pathlib import Path
from unittest.mock import Mock, patch

from probe import (HERE, SUITE_VERSION, _scope_info, apply_text_edits, completion_rank, coordinate,
                   edited, fixture, load, matches, params, position, read_suite)
from projects import PINS, PROJECTS, discover_main
from run_benchmarks import (CLEAR_LS_CONFIGS, CORE_FEATURES, EXTRA_FEATURES, FEATURES, MICROLITE_CONFIGS,
                            SERVERS, advertised_providers, cursor, markdown, measure, percentile,
                            probe_feature, probe_is_mutating, probe_required_provider, response,
                            schedule, score, summarize, time_command)
from sample_probes import sample, write_suite


class FixtureTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        (self.root / "src").mkdir()
        (self.root / "shard.yml").write_text("""
name: 'sample' # primary shard
targets:
  missing:
    main: src/missing.cr
  other:
    main: "src/other.cr"
  sample:
    main: src/app.cr  # preferred
dependencies:
  lib:
    main: src/driver.cr
""", encoding="utf-8")
        for file in ("sample", "app", "other", "driver"):
            (self.root / f"src/{file}.cr").write_text("value = 1\n", encoding="utf-8")

    def test_discovery_and_override(self):
        self.assertEqual(discover_main(self.root, "src/driver.cr"), "src/driver.cr")
        self.assertEqual(discover_main(self.root), "src/app.cr")
        (self.root / "src/app.cr").unlink()
        self.assertEqual(discover_main(self.root), "src/other.cr")
        (self.root / "src/other.cr").unlink()
        self.assertEqual(discover_main(self.root), "src/sample.cr")
        with self.assertRaises(ValueError):
            discover_main(self.root, "src/missing.cr")
        (self.root / "src/sample.cr").unlink()
        with self.assertRaises(ValueError):
            discover_main(self.root)

    def test_targetless_library(self):
        (self.root / "shard.yml").write_text("name: sample\n", encoding="utf-8")
        self.assertEqual(discover_main(self.root), "src/sample.cr")
        self.assertEqual(discover_main(self.root, "src/driver.cr"), "src/driver.cr")

    def test_inline_target(self):
        (self.root / "shard.yml").write_text("name: sample\ntargets:\n  sample: {main: 'src/app.cr'}\n", encoding="utf-8")
        self.assertEqual(discover_main(self.root), "src/app.cr")

    def test_envelope_and_legacy_load(self):
        path = self.root / "suite.json"
        probes = [dict(method="hover", file="src/app.cr", symbol="value", line=1, column=1,
                       group="local", expect="Int32")]
        data = dict(suite_version=SUITE_VERSION, seed=7, crystal_version="1.22.3", crystal_commit="3462c0774",
                    repo_commit="uncommitted", project="sample", repo="sample", probe_count=1, probes=probes)
        write_suite(path, data)
        self.assertEqual(read_suite(path), data)
        loaded = load(self.root, "sample", path)
        with self.assertRaises(ValueError):
            load(self.root, "different", path)
        for change in (dict(suite_version="v1"), dict(suite_version="v99"), dict(probe_count=0), dict(probes={}),
                       dict(seed="7"), dict(repo_commit=None)):
            path.write_text(json.dumps(dict(data, **change)), encoding="utf-8")
            with self.assertRaises(ValueError, msg=change):
                load(self.root, "sample", path)
        path.write_text(json.dumps(probes), encoding="utf-8")
        self.assertEqual(loaded, load(self.root, "sample", path))

    def test_small_repository_and_seed(self):
        facts = Mock()
        facts.candidates.return_value = [dict(method="hover", file="src/app.cr", line=i, column=1,
                                              symbol="value", group="local") for i in range(10)]
        draw = sample(facts, 13, strict=False)
        self.assertEqual(len(draw), 10)
        self.assertEqual(draw, sample(facts, 13, strict=False))
        self.assertNotEqual(draw, sample(facts, 42, strict=False))
        with self.assertRaises(ValueError):
            sample(facts)


class ProbeTest(unittest.TestCase):
    def setUp(self):
        self.root = Path.cwd().resolve()
        self.uri = (self.root / "some file.cr").as_uri()

    def test_positions(self):
        source = '  "🦦" + lock + lock\n'
        with self.assertRaises(ValueError):
            position(source, 1, "lock")
        for i, col in enumerate((9, 16), 1):
            pos = {"line": 0, "character": col}
            self.assertEqual(position(source, 1, "lock", i), pos)
            self.assertEqual(coordinate(source, 1, col, "lock"), pos)
        self.assertEqual(edited(source, {"before": 1, "text": "a = 1\nb = a"}), "  a = 1\n  b = a\n" + source)

    def test_target_link_and_portable_targets(self):
        probe = {"method": "definition", "expect": ["lib/x.cr:5", "@crystal/some file.cr:4"]}
        link = {"targetUri": self.uri, "targetSelectionRange": {"start": {"line": 3}}}
        with patch("probe.stdlib", return_value=self.root):
            self.assertTrue(matches(self.root, probe, [link]))
            link["targetUri"] = (self.root / "lib/x.cr").as_uri()
            self.assertFalse(matches(self.root, probe, [link]))
            link["targetSelectionRange"]["start"]["line"] = 4
            self.assertTrue(matches(self.root, probe, [link]))

    def test_exact_type_and_completion(self):
        probe = {"method": "hover", "symbol": "conn", "expect": "DB::Connection"}
        for label, ok in [("conn : DB::Connection+", True), ("DB::Connection", True),
                          ("DB::Session#conn() : DB::Connection", True),
                          ("# DB::Session\ndef conn() : DB::Connection", True),
                          ("# DB::Session\ndef self.conn() : DB::Connection", True),
                          ("other : DB::Connection", False),
                          ("conn : DB::Connection | Nil", False), ("conn : DB::ConnectionBuilder", False),
                          ("conn : ~DB::Connection", False)]:
            reply = {"contents": {"kind": "markdown", "value": f"```crystal\n{label}\n```"}}
            self.assertEqual(matches(self.root, probe, reply), ok, label)
        for mod in ("private", "protected", "abstract"):
            p_mod = {"method": "hover", "symbol": "move_next", "expect": "Bool"}
            self.assertTrue(matches(self.root, p_mod, {"contents": {"value": f"{mod} def move_next : Bool"}}), mod)
        self.assertTrue(matches(self.root, {"method": "hover", "symbol": "x", "expect": "Hash(Tuple(String, String), Array(String))"},
                                {"contents": {"value": "x : Hash({String, String}, Array(String))"}}))
        self.assertTrue(matches(self.root, {"method": "hover", "symbol": "x", "expect": "Array(Tuple(A::B, C | Nil))"},
                                {"contents": {"value": "x : Array({A::B, C?})"}}))
        self.assertFalse(matches(self.root, {"method": "hover", "symbol": "x", "expect": "Tuple(a: Int32)"},
                                 {"contents": {"value": "x : {a: Int32}"}}))
        for raw, exp, ok in [("Mutex", "Sync::Mutex", True), ("::Mutex", "Sync::Mutex", True),
                             ("Array(Mutex?)", "Array(Sync::Mutex | Nil)", True), ("Foo::Mutex", "Sync::Mutex", False),
                             ("HTTP::Params", "URI::Params", True), ("Foo::HTTP::Params", "URI::Params", False),
                             ("~String", "String", False)]:
            self.assertEqual(matches(self.root, {"method": "hover", "symbol": "x", "expect": exp},
                                     {"contents": {"value": f"x : {raw}"}}), ok, raw)
        probe = {"method": "completion", "symbol": "run"}
        self.assertTrue(matches(self.root, probe, {"items": [{"label": "run(x)"}]}))
        self.assertFalse(matches(self.root, probe, [{"label": "runner"}]))
        for result in (None, []):
            self.assertEqual(response(self.root, probe, {"result": result}), "empty")
        self.assertEqual(response(self.root, probe, {"error": {"code": -1}}), "error")

    def test_inlay_label_and_position(self):
        probe = dict(method="inlayHint", symbol="db", pos=dict(line=1, character=3), expect="(DB | Nil)")
        hint = dict(position=dict(line=1, character=5), label=[{"value": ": "}, {"value": "DB?"}])
        self.assertTrue(matches(self.root, probe, [hint]))
        hint["position"]["character"] -= 1
        self.assertFalse(matches(self.root, probe, [hint]))

    def check_inlay(self, source, symbol, expected, good, *bad, other=None, other_file="types.cr"):
        with self.subTest(symbol=symbol, expected=expected, source=source), tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "main.cr").write_text(source, encoding="utf-8")
            if other:
                (root / other_file).parent.mkdir(parents=True, exist_ok=True)
                (root / other_file).write_text(other, encoding="utf-8")
            line = next(i for i, row in enumerate(source.splitlines(), 1) if symbol + " =" in row)
            pos = position(source, line, symbol)
            probe = dict(method="inlayHint", file="main.cr", symbol=symbol, pos=pos, expect=expected)
            end = dict(pos, character=pos["character"] + len(symbol))
            self.assertTrue(matches(root, probe, [dict(position=end, label=": " + good)]))
            for wrong in bad:
                hint = dict(position=end, label=": " + wrong)
                self.assertFalse(matches(root, probe, [hint]), wrong)
                self.assertFalse(matches(root, probe, [dict(hint, tooltip=expected)]), wrong)

    def test_inlay_paths_are_relative_to_the_binding(self):
        source = ('module DB; def previous; items.each do |item|; range = item || begin\n'
                  'span(start: "end", # end\n end: 42); end; end; end; db = connect\n'
                  'class Pool::Worker; class Options; end; worker = connect; end\n'
                  'class ::Other; outside = connect; end; end; top = connect')
        path = "DB::Pool::Options"
        self.check_inlay(source, "db", path, "Pool::Options", "Other::Options", "Pool::Wrong", "Options")
        self.check_inlay(source, "db", "Hash(DB::Connection, DB::Pool::Options)", "Hash(Connection, DB::Pool::Options)")
        self.check_inlay(source, "db", "Proc(DB::Connection?, Int32)", "Proc((DB::Connection | Nil), Int32)")
        self.check_inlay(source, "db", "Array(DB::Connection | Nil)", "Array(Connection?)", "Array(Connection)")
        self.check_inlay(source, "worker", "DB::Pool::Worker", "Worker")
        self.check_inlay(source, "worker", path, path, "Options")
        for symbol in ("outside", "top"):
            self.check_inlay(source, symbol, path, path, "Pool::Options")

    def test_inlay_rejects_forward_declarations_aliases_and_shadowed_roots(self):
        for body in ('tag = "ready" if active; db = connect; class Options; end',
                     "Options :Int32 = 1; db = connect", "Options : Int32 = 1; db = connect",
                     "db = connect; private Options : Int32 = 1", "db = connect; ::DB::Worker::Options : Int32 = 1",
                     "alias Options = String; db = connect", "db = connect; private alias Options = Int32",
                     "class Box(Options); db = connect; end", "def run(x : Options) forall Options; db = connect; end"):
            source = f"module DB; class Options; end; class Worker; {body}; end; end"
            self.check_inlay(source, "db", "DB::Options", "DB::Options", "Options")
        source = "class Item; end; module DB; class Item; end; db = connect; end"
        self.check_inlay(source, "db", "DB::Item | Item", "Item | ::Item", "Item | Item")
        self.check_inlay(source, "db", "Tuple(DB::Item, Item)", "Tuple(Item, ::Item)", "Tuple(Item, Item)")

    def test_inlay_checks_shadowing_in_reopened_namespaces_across_files(self):
        for file in ("types.cr", "support/types.cr"):
            source = (f'require "./{file.removesuffix(".cr")}"\nmodule DB; class Worker; def run; '
                      'result = [DB::Options.new].first; end; end; end')
            for declaration in ("alias Options = String", "class Options; end"):
                other = f"module DB; class Options; end; class Worker; {declaration}; end; end"
                for scope in ("Worker", "Worker::Job"):
                    self.check_inlay(source.replace("Worker", scope), "result", "DB::Options", "DB::Options", "Options",
                                     other=other, other_file=file)
            self.check_inlay(source, "result", "DB::Options", "Options",
                             other="module DB; class Options; end; class Peer; alias Options = String; end; end", other_file=file)

    def test_inlay_root_shadowing_and_relative_aliases(self):
        source = "class Payload; end; class Box(Payload); found = fetch; end"
        self.check_inlay(source, "found", "Payload", "::Payload", "Payload")
        source = "class Item; end; module DB; class Item; end; found = fetch; alias Token = String; class Mutex; end; end"
        for name in ("Item", "Token", "Mutex"):
            self.check_inlay(source, "found", name, "::" + name, name)
        self.check_inlay(source, "found", "Array(Item)", "Array(::Item)", "Array(Item)")
        for expected in ("HTTP::Params", "URI::Params"):
            self.check_inlay("module HTTP; alias Params = URI::Params; p = make_p; end", "p", expected, "Params", "::Params")
        self.check_inlay("module Sync; class Mutex; end; m = make_m; end", "m", "Sync::Mutex", "Mutex")

    def test_inlay_uninstantiated_parameter(self):
        source = "class Box(T); def run(x : T); found = [x]; end; end"
        self.check_inlay(source, "found", "Array(T)", "Array(T)", "Array(U)", "Array(::T)")
        self.check_inlay(source, "found", "Array(T)", "Array(::T)", "Array(T)", other="class T; end")
        self.check_inlay(source, "found", "::T", "::T", "T", other="class T; end")
        self.check_inlay(source, "found", "T::Item", "::T::Item", "T::Item")
        self.check_inlay(source, "found", "App::T", "App::T", "T")
        for definition in ("class Box(Payload); def run(x : Payload); found = [x]; end; end",
                           "def self.run(x : Payload) forall Payload; found = [x]; end"):
            source = f"module App; class Payload; end; {definition}; end"
            self.check_inlay(source, "found", "Array(Payload)", "Array(Payload)", "Array(::Payload)")
            self.check_inlay("class Payload; end; " + source, "found", "Array(Payload)", "Array(::Payload)", "Array(Payload)")

    def test_inlay_shadowed_stdlib_and_shard_roots(self):
        for name in ("Value", "Time", "Path", "Box", "Slice", "Redis"):
            source = f"class Container({name}); def run; found = fetch; end; end"
            self.check_inlay(source, "found", name, "::" + name, name,
                             other="class Redis; end", other_file="lib/redis/src/redis.cr")

    def test_inlay_nil_first_and_grouped_unions(self):
        source = "module DB; class Nil; end; class Connection; end; found = maybe; end"
        for pattern in ("{}", "Array({})", "Hash(String, {})", "Proc({}, Int32)", "Proc(Int32, {})"):
            wrap = pattern.format
            self.check_inlay(source, "found", wrap("Nil | DB::Connection"), wrap("Connection?"), wrap("Nil | Connection"))
            self.check_inlay(source, "found", wrap("(DB::Connection | Nil)"), wrap("Connection?"), wrap("Connection"))
            self.check_inlay(source, "found", wrap("(DB::Connection | String)"), wrap("Connection | String"))
            for union in ("DB::Nil | DB::Connection", "DB::Connection | DB::Nil"):
                self.check_inlay(source, "found", wrap(union), wrap(union), wrap("Connection?"))
        self.check_inlay(source, "found", "DB::Connection | String | Nil", "(Connection | String)?")

    def test_inlay_default_argument_type_does_not_declare_a_constant(self):
        source = "module DB; found = connect; def format(text : String = name); end; end"
        self.check_inlay(source, "found", "String", "String", "DB::String")

    def check_after_worker(self, body):
        source = f"module DB\nabstract class Worker(Options)\n{body}\nend\nclass Options; end\nfound = connect\nend"
        self.check_inlay(source, "found", "DB::Options", "Options", "Worker::Options")

    def test_inlay_end_fields_and_interpolation_comments(self):
        for body in ("record Span,\n start : Int32,\n end : Int32", "def foo(\n end : Int32\n); end", 's = "#{1 # "\n}"'):
            self.check_after_worker(body)
        for accessor in "getter? getter! setter property? property! class_getter class_property".split():
            self.check_after_worker(f"{accessor} end : Bool")

    def test_inlay_scope_after_calls_operators_and_literals(self):
        for body in ("val = cond ? begin; 1; end : 2", "val = cond ? case y; when 1; 2; else; 3; end : 4",
                     "val = cond ? items.all? do |i| i > 0 end : false", "call(end: 1, foo: {end: 2})",
                     "x = risky rescue if cond; 1; else; 2; end", "x = risky ensure unless cond; 1; else; 2; end",
                     "value = 4; value /= 2", "items.select(1)", "lib C; fun select(x : Int32); end",
                     "items.\n select { |x| x > 0 }", "select\nwhen ch.receive\nend",
                     "def run(union = false); union ? 1 : 2; end", "def run(union); if union; union.types; end; end",
                     "def run(items); return items[0]? if items; end", "lib C; union Value; x : Int32; end; end",
                     "def run(items)\n return unless items.all? do |item|\n item > 0\n end\nend",
                     "def run\n return if ready\n return unless active\n value = if ready; 1; else; 2; end\nend",
                     "case x; when 1; items.\n select\nwhen 2; 3; end", "r = %r{a{b}end}",
                     *(f"op = :{op} if ready" for op in ("+", "-", "/", "==", "[]", "[]=", "select", "size=")),
                     *(f"r = %{kind}(class Bad; end; end)" for kind in "rqQwix")):
            self.check_after_worker(body)

    def test_inlay_ignores_unexpanded_macro_declarations(self):
        for body in ("class Options; end", "{% if flag?(:x) %} class Box; end {% else %} struct Box; end {% end %}"):
            source = f"module DB\nclass Worker\nmacro make\n{body}\nend\nfound = connect\nend\nend"
            self.assertEqual(_scope_info(source, **position(source, 6, "found"))[:2], ("DB::Worker", {"DB", "DB::Worker"}))
            self.check_inlay(source, "found", "DB::Options", "Options", "Worker::Options")

    def test_inlay_scope_utf16_and_invalid_syntax(self):
        source = 'module DB; "' + "🍒" * 24 + '"; found = connect; end'
        self.check_inlay(source, "found", "DB::Options", "Options", "Worker::Options")
        self.assertEqual(_scope_info(source[:-3], **position(source, 1, "found"))[:2], ("", set()))

    def test_inlay_named_tuple_labels_are_not_type_paths(self):
        source = "module App; class Item; end; class Scope; end; found = connect; end"
        self.check_inlay(source, "found", "NamedTuple(Item: App::Scope)", "NamedTuple(Item: Scope)", "NamedTuple(Key: Scope)")

    def test_inlay_scope_after_macros_literals_and_expression_blocks(self):
        for body in ("{% for name in %w(one two) %} def {{name.id}}; end {% end %}",
                     "{% if flag?(:debug) %}{% begin %} struct ::{{name}}; end {% end %}{% end %}",
                     "abstract def run(x : Options) : Options forall Options", "record Span, end : Int32; getter macro : Bool",
                     "s = <<-'DOC'\nend; module Wrong\nDOC", """s = %q((end) do); t = %w(if end); r = /begin|end/; c = '#'; d = "end" """,
                     "n = size // count", "io << case item; when 1; true; end", "a = [if ready; 1; end]",
                     "a = {1 => unless ready; 1; end}", "send(value: begin; 1; end)"):
            self.check_inlay(f"module DB\n{body}\nfound = connect\nend", "found", "DB::Options", "Options", "Worker::Options")

    def test_inlay_multiline_modifiers_and_lexical_parameters(self):
        for guard in ("return unless", "next if", "while", "until"):
            loop = "; work; end" if guard in ("while", "until") else ""
            source = (f"module DB; class Worker(Options); def run; {guard} x > 0 ||\n x < -10{loop}; end; end\n"
                      "class Options; end; found = connect; class Worker(Token); later = connect; end; end")
            for name in ("found", "later"):
                self.check_inlay(source, name, "DB::Options", "Options", "Worker::Options")
        source = "module DB; class Box; found = connect; end; class Box(Options); end; end"
        self.check_inlay(source, "found", "DB::Options", "DB::Options", "Options")

    def test_inlay_record_scopes(self):
        for header, body in (("Worker", "class Options; end"), ("::Outside", ""), ("Box(T, Options)", "")):
            source = (f"module DB; class Options; end; record {header},\n\n  id : Int32 do\n"
                      f"  {body}\n  def run; found = connect; end\nend; restored = connect; end")
            self.check_inlay(source, "found", "DB::Options", "DB::Options", "Options")
            self.check_inlay(source, "restored", "DB::Options", "Options", "Worker::Options")
        source = "module DB; record Box(Options), item : Options; struct Box; found = connect; end; end"
        self.check_inlay(source, "found", "DB::Options", "DB::Options", "Options")

    def test_inlay_keyword_and_operator_method_names(self):
        names = "end select begin case if unless while until do class struct module enum lib union macro def end= select? begin! []= + / %"
        for prefix in ("def ", "abstract def ", "def self.", "def Worker."):
            for name in (names if prefix.endswith(".") else names + " `").split():
                body = "" if prefix.startswith("abstract") else "; 42; end"
                self.check_after_worker(f"{prefix}{name}(x){body}")

    def test_inlay_reopened_type_parameters(self):
        for kind in ("class", "struct", "module"):
            types = f"module App; struct Payload; end; {kind} Box(Payload); end; end"
            source = f"module App; {kind} Box; def run; unsaved = [App::Payload.new].first; end; end; end"
            for prefix, other in ((types, None), ('require "./types"', types)):
                self.check_inlay(prefix + "\n" + source, "unsaved", "App::Payload", "App::Payload", "Payload", other=other)

    def test_inlay_forall_and_proc_arguments(self):
        source = ("class Payload; end; struct Item; end; module App; struct Item; end; struct Nil; end; struct Payload; end\n"
                  "def self.run(v : Payload) forall Payload; wrapped = [App::Payload.new]; root = [::Payload.new]\n"
                  "local = ->(v : Item) { 1 }; custom = ->(v : Int32 | Nil) { 1 }; end; end")
        self.check_inlay(source, "wrapped", "Array(App::Payload)", "Array(App::Payload)", "Array(Payload)")
        self.check_inlay(source, "root", "Array(::Payload)", "Array(::Payload)", "Array(Payload)")
        self.check_inlay(source, "local", "Proc(App::Item, Int32)", "Proc(Item, Int32)", "Proc(::Item, Int32)")
        self.check_inlay(source, "custom", "Proc(Int32 | App::Nil, Int32)", "Proc(Int32 | App::Nil, Int32)", "Proc(Int32?, Int32)")

    def test_inlay_forward_shadowing_after_expression_blocks(self):
        for prefix in ("return ", "value = "):
            for expr in ("case found\nwhen DB::Options\n1\nelse\n2", "if found\n1", "unless found\n1", "begin\n1"):
                expr = f"({expr}\nend)" if prefix == "return " and expr.startswith(("if ", "unless ")) else expr + "\nend"
                for decl in ("alias Options = String", "class Options; end", "Options = 1"):
                    source = ("module DB; class Options; end; class Worker; def run; found = [DB::Options.new].first\n"
                              f"{prefix}{expr}\nend\n{decl}\nend; end")
                    self.check_inlay(source, "found", "DB::Options", "DB::Options", "Options")

    def test_exact_project_ranges(self):
        a, b = self.root / "src/a.cr", self.root / "src/b.cr"
        span = {"start": {"line": 1, "character": 4}, "end": {"line": 1, "character": 6}}
        probe = dict(method="references", file="src/a.cr", symbol="Db", column=5, pos=span["start"],
                     sites=[(a, 1, 4), (b, 1, 4)])
        refs = [{"uri": f.as_uri(), "range": span} for f in (b, a, self.root / "spec/x.cr")]
        self.assertTrue(matches(self.root, probe, refs))
        self.assertFalse(matches(self.root, probe, refs[:1]))
        self.assertFalse(matches(self.root, probe, refs + refs[:1]))
        probe["method"] = "rename"
        self.assertEqual(params(self.root, probe)["newName"], "RenamedDb")
        edit = {"range": span, "newText": "RenamedDb"}
        reply = {"changes": {a.as_uri(): [edit]},
                 "documentChanges": [{"textDocument": {"uri": b.as_uri()}, "edits": [edit.copy()]}]}
        self.assertTrue(matches(self.root, probe, reply))
        edit["newText"] = "other"
        self.assertFalse(matches(self.root, probe, reply))
        edit["newText"] = "RenamedDb"
        reply["documentChanges"].clear()
        self.assertFalse(matches(self.root, probe, reply))

    def test_hover_lexical_namespace_shortening(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = "module DB\n  class Connection; end\n  def run(c : Connection)\n    c\n  end\nend\n"
            (root / "main.cr").write_text(source, encoding="utf-8")
            pos = position(source, 4, "c")
            probe = dict(method="hover", file="main.cr", symbol="c", pos=pos, expect="DB::Connection")
            self.assertTrue(matches(root, probe, {"contents": {"value": "c : Connection"}}))
            self.assertTrue(matches(root, probe, {"contents": {"value": "c : DB::Connection"}}))
            self.assertFalse(matches(root, probe, {"contents": {"value": "c : Other::Connection"}}))

    def test_implementation_groups_and_prepare_rename(self):
        a, b, other = self.root / "src/a.cr", self.root / "src/b.cr", self.root / "src/other.cr"
        probe = dict(method="implementation", expect=[["src/a.cr:3", "src/a.cr:10"], ["src/b.cr:5"]])
        loc = lambda p, ln: {"uri": p.as_uri(), "range": {"start": {"line": ln - 1, "character": 0}, "end": {"line": ln - 1, "character": 3}}}
        self.assertTrue(matches(self.root, probe, [loc(a, 3), loc(b, 5)]))
        self.assertTrue(matches(self.root, probe, [loc(a, 10), loc(b, 5)]))
        self.assertFalse(matches(self.root, probe, [loc(a, 3)]))
        self.assertFalse(matches(self.root, probe, [loc(a, 3), loc(b, 5), loc(other, 2)]))

        pr_probe = dict(method="prepareRename", symbol="conn", pos={"line": 2, "character": 4}, expect=[3, 5, 4])
        rng = {"start": {"line": 2, "character": 4}, "end": {"line": 2, "character": 8}}
        self.assertTrue(matches(self.root, pr_probe, rng))
        self.assertTrue(matches(self.root, pr_probe, {"range": rng, "placeholder": "conn"}))
        self.assertFalse(matches(self.root, pr_probe, {"start": {"line": 2, "character": 0}, "end": {"line": 2, "character": 3}}))

    def test_signature_help_and_structural_providers(self):
        sig_probe = dict(method="signatureHelp", symbol="connect", expect={"callee": "connect", "arg_index": 1, "min_params": 2})
        sig_reply = {"signatures": [{"label": "def connect(host : String, port : Int32)", "parameters": [{"label": "host"}, {"label": "port"}]}],
                     "activeSignature": 0, "activeParameter": 1}
        self.assertTrue(matches(self.root, sig_probe, sig_reply))
        self.assertFalse(matches(self.root, sig_probe, dict(sig_reply, activeParameter=0)))
        sig0 = dict(method="signatureHelp", symbol="connect", expect={"callee": "connect", "arg_index": 0, "min_params": 1})
        self.assertTrue(matches(self.root, sig0, {"signatures": sig_reply["signatures"], "activeParameter": None}))

        ds_probe = dict(method="documentSymbol", expect=[{"name": "Conn", "line": 2}, {"name": "open", "line": 4}])
        ds_tree = [{"name": "Conn", "kind": 5, "range": {"start": {"line": 1, "character": 0}, "end": {"line": 6, "character": 3}},
                    "selectionRange": {"start": {"line": 1, "character": 6}, "end": {"line": 1, "character": 10}},
                    "children": [{"name": "open", "kind": 6, "range": {"start": {"line": 3, "character": 2}, "end": {"line": 5, "character": 5}},
                                  "selectionRange": {"start": {"line": 3, "character": 6}, "end": {"line": 3, "character": 10}}}]}]
        self.assertTrue(matches(self.root, ds_probe, ds_tree))
        self.assertFalse(matches(self.root, ds_probe, [dict(ds_tree[0], children=[])]))

        ws_probe = dict(method="workspaceSymbol", query="Pool", symbol="Pool", expect=["src/pool.cr:5"])
        ws_reply = [{"name": "DB::Pool(T)", "location": {"uri": (self.root / "src/pool.cr").as_uri(),
                                                         "range": {"start": {"line": 4, "character": 0}, "end": {"line": 4, "character": 10}}}}]
        self.assertTrue(matches(self.root, ws_probe, ws_reply))

        hl_probe = dict(method="documentHighlight", symbol="val", sites=[(2, 4), (4, 6)])
        hl_reply = [{"range": {"start": {"line": 2, "character": 4}, "end": {"line": 2, "character": 7}}},
                    {"range": {"start": {"line": 4, "character": 6}, "end": {"line": 4, "character": 9}}}]
        self.assertTrue(matches(self.root, hl_probe, hl_reply))
        self.assertFalse(matches(self.root, hl_probe, hl_reply[:1]))

        src = "class Foo\n  def bar\n    1\n  end\nend\n"
        sem_probe = dict(method="semanticTokens", expect=[[1, 7, 3], [2, 7, 3]])
        self.assertTrue(matches(self.root, sem_probe, {"data": [0, 6, 3, 2, 0, 1, 6, 3, 12, 0]},
                                context={"source": src, "legend_size": 20}))
        self.assertFalse(matches(self.root, sem_probe, {"data": [0, 6, 3, 25, 0]},
                                 context={"source": src, "legend_size": 20}))

        fold_probe = dict(method="foldingRange", expect=[[1, 5], [2, 4]])
        self.assertTrue(matches(self.root, fold_probe, [{"startLine": 0, "endLine": 4}, {"startLine": 1, "endLine": 3}],
                                context={"source": src}))
        self.assertFalse(matches(self.root, fold_probe, [{"startLine": 0, "endLine": 99}], context={"source": src}))

        sel_probe = dict(method="selectionRange", pos={"line": 2, "character": 4}, expect={"min_depth": 3})
        sel_reply = [{"range": {"start": {"line": 2, "character": 4}, "end": {"line": 2, "character": 5}},
                      "parent": {"range": {"start": {"line": 1, "character": 2}, "end": {"line": 3, "character": 5}},
                                 "parent": {"range": {"start": {"line": 0, "character": 0}, "end": {"line": 4, "character": 3}}}}}]
        self.assertTrue(matches(self.root, sel_probe, sel_reply, context={"source": src}))
        self.assertFalse(matches(self.root, sel_probe, [{"range": sel_reply[0]["range"]}], context={"source": src}))

    def test_negative_broken_edits_and_completion_ranking(self):
        neg = dict(method="negative", query_method="hover")
        self.assertEqual(response(self.root, neg, {"result": None}), "hit")
        self.assertEqual(response(self.root, neg, {"result": []}), "hit")
        self.assertEqual(response(self.root, neg, {"result": {"contents": "Int32"}}), "wrong")
        self.assertEqual(response(self.root, neg, {"error": {"code": -32603}}), "error")

        brk = dict(method="broken", query_method="completion", symbol="close")
        self.assertTrue(matches(self.root, brk, [{"label": "close"}]))
        self.assertFalse(matches(self.root, brk, [{"label": "open"}]))

        cd = dict(method="crossDirty", query_method="definition", expect=["src/b.cr:12"])
        self.assertTrue(matches(self.root, cd, [{"uri": (self.root / "src/b.cr").as_uri(),
                                                 "range": {"start": {"line": 11, "character": 0}, "end": {"line": 11, "character": 5}}}]))

        self.assertEqual(edited("a\nb\n", {"append": "c\n"}), "a\nb\nc\n")
        self.assertEqual(edited("a = 1\nb = 2\n", {"replace_line": 2, "old": "2", "new": "3"}), "a = 1\nb = 3\n")
        self.assertEqual(edited("l1\nl2\nl3\n", {"replace_lines": [{"line": 2, "old": "l2", "new": "x"}]}), "l1\nx\nl3\n")

        utf16_src = 'a = "🦦" + foo\n'
        applied = apply_text_edits(utf16_src, [{"range": {"start": {"line": 0, "character": 11}, "end": {"line": 0, "character": 14}}, "newText": "bar"}])
        self.assertEqual(applied, 'a = "🦦" + bar\n')

        items = [{"label": "zebra", "sortText": "0001"}, {"label": "alpha", "sortText": "0002"}, {"label": "run", "sortText": "0003"}]
        self.assertEqual(completion_rank("zebra", items), 1)
        self.assertEqual(completion_rank("run", items), 3)
        self.assertIsNone(completion_rank("missing", items))

        ca_typo = dict(method="codeAction", file="src/a.cr", line=1, expect={"kind": "typo", "bad": "closx", "fixed": "close"})
        ca_reply = [{"title": "Replace", "edit": {"changes": {(self.root / "src/a.cr").as_uri(): [
            {"range": {"start": {"line": 0, "character": 2}, "end": {"line": 0, "character": 7}}, "newText": "close"}]}}}]
        self.assertTrue(matches(self.root, ca_typo, ca_reply, context={"dirty_source": "x.closx\n"}))
        self.assertFalse(matches(self.root, ca_typo, [], context={"dirty_source": "x.closx\n"}))

    def test_correct_only_and_strict_threshold(self):
        rows = [dict(status="hit", ms=v) for v in [199.999, 200, 8000]]
        rows += [dict(status=s, ms=.001) for s in ("wrong", "error", "empty")]
        rows += [dict(status=s) for s in ("unattempted", "timeout", "unsupported")]
        self.assertEqual(summarize(rows), dict(total=9, hits=3, under_200=1, p50=200, p95=8000))
        self.assertIsNone(summarize(rows[3:])["p50"])
        self.assertEqual(percentile(range(1, 21), .95), 19)

    def test_pipelined_opening_and_timeout_limit(self):
        probes = [dict(method="hover", pos={"line": i, "character": 0}, file="src/a.cr",
                       symbol="db", expect="DB") for i in range(4)]
        reply = {"result": {"contents": "DB"}}
        client = Mock(started=0, end=1)
        client.proc.poll.return_value = None
        client.initialize.return_value = {"hoverProvider": True}
        client.diagnostics_for.return_value = []
        client.submit.side_effect = [(i, 1) for i in range(4)]
        client.receive.side_effect = [(1.1, dict(reply, id=i)) for i in (3, 1, 2)] + [(9, dict(reply, id=0))]
        client.request.side_effect = TimeoutError
        stats = dict(samples=schedule(probes), server="test", timeouts=0)
        args = Mock(startup_timeout=30, timeout=15, verbose=False)
        with self.assertRaises(TimeoutError):
            measure(client, self.root, probes, {"src/a.cr": "db"}, stats, args)
        self.assertEqual([r["ms"] for r in stats["samples"]["cold"]], [8000, 100, 100, 100])
        self.assertEqual([r["status"] for r in stats["samples"]["steady"]],
                         ["timeout", "timeout", "timeout", "unattempted"])
        self.assertEqual(stats["timeouts"], 3)
        score(stats, probes)
        self.assertEqual(stats["latency_ms"]["cold"]["under_200"], 3)
        self.assertIsNone(stats["latency_ms"]["steady"]["p95"])

    def test_dirty_change_and_revert(self):
        p = dict(method="hover", pos={"line": 0, "character": 0}, file="src/a.cr",
                 symbol="db", expect="DB", edit={"before": 1, "text": "db = conn"})
        client = Mock(end=1)
        client.proc.poll.return_value = None
        client.initialize.return_value = {"hoverProvider": True}
        client.diagnostics_for.return_value = []
        client.request.return_value = ({"result": {"contents": "DB"}}, 10.5, 1.5)
        stats = dict(samples=schedule([p]), server="test", timeouts=0)
        with patch("run_benchmarks.clock", return_value=10):
            measure(client, self.root, [p], {"src/a.cr": "db"}, stats, Mock(startup_timeout=30, timeout=15))
        self.assertEqual(stats["samples"]["dirty"], [dict(id=1, ms=500, status="hit")])
        changes = [c.kwargs["params"] for c in client.send.call_args_list
                   if c.kwargs["method"] == "textDocument/didChange"]
        self.assertEqual([x["contentChanges"][0]["text"] for x in changes], ["db = conn\ndb", "db"])
        self.assertEqual([x["textDocument"]["version"] for x in changes], [2, 3])

    def test_cli_interpolated_parameter_without_context(self):
        probes = [dict(method="hover", group="parameter", file="app.cr", line=n, column=9) for n in (1, 2, 3)]
        files = {"app.cr": 'def log(name)\nputs "#{name}"\n  puts  name\nend'}
        with patch("run_benchmarks.load", return_value=(probes, files)):
            target = cursor(Mock())
        self.assertEqual(target, "app.cr:2:9")
        cli = dict(cursor=target, cache=None, hover_ms=1.5, context_ms=None, context_error="no context")
        table = markdown(dict(projects={}, cli={"sample": cli}))
        self.assertIn("| sample | `app.cr:2:9` | unavailable | 1.50 | — | — |", table.splitlines())

    def test_failed_context_is_optional_but_hover_is_strict(self):
        failed = {"status": "failed", "message": "no context information found"}
        with patch("run_benchmarks.subprocess.run", return_value=Mock(stdout=json.dumps(failed))):
            self.assertEqual(time_command(["crystal", "tool", "context"], self.root, {}, allow_failed=True),
                             (None, failed))
            with self.assertRaises(ValueError):
                time_command(["marmennill", "query", "hover"], self.root, {})

    def test_progress_ignores_superseded_and_cancelled(self):
        import io
        import threading
        from lsp import Client

        def make_client(msgs):
            raw = b"".join(f"Content-Length: {len(b)}\r\n\r\n".encode() + b for b in (json.dumps(m).encode() for m in msgs))
            client = Client.__new__(Client)
            client.state_lock = threading.Lock()
            client.inbox = __import__("queue").Queue()
            client.begin = client.end = client.restore = client.last_progress_end = None
            client.state = client.token = client.end_message = None
            client.active_progress = {}
            client.progress_log = []
            client.diagnostics_log = []
            client.latest_diagnostics = {}
            client.proc = Mock(stdout=io.BytesIO(raw))
            client.read()
            return client

        client = make_client([
            {"jsonrpc": "2.0", "method": "$/progress", "params": {"token": "workspace/compile/1", "value": {"kind": "begin", "title": "Compiling"}}},
            {"jsonrpc": "2.0", "method": "$/progress", "params": {"token": "workspace/compile/1", "value": {"kind": "end", "message": "Superseded."}}},
            {"jsonrpc": "2.0", "method": "$/progress", "params": {"token": "workspace/compile/2", "value": {"kind": "begin", "title": "Compiling"}}},
            {"jsonrpc": "2.0", "method": "$/progress", "params": {"token": "workspace/compile/2", "value": {"kind": "end", "message": "Completed successfully."}}},
        ])
        self.assertIsNotNone(client.begin)
        self.assertIsNotNone(client.end)
        self.assertEqual(client.token, "workspace/compile/2")
        self.assertEqual(client.end_message, "Completed successfully.")

        idx_client = make_client([
            {"jsonrpc": "2.0", "method": "$/progress", "params": {"token": "microlite/indexing", "value": {"kind": "begin", "title": "Indexing"}}},
            {"jsonrpc": "2.0", "method": "$/progress", "params": {"token": "microlite/indexing", "value": {"kind": "end", "message": "2200 files"}}},
        ])
        self.assertIsNotNone(idx_client.begin)
        self.assertIsNotNone(idx_client.end)
        self.assertEqual(idx_client.token, "microlite/indexing")

        cls_client = make_client([
            {"jsonrpc": "2.0", "method": "$/progress", "params": {"token": "clear-ls/progress-1", "value": {"kind": "begin", "title": "Indexing workspace"}}},
            {"jsonrpc": "2.0", "method": "$/progress", "params": {"token": "clear-ls/progress-1", "value": {"kind": "end"}}},
            {"jsonrpc": "2.0", "method": "$/progress", "params": {"token": "clear-ls/progress-2", "value": {"kind": "begin", "title": "Warming up workspace"}}},
            {"jsonrpc": "2.0", "method": "$/progress", "params": {"token": "clear-ls/progress-3", "value": {"kind": "begin", "title": "Checking project"}}},
            {"jsonrpc": "2.0", "method": "$/progress", "params": {"token": "clear-ls/progress-3", "value": {"kind": "end"}}},
        ])
        self.assertEqual(cls_client.state, "indexed")
        self.assertIsNotNone(cls_client.restore)
        self.assertIsNotNone(cls_client.last_progress_end)
        self.assertEqual(cls_client.active_progress, {"clear-ls/progress-2": "Warming up workspace"})

        cache_client = make_client([
            {"jsonrpc": "2.0", "method": "marmennill/projectStatus", "params": {"state": "analyzing", "cacheLoad": {"status": "warm_stale"}}},
        ])
        self.assertEqual(cache_client.state, "warm_stale")
        self.assertIsNotNone(cache_client.restore)

    def test_partial_session_denominator(self):
        probes = [{"method": "hover"}] * 35
        samples = schedule(probes)
        self.assertEqual(len(samples["cold"]), 10)
        samples["steady"][0].update(status="hit", ms=5)
        samples["steady"][1].update(status="interrupted")
        stats = {"samples": samples}
        score(stats, probes)
        self.assertEqual(stats["accuracy"]["hover"], dict(hits=1, total=35))
        self.assertEqual(stats["latency_ms"]["steady"]["under_200"], 1)


class ReportTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.report = json.loads((HERE / "results/0.21.0.json").read_text(encoding="utf-8"))

    MARMENNILL_LABELS = (
        "marmennill (lightweight)",
        "marmennill (cold compile)",
        "marmennill (disk cache)",
    )

    def test_inputs(self):
        r = self.report
        self.assertEqual(r["suite_version"], SUITE_VERSION)
        self.assertEqual(r["seed"], 20261217)
        self.assertEqual(tuple(r["projects"]), ("lavinmq", "marmennill", "kemal", "crystal-db"))
        self.assertEqual(tuple(r["sha256"]), ("marmennill", "microlite", "clear-ls", "crystalline"))
        self.assertEqual(tuple(r["sha256"]), SERVERS)
        self.assertEqual(tuple(r["bytes"]), SERVERS)
        for sz in r["bytes"].values():
            self.assertGreater(sz, 0)
        self.assertEqual(set(r["fixture_sha256"]), {"db_example.cr", "kemal_example.cr", "kemal.lock"})
        for file, sha in r["fixture_sha256"].items():
            self.assertEqual(hashlib.sha256((HERE / file).read_bytes()).hexdigest(), sha)
        expected_counts = {"lavinmq": 318, "marmennill": 318, "kemal": 311, "crystal-db": 318}
        for project in PROJECTS:
            data = fixture(project).read_bytes()
            self.assertEqual(hashlib.sha256(data).hexdigest(), r["probe_sha256"][project])
            self.assertRegex(r["src_sha256"][project], r"^[0-9a-f]{64}$")
            suite = read_suite(fixture(project))
            probes = suite.pop("probes")
            scenarios = suite.pop("scenarios")
            self.assertEqual(set(scenarios), {"syntax_error", "type_error", "save_file"})
            repo, sha = PINS[project]
            self.assertEqual(suite, dict(suite_version=SUITE_VERSION, seed=r["seed"], crystal_version="1.22.3",
                                         crystal_commit="3462c0774", project=project, repo=repo,
                                         repo_commit=sha, probe_count=expected_counts[project]))
            self.assertEqual(len(probes), expected_counts[project])
            counts = Counter(probe_feature(p) for p in probes)
            expected_feats = dict(
                definition=35, typeDefinition=25, implementation=3 if project == "kemal" else 10,
                hover=35, references=20, completion=25, rename=15, prepareRename=15,
                inlayHint=15, signatureHelp=15, documentSymbol=10, workspaceSymbol=10,
                documentHighlight=10, semanticTokens=5, foldingRange=5, selectionRange=10,
                formatting=5, rangeFormatting=5, codeAction=4, dirty=20, broken=10,
                crossDirty=4, negative=10,
            )
            self.assertEqual(counts, expected_feats)
            for method, groups in {
                    "definition": dict(cross=10, path=8, external=7, dispatch=5, shorthand=5),
                    "references": dict(project=10, local=10), "rename": dict(project=8, local=7),
                    "dirty": dict(insert=14, shift=6),
                    "broken": dict(broken_file=5, trailing_dot=5),
                    "negative": dict(blank=2, comment=3, number=2, string=3)}.items():
                self.assertEqual(Counter(p["group"] for p in probes if probe_feature(p) == method), groups)
            for p in probes:
                self.assertRegex(p["file"], r"^src/.+\.cr$")
                if p["method"] in ("references", "rename"):
                    sites = p["expect"]
                    self.assertIn([p["file"], p["line"], p["column"]], sites)
                    self.assertGreaterEqual(len(sites), 2)
                    self.assertEqual(len({s[0] for s in sites}) > 1, p["group"] == "project")
                    self.assertEqual(len(sites), len(set(map(tuple, sites))))
                if p["method"] in ("definition", "typeDefinition") and "edit" not in p:
                    for target in p["expect"]:
                        if target.startswith("spec/"):
                            self.assertEqual((project, p["method"], p["group"]), ("crystal-db", "definition", "dispatch"))
                            self.assertRegex(target, r"^spec/dummy_driver\.cr:\d+$")
                            self.assertTrue(any(x.startswith("src/") for x in p["expect"]))
                        elif p["method"] == "typeDefinition":
                            self.assertRegex(target, r"^(src|lib)/.+:\d+$")
                        else:
                            self.assertRegex(target, r"^(src|lib|@crystal)/.+:\d+$")

    def test_every_session(self):
        for project, sessions in self.report["projects"].items():
            probes = read_suite(fixture(project))["probes"]
            expected_labels = [*self.MARMENNILL_LABELS, "microlite", "microlite (--macros)"]
            if project in MICROLITE_CONFIGS:
                cfg_lbl = MICROLITE_CONFIGS[project][0]
                expected_labels.extend([cfg_lbl, cfg_lbl.replace("microlite (", "microlite (--macros, ", 1)])
            expected_labels.extend(["clear-ls (cold)", "clear-ls (disk cache)", "clear-ls (no compiler)"])
            if project in CLEAR_LS_CONFIGS:
                expected_labels.append(CLEAR_LS_CONFIGS[project][0])
            expected_labels.append("crystalline")
            self.assertEqual([r["label"] for r in sessions], expected_labels)
            steady = [i for i, p in enumerate(probes, 1) if not probe_is_mutating(p)]
            dirty = [i for i, p in enumerate(probes, 1) if probe_is_mutating(p)]
            cold = [i for m in ("definition", "hover") for i in [j for j in steady if probes[j-1]["method"] == m][:10]]
            for r in sessions:
                with self.subTest(project=project, server=r["label"]):
                    self.assertGreater(r["rss_samples"], 0)
                    self.assertGreaterEqual(r["peak_tree_mb"], r.get("parent_mb") or 0)
                    self.assertTrue(r.get("capabilities"))
                    self.assertTrue(r.get("raw_providers"))
                    if r["exit_code"] == -11:
                        self.assertIn("SIGSEGV", r["failure"])
                    samples = r["samples"]
                    errors = 0
                    for phase, ids in dict(cold=cold, steady=steady, dirty=dirty).items():
                        rows = samples[phase]
                        self.assertEqual([row["id"] for row in rows], ids)
                        errors += sum(row["status"] == "error" for row in rows)
                        correct = sorted(row["ms"] for row in rows if row["status"] == "hit")
                        def quantile(q):
                            return round(correct[math.ceil(q * len(correct)) - 1], 2) if correct else None
                        self.assertEqual(r["latency_ms"][phase], dict(
                            total=len(ids), hits=len(correct), under_200=sum(t < 200 for t in correct),
                            p50=quantile(.5), p95=quantile(.95)))
                        for row in rows:
                            self.assertEqual(row["status"] == "unsupported",
                                             probe_required_provider(probes[row["id"]-1]) not in r["providers"])
                            if row["status"] in ("unattempted", "interrupted"):
                                self.assertIn("failure", r)
                    self.assertEqual(errors, r["errors"])
                    all_rows = {row["id"]: row for ph in ("steady", "dirty") for row in samples[ph]}
                    accuracy = {}
                    for feature in FEATURES:
                        frows = [all_rows[i] for i, p in enumerate(probes, 1) if probe_feature(p) == feature and i in all_rows]
                        supported_rows = [row for row in frows if row["status"] != "unsupported"]
                        if supported_rows:
                            accuracy[feature] = dict(total=len(supported_rows), hits=sum(row["status"] == "hit" for row in supported_rows))
                    self.assertEqual(r["accuracy"], accuracy)
                    if "completion" in r["providers"]:
                        comp_rows = [row for row in samples["steady"] if probes[row["id"]-1]["method"] == "completion"]
                        ranks = [row["rank"] for row in comp_rows if row.get("rank")]
                        self.assertEqual(r["completion_ranking"], dict(
                            total=len(comp_rows), top1=sum(rk == 1 for rk in ranks),
                            top5=sum(rk <= 5 for rk in ranks),
                            mrr=round(sum(1.0 / rk for rk in ranks) / len(comp_rows), 3)))

    def test_self_snapshot(self):
        lightweight, fresh, reopened = self.report["projects"]["marmennill"][:3]
        self.assertNotIn("analysis_s", lightweight)
        self.assertGreater(fresh["analysis_s"], 0)
        self.assertGreater(reopened["reopen_ms"], 0)
        cli = self.report["cli"]["marmennill"]
        self.assertIn(cli["cache"], ("exact", "warm_stale"))
        self.assertIn("compiled_snapshot", cli["hover_source"])

    def test_published_results_and_markdown(self):
        published = (HERE / "RESULTS.md").read_text(encoding="utf-8")
        self.assertFalse(any(line.startswith("|") for line in published.splitlines()))
        for stem in ("crystal-overview", "crystal-systems", "crystal-projects"):
            for theme in ("light", "dark"):
                self.assertIn(f"./assets/{stem}-{theme}.svg", published)
        for stale in ("crystal-lavinmq-scorecard", "crystal-scorecard"):
            self.assertNotIn(stale, published)

        generated = markdown(self.report)
        rows = [line.strip("|").split(" | ") for line in generated.splitlines() if line.startswith("|")]
        rows = [[cell.strip().removeprefix("**").removesuffix("**") for cell in row] for row in rows]
        total_rows = sum(4 * (len(s) + 2) for s in self.report["projects"].values()) + (len(SERVERS) + 2) + (len(PROJECTS) + 2)
        self.assertEqual(len(rows), total_rows)

        def percent(n, total):
            return f"{100 * n / total:.1f}".removesuffix(".0") + "%"

        base = 0
        for sessions in self.report["projects"].values():
            n = len(sessions)
            self.assertEqual(rows[base + 1], [":---", *(["---:"] * 11)])
            self.assertEqual(rows[base + n + 3], [":---", *(["---:"] * len(EXTRA_FEATURES))])
            self.assertEqual(rows[base + 2 * (n + 2) + 1], [":---", *(["---:"] * 14), ":---"])
            self.assertEqual(rows[base + 3 * (n + 2) + 1], [":---", *(["---:"] * 6), ":---:", "---:"])
            for j, r in enumerate(sessions):
                accuracy = r["accuracy"]
                def acc_cell(feat):
                    return percent(accuracy[feat]["hits"], accuracy[feat]["total"]) if feat in accuracy else "—"
                rk = r.get("completion_ranking")
                rk_cell = f'{percent(rk["top1"], rk["total"])} / {percent(rk["top5"], rk["total"])}' if rk else "—"
                core_cells = [r["label"], acc_cell("definition"), acc_cell("typeDefinition"), acc_cell("implementation"),
                              acc_cell("hover"), acc_cell("references"), acc_cell("completion"), rk_cell,
                              acc_cell("rename"), acc_cell("prepareRename"), acc_cell("inlayHint"), acc_cell("signatureHelp")]
                self.assertEqual(rows[base + 2 + j], core_cells)

                extra_cells = [r["label"], *(acc_cell(f) for f in EXTRA_FEATURES)]
                self.assertEqual(rows[base + n + 4 + j], extra_cells)

                ana = f'{r["analysis_s"]:,.3f}' if r.get("analysis_s") is not None else "—"
                reopen = f'{r["reopen_ms"]:,.2f}' if r.get("reopen_ms") is not None else "—"
                perf_cells = [r["label"], ana, reopen]
                for phase in ("cold", "steady", "dirty"):
                    q = r["latency_ms"][phase]
                    if phase != "dirty":
                        perf_cells.append(percent(q["under_200"], q["total"]))
                    perf_cells.append("—" if q["p50"] is None else f'{q["p50"]:,.2f}')
                    perf_cells.append("—" if q["p95"] is None else f'{q["p95"]:,.2f}')
                parent_s = f'{r["parent_mb"]:,.1f}' if r.get("parent_mb") is not None else "—"
                perf_cells.extend([parent_s, f'{r["peak_tree_mb"]:,.1f}', str(r["errors"]), str(r["timeouts"])])
                status = r.get("failure", "complete")
                perf_cells.append(status + (", shutdown timeout" if r.get("shutdown_timeout") else ""))
                self.assertEqual(rows[base + 2 * (n + 2) + 2 + j], perf_cells)

                dg = r.get("diagnostics") or {}
                sc = r.get("save_cycle") or {}
                ms_s = lambda v: f"{v:,.2f}" if v is not None else "—"
                noop = ("yes" if sc["noop_save_recompiled"] else "no") if "noop_save_recompiled" in sc else "—"
                diag_cells = [r["label"], str(dg["clean_errors"]) if dg.get("clean_errors") is not None else "—",
                              ms_s(dg.get("syntax_err_ms")), ms_s(dg.get("syntax_clear_ms")),
                              ms_s(dg.get("type_err_unsaved_ms")), ms_s(dg.get("type_err_save_ms")),
                              ms_s(dg.get("type_clear_ms")), noop, ms_s(sc.get("edit_save_ms"))]
                self.assertEqual(rows[base + 3 * (n + 2) + 2 + j], diag_cells)
            base += 4 * (n + 2)

        cap_cols = (
            "definition", "typeDefinition", "implementation", "hover", "references",
            "completion", "rename", "prepareRename", "inlayHint", "signatureHelp",
            "documentSymbol", "workspaceSymbol", "documentHighlight", "semanticTokens",
            "foldingRange", "selectionRange", "formatting", "rangeFormatting", "codeAction",
            "callHierarchy", "typeHierarchy",
        )
        self.assertEqual(rows[base + 1], [":---", "---:", *([":---:"] * len(cap_cols))])
        first_sessions = next(iter(self.report["projects"].values()))
        by_server = {}
        for s in first_sessions:
            if s["server"] not in by_server or by_server[s["server"]].get("mode") == "lightweight":
                by_server[s["server"]] = s
        for j, srv in enumerate(SERVERS):
            caps_set = set(by_server[srv]["capabilities"])
            self.assertEqual(rows[base + 2 + j], [srv, f'{self.report["bytes"][srv] / 1e6:.1f}',
                                                  *("yes" if c in caps_set else "—" for c in cap_cols)])
        base += len(SERVERS) + 2

        self.assertEqual(tuple(self.report["cli"]), PROJECTS)
        self.assertEqual(rows[base + 1], [":---", ":---", ":---", "---:", "---:", "---:"])
        for project, cells in zip(PROJECTS, rows[base + 2:]):
            cli = self.report["cli"][project]
            self.assertTrue(cli["has_hover"])
            self.assertTrue(cli["hover_source"].startswith("[source: "))
            self.assertGreater(cli["hover_ms"], 0)
            self.assertEqual(cells[:4], [project, f'`{cli["cursor"]}`', cli["cache"] or "unavailable",
                                         f'{cli["hover_ms"]:,.2f}'])
            if cli["context_ms"] is None:
                self.assertTrue(cli.get("context_error"))
                self.assertEqual(cells[4:], ["—", "—"])
            else:
                self.assertGreater(cli["context_ms"], 0)
                self.assertEqual(cells[4:], [f'{cli["context_ms"]:,.2f}',
                                             f'{cli["context_ms"] / cli["hover_ms"]:,.2f}×'])

    def test_svg_charts(self):
        import xml.etree.ElementTree as ET
        import charts

        generated = charts.build_all(self.report)
        self.assertEqual(len(generated), 12)
        existing = {p.name for p in (HERE / "assets").glob("*.svg")}
        self.assertEqual(existing, set(generated))
        for name, content in generated.items():
            path = HERE / "assets" / name
            self.assertTrue(path.is_file(), f"Missing SVG asset: {path}")
            self.assertEqual(path.read_text(encoding="utf-8"), content)
            for forbidden in ("<style", "<foreignObject", "<script", "0 ms*", "\u00b7", "✅", "❌"):
                self.assertNotIn(forbidden, content, f"{name} contains forbidden {forbidden!r}")
            root = ET.fromstring(content)
            self.assertTrue(root.tag.endswith("svg"))
            w = float(root.attrib["width"])
            panels = []
            texts = []
            for el in root.iter():
                if el.tag.endswith("rect") and el.attrib.get("fill") in ("#F7F5EF", "#1F1C19") and float(el.attrib["height"]) > 80:
                    panels.append((float(el.attrib["x"]), float(el.attrib["y"]), float(el.attrib["width"]), float(el.attrib["height"])))
                if el.tag.endswith("text"):
                    x, y = float(el.attrib["x"]), float(el.attrib["y"])
                    sz = float(el.attrib.get("font-size", 12))
                    anc = el.attrib.get("text-anchor", "start")
                    txt = el.text or ""
                    est_w = len(txt) * sz * (0.60 if "Mono" in el.attrib.get("font-family", "") else 0.54)
                    left = x if anc == "start" else (x - est_w / 2 if anc == "middle" else x - est_w)
                    right = left + est_w
                    self.assertGreaterEqual(left, 8, f"{name}: left overflow on {txt!r}")
                    self.assertLessEqual(right, w - 8, f"{name}: right overflow on {txt!r}")
                    for px, py, pw, ph in panels:
                        if py <= y <= py + ph and px - 5 <= left <= px + pw + 5:
                            self.assertLessEqual(right, px + pw - 4, f"{name}: panel right overflow on {txt!r}")
                    texts.append((y, left, right, txt))
            for i in range(len(texts)):
                for j in range(i + 1, len(texts)):
                    y1, l1, r1, t1 = texts[i]
                    y2, l2, r2, t2 = texts[j]
                    if abs(y1 - y2) < 6:
                        self.assertLessEqual(min(r1, r2) - max(l1, l2), 1.5, f"{name}: collision {t1!r} vs {t2!r}")

        overview = generated["crystal-overview-light.svg"]
        for needle in ("962/1,073", "183/192", "MRR 0.291", "MRR 0.210", "40/40", "16/16", "11/16", "1.2% cold", "no compiler",
                       "marmennill 0.21.0", "clear-ls 0.28.0", "microlite 0.44.1", "crystalline 0.20.0"):
            self.assertIn(needle, overview)
        systems = generated["crystal-systems-light.svg"]
        for needle in ("Binary (MB)", "#48752C", "#A94137", "fill-rule=\"evenodd\"", "18/26", "22/26", "17/26", "12/26", "42.2", "26.9", "13.6", "16.4",
                       "40.86 ms", "28.1× faster", "No-op save", "Edited save", "0 ms (cached)", "12.48 s", "--macros",
                       "marmennill 0.21.0 query", "crystal 1.22.3 context"):
            self.assertIn(needle, systems)
        for internal in ("warm_stale", "lightweight_fallback", "compiled_snapshot"):
            self.assertNotIn(internal, systems)
        xl_feats = generated["cross-language-features-light.svg"]
        for needle in ("#48752C", "#A94137", "fill-rule=\"evenodd\"", "0.21.0", "0.25.0", "0.3.3154", "0.14.0", "6.0.3", "1.1.414"):
            self.assertIn(needle, xl_feats)
        projects_svg = generated["crystal-projects-light.svg"]
        for needle in ("lavinmq", "marmennill", "kemal", "crystal-db", "SIGSEGV", "97.1 ms", "34.4s cold", "1.16 s"):
            self.assertIn(needle, projects_svg)
