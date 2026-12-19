#!/usr/bin/env python3
"""Replay compiler-sampled Crystal editor tasks over stdio on Linux."""
import argparse
import hashlib
import json
import math
import os
import platform
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

from lsp import Client, clock
from probe import HERE, edited, load, matches, params, read_suite, stdlib
from projects import CORPORA, PROJECTS, SEED, project_arguments, projects

SERVERS = ("marmennill", "microlite", "crystalline")
MICROLITE_CONFIGS = {
    "crystal-db": ("microlite (src/db.cr)", {"entrypoints": [{"path": "src/db.cr"}]}),
}
FEATURES = ("definition", "typeDefinition", "hover", "references", "completion", "rename", "inlayHint", "dirty")


def percentile(samples, fraction):
    if samples:
        return round(sorted(samples)[math.ceil(len(samples) * fraction) - 1], 2)


def summarize(rows):
    correct = [row["ms"] for row in rows if row["status"] == "hit"]
    return dict(total=len(rows), hits=len(correct), under_200=sum(ms < 200 for ms in correct),
                p50=percentile(correct, .5), p95=percentile(correct, .95))


def schedule(probes):
    steady = [i for i, p in enumerate(probes, 1) if "edit" not in p]
    dirty = [i for i, p in enumerate(probes, 1) if "edit" in p]
    opening = []
    for method in ("definition", "hover"):
        opening.extend([i for i in steady if probes[i-1]["method"] == method][:10])
    return {phase: [dict(id=i, status="unattempted") for i in ids]
            for phase, ids in (("cold", opening), ("steady", steady), ("dirty", dirty))}


def score(stats, probes):
    stats["latency_ms"] = {phase: summarize(rows) for phase, rows in stats["samples"].items()}
    stats["accuracy"] = {}
    for feature in FEATURES:
        dirty = feature == "dirty"
        rows = [r for r in stats["samples"]["dirty" if dirty else "steady"]
                if dirty or probes[r["id"]-1]["method"] == feature]
        if any(r["status"] != "unsupported" for r in rows):
            stats["accuracy"][feature] = dict(total=len(rows), hits=sum(r["status"] == "hit" for r in rows))
    stats["errors"] = sum(row["status"] == "error" for rows in stats["samples"].values() for row in rows)


def response(root, p, msg):
    if "error" in msg:
        return "error"
    if not msg.get("result"):
        return "empty"
    try:
        if matches(root, p, msg["result"]):
            return "hit"
    except (AttributeError, IndexError, KeyError, TypeError, ValueError):
        pass
    return "wrong"


def measure(client, root, probes, files, stats, args):
    caps = client.initialize(root, args.startup_timeout)
    supported = {m for m in FEATURES if caps.get(m + "Provider") not in (False, None)}
    stats["providers"] = sorted(supported)
    samples = stats["samples"]
    for rows in samples.values():
        for row in rows:
            if probes[row["id"]-1]["method"] not in supported:
                row["status"] = "unsupported"

    stats["phase"] = "open"
    versions = {file: 1 for file in files}
    for file, text in files.items():
        client.send(method="textDocument/didOpen", params={"textDocument": {
            "languageId": "crystal", "version": 1, "uri": (root / file).as_uri(), "text": text}})

    def change(file, text):
        versions[file] += 1
        client.send(method="textDocument/didChange", params={
            "textDocument": {"uri": (root / file).as_uri(), "version": versions[file]},
            "contentChanges": [{"text": text}]})

    def record(row, msg, ms):
        p = probes[row["id"]-1]
        status = response(root, p, msg)
        row.update(status=status, ms=round(ms, 6))
        if args.verbose and status != "hit":
            print(stats["phase"], row["id"], status, str(msg)[:450], file=sys.stderr)

    # Pipeline the full opening slice. Use arrival times recorded by the reader
    # so out-of-order replies and time spent behind analysis are both visible.
    stats["phase"] = "cold"
    pending = {}
    for row in samples["cold"]:
        if row["status"] != "unsupported":
            p = probes[row["id"]-1]
            serial, start = client.submit("textDocument/" + p["method"], params(root, p))
            row.update(status="pending", sent_ms=round((start - client.started) * 1000, 3))
            pending[serial] = row, start
    while pending:
        deadline = min(start for _, start in pending.values()) + args.startup_timeout
        try:
            now, msg = client.receive(deadline)
        except TimeoutError:
            for row, _ in pending.values():
                row.update(status="timeout")
            stats["timeouts"] += len(pending)
            raise
        if msg.get("id") in pending:
            row, start = pending.pop(msg["id"])
            record(row, msg, (now - start) * 1000)

    if stats.get("mode") != "lightweight":
        stats["phase"] = "analysis"
        deadline = clock() + (args.startup_timeout if stats["server"] == "marmennill" or stats["server"].startswith("microlite") else 3)
        while not client.end and client.state != "ready":
            if client.proc.poll() is not None:
                raise ConnectionError("Server exited")
            if not client.begin and clock() >= deadline:
                break
            time.sleep(.01)

    consecutive = 0
    for phase in ("steady", "dirty"):
        stats["phase"] = phase
        for row in samples[phase]:
            if row["status"] == "unsupported":
                continue
            p = probes[row["id"]-1]
            request_params = params(root, p)
            file = p["file"]
            row.update(status="pending")
            if phase == "dirty":
                body = edited(files[file], p["edit"])
                start = clock()
                change(file, body)
            try:
                msg, now, ms = client.request("textDocument/" + p["method"], request_params, args.timeout)
                record(row, msg, (now - start) * 1000 if phase == "dirty" else ms)
                consecutive = 0
            except TimeoutError:
                row.update(status="timeout")
                stats["timeouts"] += 1
                consecutive += 1
                if consecutive >= 3:
                    raise
            finally:
                if phase == "dirty" and client.proc.poll() is None:
                    change(file, files[file])
        if phase == "steady":
            stats["parent_mb"] = client.monitor.snapshot()
    stats["phase"] = "shutdown"


def run(name, binary, root, project, env, warm, args, *, label=None, mode=None):
    label = label or (name + (" (disk cache)" if warm else ""))
    print(f"{project.name} / {label}", file=sys.stderr, flush=True)
    probes, files = load(root, project.name, project.probes)
    stats = dict(server=name, label=label, warm=warm, phase="initialize", timeouts=0, crashes=0,
                 samples=schedule(probes))
    if mode:
        stats["mode"] = mode
    with tempfile.TemporaryFile() as log:
        client = Client(binary, root, env, log)

        def expire():
            stats["wall_cap"] = True
            client.monitor.kill_tree()

        # Also bound blocked pipe writes, progress waits and unresponsive shutdowns.
        watchdog = threading.Timer(args.session_timeout, expire)
        watchdog.start()
        try:
            measure(client, root, probes, files, stats, args)
        except TimeoutError:
            stats["request_timeout"] = True
            if not stats["timeouts"]:
                stats["timeouts"] = 1
        except OSError as exc:
            stats["connection_error"] = str(exc)
        finally:
            client.close(stats)
            watchdog.cancel()
            watchdog.join()
        if client.begin:
            stats["compile_begin_ms"] = round((client.begin - client.started) * 1000, 3)
        if client.end:
            stats["analysis_s"] = round(client.end - client.started, 3)
        if client.end_message:
            stats["analysis_message"] = client.end_message
        if client.restore:
            stats.update(restore=client.state, reopen_ms=round((client.restore - client.started) * 1000, 2))
        if args.verbose or stats["exit_code"]:
            log.seek(max(0, log.tell() - 1500))
            print(log.read().decode(errors="replace"), file=sys.stderr)

    code = stats["exit_code"]
    phase = stats.pop("phase")
    if stats.get("wall_cap"):
        failure = "timeout"
        stats["timeouts"] += 1
    elif stats.get("request_timeout") and code != -signal.SIGSEGV:
        failure = "timeout"
    elif code or stats.get("connection_error"):
        failure = signal.Signals(-code).name if code < 0 else f"exit {code}"
        stats["crashes"] = 1
    else:
        failure = None
    if not failure and name == "marmennill":
        if warm and not client.restore:
            failure = "cache not restored"
        elif mode == "cold_compile" and client.state != "ready" and client.end_message not in (None, "Completed successfully."):
            failure = f"analysis: {client.end_message.rstrip('.')}"
    if failure:
        rows = stats["samples"].get(phase, [])
        # k counts replies received in this phase, before the interruption.
        k = sum("ms" in r for r in rows)
        stats["failure"] = f"{failure} at {k}/{len(rows)} {phase}" if rows else f"{failure} during {phase}"
    for rows in stats["samples"].values():
        for row in rows:
            if row["status"] == "pending":
                row["status"] = "interrupted"
    stats["wall_s"] = round(clock() - client.started, 3)
    score(stats, probes)
    print(f"  {stats['wall_s']}s {stats.get('failure', '')}", file=sys.stderr, flush=True)
    return stats


def time_command(command, root, env, *, allow_failed=False):
    start = clock()
    result = subprocess.run(command, cwd=root, env=env, capture_output=True, timeout=120, check=not allow_failed)
    elapsed = round((clock() - start) * 1000, 2)
    data = json.loads(result.stdout)
    if allow_failed:
        if data.get("status") != "ok":
            return None, data
        result.check_returncode()
    elif not (data.get("status") == "ok" or data.get("ok")):
        raise ValueError(f"Unsuccessful command: {command}")
    return elapsed, data


def cursor(project):
    probes, files = load(project.source, project.name, project.probes)
    for p in probes:
        if p["group"] == "parameter" and p["method"] == "hover":
            line = files[p["file"]].splitlines()[p["line"]-1]
            if "def " not in line:
                return f'{p["file"]}:{p["line"]}:{p["column"]}'
    raise ValueError(f"No parameter use for CLI comparison on {project.name}")


def environment(temp):
    env = dict(os.environ, XDG_CACHE_HOME=temp, MARMENNILL_SNAPSHOT_CACHE="1",
               MARMENNILL_SNAPSHOT_CACHE_DIR=str(Path(temp) / "snapshots"))
    env.pop("MARMENNILL_WORKER_BIN", None)
    return env


def compare(name, binary, project, args):
    if name == "marmennill":
        with tempfile.TemporaryDirectory() as lw_temp:
            lw_root = project.server_workspace(Path(lw_temp) / project.source.name)
            lw_env = dict(environment(lw_temp), MARMENNILL_SNAPSHOT_CACHE="0",
                          MARMENNILL_WORKER_BIN="/nonexistent-worker")
            yield run(name, binary, lw_root, project, lw_env, False, args,
                      label="marmennill (lightweight)", mode="lightweight")
    with tempfile.TemporaryDirectory() as temp:
        root = project.server_workspace(Path(temp) / project.source.name)
        env = environment(temp)
        cold_label = "marmennill (cold compile)" if name == "marmennill" else name
        cold_mode = "cold_compile" if name == "marmennill" else None
        cold = run(name, binary, root, project, env, False, args, label=cold_label, mode=cold_mode)
        yield cold
        if name == "marmennill" and not cold.get("failure"):
            yield run(name, binary, root, project, env, True, args,
                      label="marmennill (disk cache)", mode="disk_cache")
    if name == "microlite" and project.pinned and project.name in MICROLITE_CONFIGS:
        cfg_label, cfg_body = MICROLITE_CONFIGS[project.name]
        with tempfile.TemporaryDirectory() as cfg_temp:
            cfg_root = project.server_workspace(Path(cfg_temp) / project.source.name)
            (cfg_root / ".microlite.json").write_text(json.dumps(cfg_body, indent=2) + "\n")
            yield run(name, binary, cfg_root, project, environment(cfg_temp), False, args,
                      label=cfg_label, mode="configured")


def cli_comparison(binary, project):
    """Warm and validate the on-disk cache independently of the timed LSP sessions."""
    target = cursor(project)
    cli = {"cursor": target}
    print(f"{project.name} / CLI", file=sys.stderr, flush=True)
    with tempfile.TemporaryDirectory() as temp:
        root = project.server_workspace(Path(temp) / project.source.name)
        env = environment(temp)
        time_command([binary, "query", "status", "--wait", "--timeout-ms", "120000", "--json"], root, env)
        doctor = subprocess.check_output([binary, "--doctor", "."], cwd=root, env=env, timeout=30, text=True)
        cached = re.search(r"^Cached snapshot +valid \((\w+)\)", doctor, re.M)
        cli["cache"] = cached[1] if cached else None
        elapsed, data = time_command([binary, "query", "hover", target, "--json"], root, env)
        cli["hover_ms"] = elapsed
        cli["hover_source"] = data["output"].splitlines()[0]
        cli["has_hover"] = "No hover information" not in data["output"]
    with tempfile.TemporaryDirectory() as temp:
        root = project.compiler_workspace(Path(temp) / project.source.name)
        command = ["crystal", "tool", "context", "-f", "json", "-c", target, project.main]
        cli["context_ms"], data = time_command(command, root, os.environ, allow_failed=True)
        if cli["context_ms"] is None:
            cli["context_error"] = data.get("message") or data.get("status") or "failed"
    return cli


def digest(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def sources(root):
    sha = hashlib.sha256()
    for path in sorted((root / "src").rglob("*.cr")):
        sha.update(f"{path.relative_to(root)}\0{digest(path)}\n".encode())
    return sha.hexdigest()


def percentage(n, total):
    return f"{n / total:.1%}".replace(".0%", "%") if total else None


def best_values(values, higher=False):
    valid = [v for v in values if v is not None and (not higher or v > 0)]
    if not valid:
        return set()
    target = max(valid) if higher else min(valid)
    return {i for i, v in enumerate(values) if v is not None and abs(v - target) <= 1e-9}


def bold_if(text, win):
    return f"**{text}**" if win and text is not None and text != "—" else text


def markdown(report):
    lines = []

    def row(*values):
        lines.append("| " + " | ".join("—" if v is None else str(v) for v in values) + " |")

    def header(titles, aligns):
        row(*titles)
        row(*aligns)

    acc_align = [":---", *(["---:"] * len(FEATURES))]
    perf_titles = (
        "Server", "Analysis s", "Reopen ms", "Open <200ms %", "Open p50 ms", "Open p95 ms",
        "Steady <200ms %", "Steady p50 ms", "Steady p95 ms", "Dirty p50 ms", "Dirty p95 ms",
        "Parent MB", "Peak tree MB", "Errors", "Timeouts", "Status",
    )
    perf_align = [":---", *(["---:"] * 14), ":---"]

    for project, results in report["projects"].items():
        lines.append(f"## {project}\n")
        header(("Server", "Definition", "Type definition", "Hover", "References",
                "Completion", "Rename", "Inlay hints", "Dirty edits"), acc_align)
        acc_best = {
            f: best_values(
                [r["accuracy"][f]["hits"] / r["accuracy"][f]["total"]
                 if f in r["accuracy"] and r["accuracy"][f]["total"] else None
                 for r in results],
                higher=True,
            )
            for f in FEATURES
        }
        for idx, r in enumerate(results):
            scores = r["accuracy"]
            row(
                r["label"],
                *(bold_if(percentage(scores[f]["hits"], scores[f]["total"]), idx in acc_best[f])
                  if f in scores else None for f in FEATURES),
            )
        lines.append("")
        header(perf_titles, perf_align)

        def ok_val(r, val):
            return None if r.get("failure") else val

        win_analysis = best_values([ok_val(r, r.get("analysis_s")) for r in results])
        win_reopen = best_values([ok_val(r, r.get("reopen_ms")) for r in results])
        win_cold_rate = best_values(
            [ok_val(r, r["latency_ms"]["cold"]["under_200"] / r["latency_ms"]["cold"]["total"])
             if r["latency_ms"]["cold"]["total"] else None for r in results],
            higher=True,
        )
        win_steady_rate = best_values(
            [ok_val(r, r["latency_ms"]["steady"]["under_200"] / r["latency_ms"]["steady"]["total"])
             if r["latency_ms"]["steady"]["total"] else None for r in results],
            higher=True,
        )
        win_q = {
            (ph, k): best_values([ok_val(r, r["latency_ms"][ph][k])
                                  if r["latency_ms"][ph]["hits"] else None for r in results])
            for ph in ("cold", "steady", "dirty") for k in ("p50", "p95")
        }
        win_parent = best_values([ok_val(r, r.get("parent_mb")) for r in results])
        win_peak = best_values([ok_val(r, r["peak_tree_mb"]) for r in results])

        for idx, r in enumerate(results):
            def q_cell(phase, key):
                q = r["latency_ms"][phase]
                val = f'{q[key]:,.2f}' if q["hits"] and q[key] is not None else None
                return bold_if(val, idx in win_q[(phase, key)])

            def rate(phase):
                q = r["latency_ms"][phase]
                return percentage(q["under_200"], q["total"])

            parent_s = f'{r["parent_mb"]:,.1f}' if r.get("parent_mb") else None
            peak_s = f'{r["peak_tree_mb"]:,.1f}'
            status = r.get("failure", "complete")
            if r.get("shutdown_timeout"):
                status += ", shutdown timeout"
            analysis_s = f'{r["analysis_s"]:,.3f}' if r.get("analysis_s") is not None else None
            reopen_ms = f'{r["reopen_ms"]:,.2f}' if r.get("reopen_ms") is not None else None
            row(
                r["label"],
                bold_if(analysis_s, idx in win_analysis),
                bold_if(reopen_ms, idx in win_reopen),
                bold_if(rate("cold"), idx in win_cold_rate),
                q_cell("cold", "p50"),
                q_cell("cold", "p95"),
                bold_if(rate("steady"), idx in win_steady_rate),
                q_cell("steady", "p50"),
                q_cell("steady", "p95"),
                q_cell("dirty", "p50"),
                q_cell("dirty", "p95"),
                bold_if(parent_s, idx in win_parent),
                bold_if(peak_s, idx in win_peak),
                r["errors"],
                r["timeouts"],
                status,
            )
        lines.append("")
    if report["cli"]:
        lines.append("## One-shot CLI\n")
        header(("Project", "Cursor", "Snapshot", "`marmennill query hover` ms",
                "`crystal tool context` ms", "Context / hover"),
               (":---", ":---", ":---", "---:", "---:", "---:"))
        for project, cli in report["cli"].items():
            hover, context_ms = cli.get("hover_ms"), cli.get("context_ms")
            ratio = f"{context_ms / hover:,.2f}×" if hover and context_ms else None
            hover_s = f"{hover:,.2f}" if hover is not None else None
            context_s = f"{context_ms:,.2f}" if context_ms is not None else None
            both = hover is not None and context_ms is not None
            row(
                project,
                f'`{cli["cursor"]}`',
                cli["cache"] or "unavailable",
                bold_if(hover_s, both and hover <= context_ms),
                bold_if(context_s, both and context_ms <= hover),
                ratio,
            )
        lines.append("")
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--server", action="append", metavar="NAME=PATH", help="repeat to select servers")
    for project in PROJECTS:
        parser.add_argument("--" + project + "-dir", type=Path, default=CORPORA / project)
    project_arguments(parser)
    parser.add_argument("--context", action="store_true", help="time one-shot hover and crystal tool context")
    parser.add_argument("--cli-only", action="store_true", help="run only the independent CLI comparison")
    parser.add_argument("--timeout", type=float, default=15)
    parser.add_argument("--startup-timeout", type=float, default=30)
    parser.add_argument("--session-timeout", type=float, default=180)
    parser.add_argument("--output", type=Path, default=HERE / "results/latest.json")
    parser.add_argument("--verbose", action="store_true", help="print missed probes and stderr tails")
    args = parser.parse_args()
    if min(args.timeout, args.startup_timeout, args.session_timeout) <= 0 or args.output.suffix != ".json":
        parser.error("Use positive timeouts and a .json output filename")
    selected = list(projects(parser, args))
    defaults = [f"{s}={s}" for s in SERVERS]
    local = HERE.parent / "bin/marmennill"
    if local.is_file():
        defaults[0] = f"marmennill={local}"
    if args.cli_only or args.repo:
        defaults = defaults[:1]
    servers = {}
    for arg in args.server or defaults:
        name, sep, path = arg.partition("=")
        if not name or not sep or name in servers:
            parser.error("--server needs a unique NAME=PATH")
        binary = shutil.which(path)
        if not binary:
            parser.error(f"{name} unavailable, use --server to select installed binaries")
        servers[name] = str(Path(binary).absolute())
    if (args.context or args.cli_only) and "marmennill" not in servers:
        parser.error("The CLI comparison requires marmennill")
    stdlib()
    suite = read_suite(selected[0].probes)
    report = dict(python=platform.python_version(), system=platform.platform(), seed=suite.get("seed", SEED),
                  suite_version=suite.get("suite_version"),
                  crystal=subprocess.check_output(["crystal", "--version"], text=True).splitlines()[0],
                  timeout_s=args.timeout, startup_timeout_s=args.startup_timeout, session_timeout_s=args.session_timeout,
                  sha256={n: digest(b) for n, b in servers.items()},
                  fixture_sha256={f: digest(HERE / f) for f in ("db_example.cr", "kemal_example.cr", "kemal.lock")}
                  if not args.repo else {},
                  probe_sha256={}, src_sha256={}, projects={}, cli={})
    args.output.parent.mkdir(exist_ok=True, parents=True)
    for project in selected:
        suite = read_suite(project.probes)
        if suite.get("seed", SEED) != report["seed"] or suite.get("suite_version") != report["suite_version"]:
            parser.error("Use fixtures from the same probe suite and seed")
        if suite.get("repo_commit", project.commit) != project.commit:
            parser.error(f"{project.probes} was sampled at a different revision")
        report["probe_sha256"][project.name] = digest(project.probes)
        report["src_sha256"][project.name] = sources(project.source)
        if not args.cli_only:
            results = report["projects"][project.name] = []
            for name, binary in servers.items():
                for session in compare(name, binary, project, args):
                    results.append(session)
                    args.output.write_text(json.dumps(report, indent=2) + "\n")
        if args.context or args.cli_only:
            report["cli"][project.name] = cli_comparison(servers["marmennill"], project)
        args.output.write_text(json.dumps(report, indent=2) + "\n")
    tables = markdown(report)
    args.output.with_suffix(".md").write_text(tables)
    print(tables)


if __name__ == "__main__":
    main()
