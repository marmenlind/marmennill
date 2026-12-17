#!/usr/bin/env python3
"""Compare stdio language servers on real Crystal projects. Only Python's standard library is needed."""
import argparse
import hashlib
import json
import math
import os
import platform
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

from lsp import Client, clock, rss
from probe import HERE, edited, load, matches, params

SERVERS = ("marmennill", "crystalline", "crystalino", "lattice", "liger", "cr-analyzer", "larimar", "ameba-ls")
FEATURES = ("definition", "typeDefinition", "hover", "references", "completion", "dirty", "rename", "inlayHint")


def percentile(samples, fraction):
    if samples:
        return round(sorted(samples)[math.ceil(len(samples) * fraction) - 1], 2)


def measure(client, root, probes, files, stats, args):
    timeout = args.timeout
    caps = client.initialize(root, timeout)
    supported = {m for m in FEATURES if caps.get(m + "Provider") not in (False, None)}
    stats["providers"] = sorted(supported)
    versions = {file: 1 for file in files}
    for file, text in files.items():
        client.send(method="textDocument/didOpen", params={"textDocument": {
            "languageId": "crystal", "version": 1, "uri": (root / file).as_uri(), "text": text}})

    def change(file, text):
        versions[file] += 1
        client.send(method="textDocument/didChange", params={
            "textDocument": {"uri": (root / file).as_uri(), "version": versions[file]},
            "contentChanges": [{"text": text}]})

    def query(p, phase):
        method = p["method"]
        request_params = params(root, p)
        if "edit" in p:
            body = edited(files[p["file"]], p["edit"])
            start = clock()
            change(p["file"], body)
        msg, now, ms = client.request("textDocument/" + method, request_params, timeout)
        if "edit" in p:
            ms = (now - start) * 1000
            change(p["file"], files[p["file"]])
        error = msg.get("error")
        try:
            ok = not error and matches(root, p, msg.get("result"))
        except (KeyError, TypeError, AttributeError, ValueError):
            ok = False
        if args.verbose and not ok:
            print(phase, p, str(msg)[:450], file=sys.stderr)
        if method == "definition" and ok and "first_ms" not in stats:
            stats["first_phase"] = phase
            stats["first_ms"] = round((now - client.started) * 1000, 2)
        if error:
            stats["errors"] += 1
        elif phase != "initial":
            stats["samples"][phase].append(round(ms, 3))
        return bool(ok)

    # First lookup is unscored. During a reported compile, issue up to 12
    # more requests. A blocked request counts even if its reply arrives late.
    if "definition" in supported:
        query(probes[0], "initial")
    wait = timeout if stats["server"] == "marmennill" else 3
    deadline = clock() + wait
    while not (client.begin or client.restore) and clock() < deadline:
        time.sleep(0.01)
    if client.restore:
        stats["reopen_ms"] = round((client.restore - client.started) * 1000, 2)
        stats["restore"] = client.state
        # A provisional restore can be followed by a full refresh.
        if client.state == "warm_stale":
            while not client.begin and clock() < deadline:
                time.sleep(0.01)
    if client.begin:
        concurrent = [] if args.no_mid_compile else probes[:12]
        for p in concurrent:
            if client.end:
                break
            if p["method"] in supported:
                query(p, "compiling")
        while not client.end:
            if clock() - client.begin > timeout:
                raise TimeoutError("compile")
            time.sleep(0.01)
        stats["analysis_s"] = round(client.end - client.started, 3)
    elif stats["server"] == "marmennill" and not client.restore:
        raise TimeoutError("startup")

    for i, p in enumerate(probes):
        feature = "dirty" if "edit" in p else p["method"]
        if p["method"] not in supported:
            continue
        row = stats["accuracy"].setdefault(feature, {"hits": 0, "total": 0})
        row["total"] += 1
        hit = query(p, "dirty" if "edit" in p else "steady")
        row["hits"] += int(hit)
        if not hit:
            stats["misses"].append(i + 1)
    stats["parent_mb"] = rss(client.proc.pid)
    if client.proc.poll() is not None:
        raise ConnectionError("Server exited during the session")


def run(name, binary, root, project, env, warm, args):
    print(f"{project} / {name}{' reopen' if warm else ''}", file=sys.stderr, flush=True)
    stats = dict(project=project, server=name, warm=warm, crashes=0, timeouts=0, errors=0,
                 accuracy={}, misses=[], samples={"steady": [], "compiling": [], "dirty": []})
    probes, files = load(root, project)
    with tempfile.TemporaryFile() as log:
        client = Client(binary, root, env, log)
        try:
            measure(client, root, probes, files, stats, args)
        except TimeoutError as exc:
            stats["timeouts"] += 1
            stats["failure"] = f"timeout during {exc}"
        except OSError as exc:
            stats["crashes"] += 1
            stats["failure"] = str(exc)
        finally:
            client.close(stats)
            if stats["exit_code"] and not stats["timeouts"]:
                stats["crashes"] = 1
            if args.verbose or stats["exit_code"]:
                log.seek(max(0, log.tell() - 1500))
                print(log.read().decode(errors="replace"), file=sys.stderr)
    stats["latency_ms"] = {k: {"p50": percentile(v, .5), "p95": percentile(v, .95), "n": len(v)}
                           for k, v in stats["samples"].items()}
    return stats


def time_command(command, root, env):
    start = clock()
    try:
        result = subprocess.run(command, cwd=root, env=env, capture_output=True, timeout=120, check=True)
        ms = round((clock() - start) * 1000, 2)
        data = json.loads(result.stdout)
        if isinstance(data, dict) and (data.get("status") == "ok" or data.get("ok")):
            return ms
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        print(f"Skipping optional timing for {command[0]}: {exc}", file=sys.stderr)
        return None
    print(f"Failed: {command}", file=sys.stderr)


def compare(name, binary, project, source, args):
    # Some servers create project-local caches and scratch sources.
    with tempfile.TemporaryDirectory() as temp:
        root = Path(temp).resolve() / project
        shutil.copytree(source, root, symlinks=True)
        env = dict(os.environ, XDG_CACHE_HOME=temp, MARMENNILL_SNAPSHOT_CACHE="1",
                   MARMENNILL_SNAPSHOT_CACHE_DIR=str(root.parent / "snapshots"))
        env.pop("MARMENNILL_WORKER_BIN", None)
        cold = run(name, binary, root, project, env, False, args)
        yield cold
        if name == "marmennill" and not cold.get("failure"):
            warm = run(name, binary, root, project, env, True, args)
            if warm.get("restore"):
                target = ("src/lavinmq/launcher.cr:119:7" if project == "lavinmq" else "src/db.cr:132:7")
                warm["cli_ms"] = time_command([binary, "query", "hover", target, "--json"], root, env)
            yield warm


def context(project, source):
    with tempfile.TemporaryDirectory() as temp:
        root = Path(temp) / project
        shutil.copytree(source, root, symlinks=True)
        if project == "lavinmq":
            cursor, main = "src/lavinmq/launcher.cr:119:7", "src/lavinmq.cr"
        else:
            cursor, main = "src/db.cr:132:7", "db_example.cr"
            shutil.copy(HERE / main, root)
        return time_command(["crystal", "tool", "context", "-f", "json", "-c", cursor, main], root, os.environ)


def markdown(report):
    lines = ["Latency columns show p50 / p95. A dash means unavailable. A miss means the initial definition did not match.\n"]

    def table(headers):
        lines.extend(["| " + " | ".join(headers) + " |", "|" + "---|" * len(headers)])

    for project, results in report["projects"].items():
        lines.append(f"## {project}\n")
        table(["Server", "Definition", "Type definition", "Hover type", "References",
               "Completion", "Dirty edits", "Rename", "Inlay hints"])
        for r in results:
            scores = []
            for feature in FEATURES:
                entry = r["accuracy"].get(feature)
                scores.append(f'{entry["hits"] / entry["total"]:.1%}'.replace(".0%", "%") if entry and not r.get("failure") else "—")
            lines.append("| " + r["label"] + " | " + " | ".join(scores) + " |")
        lines.append("")
        table(["Server", "Analysis s", "Reopen ms", "First nav ms", "Steady ms", "Compiling ms", "Dirty ms",
               "Parent MB", "Worker MB", "Crashes", "Timeouts", "Orphans", "Errors"])
        for r in results:
            def latency(phase):
                q = r["latency_ms"][phase]
                return f'{q["p50"]:.2f} / {q["p95"]:.2f}' if q["n"] else None
            first = r.get("first_ms") if r.get("first_phase") == "initial" else None
            if first is None and "definition" in r.get("providers", []):
                first = "miss"
            row = [r["label"], r.get("analysis_s"), r.get("reopen_ms"), first,
                   *map(latency, ("steady", "compiling", "dirty")),
                   r.get("parent_mb"), r.get("worker_mb"), r["crashes"], r["timeouts"], r["orphans"], r["errors"]]
            lines.append("| " + " | ".join("—" if v is None else str(v) for v in row) + " |")
        lines.append("")
        for r in results:
            if r.get("failure"):
                lines.append(f'{r["label"]} failed ({r["failure"]}).\n')
            if r.get("cli_ms"):
                lines.append(f'One-shot cached hover took {r["cli_ms"]} ms. Restore state was `{r["restore"]}`.\n')
        if report["context_ms"].get(project) is not None:
            lines.append(f'Crystal tool context took {report["context_ms"][project]} ms.\n')
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--server", action="append", metavar="NAME=PATH", help="repeat to select servers")
    parser.add_argument("--lavinmq-dir", type=Path, default=HERE / "corpora/lavinmq")
    parser.add_argument("--crystal-db-dir", type=Path, default=HERE / "corpora/crystal-db")
    parser.add_argument("--project", choices=("lavinmq", "crystal-db"))
    parser.add_argument("--context", action="store_true", help="also time crystal tool context")
    parser.add_argument("--timeout", type=float, default=60, help="seconds per request and analysis")
    parser.add_argument("--output", type=Path, default=HERE / "results/latest.json")
    parser.add_argument("--no-mid-compile", action="store_true", help="omit requests during compile progress")
    parser.add_argument("--verbose", action="store_true", help="print missed probes and stderr tails")
    args = parser.parse_args()
    if args.timeout <= 0 or args.output.suffix != ".json":
        parser.error("Use a positive timeout and a .json output filename")
    defaults = [f"{s}={s}" for s in SERVERS]
    local = HERE.parent / "bin/marmennill"
    if local.is_file():
        defaults[0] = f"marmennill={local}"
    servers = {}
    for arg in args.server or defaults:
        name, sep, path = arg.partition("=")
        if not name or not sep or name in servers:
            parser.error("--server needs a unique NAME=PATH")
        binary = shutil.which(path)
        if binary:
            servers[name] = str(Path(binary).absolute())
        else:
            print(f"Skipping {name}: executable unavailable", file=sys.stderr)
    report = {"python": platform.python_version(), "system": platform.system(),
              "sha256": {n: hashlib.sha256(Path(b).read_bytes()).hexdigest() for n, b in servers.items()},
              "projects": {}, "context_ms": {}}
    for project, source in [("lavinmq", args.lavinmq_dir), ("crystal-db", args.crystal_db_dir)]:
        if not servers and not args.context:
            break
        if args.project and args.project != project:
            continue
        if not (source / "shard.yml").is_file():
            parser.error(f"Missing {project}. Run benchmarks/setup_corpora.sh or pass --{project}-dir.")
        results = report["projects"][project] = []
        for name, binary in servers.items():
            for run_data in compare(name, binary, project, source.resolve(), args):
                run_data["label"] = name + (" (reopen)" if run_data["warm"] else "")
                results.append(run_data)
        if args.context and shutil.which("crystal"):
            report["context_ms"][project] = context(project, source)
    args.output.parent.mkdir(exist_ok=True, parents=True)
    args.output.write_text(json.dumps(report, indent=2) + "\n")
    tables = markdown(report)
    args.output.with_suffix(".md").write_text(tables)
    print(tables)


if __name__ == "__main__":
    main()
