import argparse
import json
import os
import queue
import sys
import tempfile
import time
from pathlib import Path

sys.path.insert(0, "/harness")
from bench import LSPClient, extract_completion_labels, to_lsp_pos


CORPORA = Path(os.environ.get("MARMENNILL_CORPORA", "corpora")).resolve()
SUITES = {
    "lavinmq": ("lavinmq-dev-sample", "src/lavinmq.cr", 38, "Launcher", ".run"),
    "stdlib-sample": ("stdlib-sample", "src/main.cr", 6, "URI", ".parse"),
    "synthetic": ("synthetic", "src/main.cr", 18, "ItemBox", ".new"),
}


class DiagnosticClient(LSPClient):
    def __init__(self, binary, workspace):
        self.events = queue.Queue()
        super().__init__(binary, workspace)

    def _dispatch_incoming(self, message):
        method = message.get("method")
        if method in {"$/progress", "textDocument/publishDiagnostics"}:
            self.events.put((time.perf_counter(), method, message["params"]))
        super()._dispatch_incoming(message)

    def observe(self, deadline, accept):
        while True:
            try:
                event = self.events.get(timeout=max(0, deadline - time.perf_counter()))
            except queue.Empty:
                return None
            if event[0] > deadline:
                return None
            result = accept(*event)
            if result:
                return result


def replay(args, suite):
    oracle, relative, line, hover_name, completion_name = SUITES[suite]
    root = CORPORA / suite
    path = root / relative
    uri = path.as_uri()
    clean = path.read_text()
    clean_line = clean.splitlines()[line - 1]
    hover_column = clean_line.index(hover_name) + 1
    completion_column = clean_line.index(completion_name) + 2
    with (CORPORA / "ground-truth" / (oracle + ".jsonl")).open() as stream:
        mutations = {token: row for row in map(json.loads, stream)
                     if row["kind"] == "diagnostic" and row["file"] == relative
                     for token in ("_no_such_method", "_type_err")
                     if token in row.get("mutated_text", "")}
    unknown, mismatch = mutations["_no_such_method"], mutations["_type_err"]

    client = DiagnosticClient(args.binary, root)
    try:
        started = time.perf_counter()
        _, _, timeout, error = client.request("initialize", {
            "processId": os.getpid(),
            "rootUri": root.as_uri(),
            "capabilities": {
                "window": {"workDoneProgress": True},
                "textDocument": {"publishDiagnostics": {"versionSupport": True}},
            },
        }, 10)
        assert not timeout and not error, error
        client.notify("initialized", {})

        def progress(kind):
            def match(at, method, params):
                if method == "$/progress" and params["value"]["kind"] == kind:
                    return at

            return match

        if not args.cold:
            kind = "begin" if args.while_compiling else "end"
            boundary = client.observe(started + 45, progress(kind))
            assert boundary is not None, f"{suite} startup timed out"
            print(f"{suite} startup {kind} {(boundary - started) * 1000:.1f} ms", flush=True)

        def trial(name, text, version, expected_line, token, *, offset=0, completion=False):
            sent = time.perf_counter()
            client.change_doc(path, text)
            kind = "completion" if completion else "hover"
            column = completion_column if completion else hover_column
            parameters = {"textDocument": {"uri": uri}, "position": to_lsp_pos(line + offset, column)}
            result, query_ms, timeout, error = client.request("textDocument/" + kind, parameters, timeout=1.5)
            hit = completion_name[1:] in extract_completion_labels(result) if completion else bool(result)

            def match(at, method, params):
                if at < sent or method != "textDocument/publishDiagnostics" or params["uri"] != uri:
                    return None
                if params.get("version") != version:
                    return None
                details = [(d["range"]["start"]["line"] + 1, d["message"]) for d in params["diagnostics"]]
                if expected_line is None and not details:
                    return (at - sent) * 1000
                if len(details) == 1 and details[0][0] == expected_line and token in details[0][1]:
                    return (at - sent) * 1000
                return None

            elapsed = client.observe(sent + 1.5, match)
            publication = "missed" if elapsed is None else f"{elapsed:.2f} ms"
            print(f"{suite} {name} v{version} {publication}, {kind} {query_ms:.2f} ms (hit={hit})", flush=True)
            assert not timeout and not error, (suite, name, kind, timeout, error)
            if not args.allow_misses:
                assert elapsed is not None, (suite, name, expected_line)
            if elapsed is None and args.cold:
                late = client.observe(sent + 12, match)
                if late is not None:
                    print(f"{suite} {name} v{version} published late at {late:.2f} ms", flush=True)

        trial("open unknown", unknown["mutated_text"], 1, unknown["line"], "_no_such_method")
        if not args.cold:
            trial("unrelated edit", "\n" + unknown["mutated_text"], 2, unknown["line"] + 1,
                  "_no_such_method", offset=1)
            trial("replacement mismatch", mismatch["mutated_text"], 3, mismatch["line"],
                  "_type_err", completion=True)
            trial("correction", clean, 4, None, "")

            def after_correction(at, method, params):
                if method == "textDocument/publishDiagnostics" and params["uri"] == uri:
                    assert not params["diagnostics"], (suite, "stale diagnostics after correction", params)
                return progress("end")(at, method, params)

            if args.while_compiling:
                assert client.observe(started + 45, after_correction), (suite, "startup timed out after correction")
            else:
                client.observe(time.perf_counter() + 0.4, after_correction)
    finally:
        print(f"{suite} peak RSS {client.peak_rss_mb:.2f} MiB", flush=True)
        client.shutdown()


def startup_open(args):
    with tempfile.TemporaryDirectory(prefix="marmennill-startup-diagnostics-") as temporary:
        root = Path(temporary)
        source = "def broken\n  1.counterfactual_missing\nend\nbroken\n"
        (root / "shard.yml").write_text(
            "name: startup_diagnostics\ntargets:\n  startup_diagnostics:\n    main: src/main.cr\n"
        )
        (root / "src").mkdir()
        path = root / "src/main.cr"
        path.write_text(source)
        uri = path.as_uri()
        client = DiagnosticClient(args.binary, root)
        try:
            started = time.perf_counter()
            _, _, timeout, error = client.request("initialize", {
                "processId": os.getpid(),
                "rootUri": root.as_uri(),
                "capabilities": {
                    "window": {"workDoneProgress": True},
                    "textDocument": {"publishDiagnostics": {"versionSupport": True}},
                },
            }, 10)
            assert not timeout and not error, error
            client.notify("initialized", {})

            def compiling(at, method, params):
                if method == "$/progress" and params["value"]["kind"] == "begin":
                    return at

            ready = client.observe(started + 45, compiling)
            assert ready is not None, "startup compilation did not begin"
            opened = time.perf_counter()
            client.notify("textDocument/didOpen", {
                "textDocument": {
                    "uri": uri,
                    "languageId": "crystal",
                    "version": 1,
                    "text": source + "# trailing comment\n",
                },
            })

            def report(at, method, params):
                if method != "textDocument/publishDiagnostics" or params["uri"] != uri:
                    return None
                if params.get("version") != 1:
                    return None
                if any(d["range"]["start"]["line"] == 1 and
                       "counterfactual_missing" in d["message"] for d in params["diagnostics"]):
                    return at

            published = client.observe(opened + 45, report)
            assert published is not None, "startup error was not published for didOpen buffer"
            print(f"declaration ready {(ready - started) * 1000:.1f} ms")
            print(f"first-open publication {(published - opened) * 1000:.1f} ms")
        finally:
            print(f"startup-open peak RSS {client.peak_rss_mb:.2f} MiB", flush=True)
            client.shutdown()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--binary", default=str(Path(__file__).resolve().parents[1] / "bin/marmennill"))
    parser.add_argument("--suite", action="append", choices=SUITES)
    phase = parser.add_mutually_exclusive_group()
    phase.add_argument("--cold", action="store_true")
    phase.add_argument("--while-compiling", action="store_true")
    parser.add_argument("--allow-misses", action="store_true")
    parser.add_argument("--startup-open", action="store_true")
    args = parser.parse_args()
    if args.startup_open:
        startup_open(args)
        return
    for suite in args.suite or SUITES:
        replay(args, suite)


if __name__ == "__main__":
    main()
