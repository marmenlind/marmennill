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
from contextlib import nullcontext
from pathlib import Path

from lsp import CLEAR_LS_BACKGROUND_TITLES, Client, clock
from probe import (HERE, apply_text_edits, completion_rank, crystal_format, edited, load,
                   load_scenarios, lsp_method, matches, params, read_suite, stdlib)
from projects import CORPORA, PROJECTS, SEED, project_arguments, projects

SERVERS = ("marmennill", "microlite", "clear-ls", "crystalline")
MICROLITE_CONFIGS = {
    "crystal-db": ("microlite (src/db.cr)", {"entrypoints": [{"path": "src/db.cr"}]}),
}
CLEAR_LS_CONFIGS = {
    "kemal": ("clear-ls (src/kemal.cr)", {"compiler": {"entries": ["src/kemal.cr"]}}),
    "crystal-db": ("clear-ls (src/db.cr)", {"compiler": {"entries": ["src/db.cr"]}}),
}
CORE_FEATURES = (
    "definition", "typeDefinition", "implementation", "hover", "references",
    "completion", "rename", "prepareRename", "inlayHint", "signatureHelp",
)
EXTRA_FEATURES = (
    "documentSymbol", "workspaceSymbol", "documentHighlight", "semanticTokens",
    "foldingRange", "selectionRange", "formatting", "rangeFormatting", "codeAction",
    "dirty", "broken", "crossDirty", "negative",
)
FEATURES = CORE_FEATURES + EXTRA_FEATURES
MUTATING_METHODS = frozenset(("broken", "crossDirty", "formatting", "rangeFormatting", "codeAction"))
CAPABILITY_KEYS = {
    "definition": "definitionProvider",
    "typeDefinition": "typeDefinitionProvider",
    "implementation": "implementationProvider",
    "hover": "hoverProvider",
    "references": "referencesProvider",
    "completion": "completionProvider",
    "rename": "renameProvider",
    "inlayHint": "inlayHintProvider",
    "signatureHelp": "signatureHelpProvider",
    "documentSymbol": "documentSymbolProvider",
    "workspaceSymbol": "workspaceSymbolProvider",
    "documentHighlight": "documentHighlightProvider",
    "semanticTokens": "semanticTokensProvider",
    "foldingRange": "foldingRangeProvider",
    "selectionRange": "selectionRangeProvider",
    "formatting": "documentFormattingProvider",
    "rangeFormatting": "documentRangeFormattingProvider",
    "codeAction": "codeActionProvider",
}


def advertised_providers(caps):
    supported = {feat for feat, key in CAPABILITY_KEYS.items() if caps.get(key) not in (False, None)}
    ren = caps.get("renameProvider")
    if isinstance(ren, dict) and ren.get("prepareProvider"):
        supported.add("prepareRename")
    return supported


def all_advertised_capabilities(caps):
    out = set(advertised_providers(caps))
    for k, v in caps.items():
        if k.endswith("Provider") and v not in (False, None):
            name = k[:-8]
            if name == "documentFormatting":
                out.add("formatting")
            elif name == "documentRangeFormatting":
                out.add("rangeFormatting")
            else:
                out.add(name)
    return sorted(out)


def raw_advertised_providers(caps):
    return sorted(k[:-8] for k, v in caps.items() if k.endswith("Provider") and v not in (False, None))


def probe_is_mutating(p):
    return ("edit" in p and p["method"] in ("hover", "definition")) or p["method"] in MUTATING_METHODS


def probe_feature(p):
    if "edit" in p and p["method"] in ("hover", "definition"):
        return "dirty"
    return p["method"]


def probe_required_provider(p):
    m = p["method"]
    if m in ("negative", "broken", "crossDirty"):
        return p["query_method"]
    return m


def percentile(samples, fraction):
    if samples:
        return round(sorted(samples)[math.ceil(len(samples) * fraction) - 1], 2)


def summarize(rows):
    correct = [row["ms"] for row in rows if row["status"] == "hit"]
    return dict(total=len(rows), hits=len(correct), under_200=sum(ms < 200 for ms in correct),
                p50=percentile(correct, .5), p95=percentile(correct, .95))


def schedule(probes):
    steady = [i for i, p in enumerate(probes, 1) if not probe_is_mutating(p)]
    dirty = [i for i, p in enumerate(probes, 1) if probe_is_mutating(p)]
    opening = []
    for method in ("definition", "hover"):
        opening.extend([i for i in steady if probes[i-1]["method"] == method][:10])
    return {phase: [dict(id=i, status="unattempted") for i in ids]
            for phase, ids in (("cold", opening), ("steady", steady), ("dirty", dirty))}


def score(stats, probes):
    stats["latency_ms"] = {phase: summarize(rows) for phase, rows in stats["samples"].items()}
    stats["accuracy"] = {}
    all_rows = {r["id"]: r for phase in ("steady", "dirty") for r in stats["samples"][phase]}
    for feature in FEATURES:
        rows = [all_rows[i] for i, p in enumerate(probes, 1) if probe_feature(p) == feature and i in all_rows]
        supported_rows = [r for r in rows if r["status"] != "unsupported"]
        if supported_rows:
            stats["accuracy"][feature] = dict(total=len(supported_rows), hits=sum(r["status"] == "hit" for r in supported_rows))
    comp_rows = [r for r in stats["samples"]["steady"] if probes[r["id"]-1]["method"] == "completion"]
    if comp_rows and any(r["status"] != "unsupported" for r in comp_rows):
        ranks = [r["rank"] for r in comp_rows if r.get("rank")]
        n = len(comp_rows)
        stats["completion_ranking"] = dict(
            total=n,
            top1=sum(rk == 1 for rk in ranks),
            top5=sum(rk <= 5 for rk in ranks),
            mrr=round(sum(1.0 / rk for rk in ranks) / n, 3) if n else 0.0,
        )
    stats["errors"] = sum(row["status"] == "error" for rows in stats["samples"].values() for row in rows)


def response(root, p, msg, *, context=None):
    if "error" in msg:
        if p["method"] == "negative" and p.get("query_method") == "prepareRename":
            code = (msg.get("error") or {}).get("code")
            if code in (-32600, -32602, -32803):
                return "hit"
        return "error"
    res = msg.get("result")
    if p["method"] == "negative":
        return "hit" if matches(root, p, res, context=context) else "wrong"
    if not res:
        return "empty"
    try:
        if matches(root, p, res, context=context):
            return "hit"
    except (AttributeError, IndexError, KeyError, TypeError, ValueError):
        pass
    return "wrong"


def run_diagnostics_and_saves(client, root, files, versions, scenarios, stats, args):
    diag_stats = {}
    save_stats = {}
    if not scenarios or client.proc.poll() is not None:
        return diag_stats, save_stats

    def change(file, text):
        versions[file] += 1
        client.send(method="textDocument/didChange", params={
            "textDocument": {"uri": (root / file).as_uri(), "version": versions[file]},
            "contentChanges": [{"text": text}]})

    def save(file, text):
        client.send(method="textDocument/didSave", params={
            "textDocument": {"uri": (root / file).as_uri()}, "text": text})

    syn = scenarios.get("syntax_error")
    if syn and syn["file"] in files:
        f = syn["file"]
        uri = (root / f).as_uri()
        orig = files[f]
        broken = edited(orig, syn["edit"])
        t0 = clock()
        change(f, broken)
        err_ms, _ = client.wait_diagnostic(uri, syn["line"] - 1, since=t0, want_error=True, timeout=3.0, version=versions[f])
        if err_ms is None:
            err_ms, _ = client.wait_diagnostic(uri, None, since=t0, want_error=True, timeout=0.1, version=versions[f])
        diag_stats["syntax_err_ms"] = err_ms
        t1 = clock()
        change(f, orig)
        clr_ms = None
        if err_ms is not None:
            clr_ms, _ = client.wait_diagnostic(uri, None, since=t1, want_error=False, timeout=3.0, version=versions[f])
        diag_stats["syntax_clear_ms"] = clr_ms

    te = scenarios.get("type_error")
    if te and te["file"] in files and client.proc.poll() is None:
        f = te["file"]
        uri = (root / f).as_uri()
        orig = files[f]
        bad_src = edited(orig, {"replace_line": te["line"], "old": te["old"], "new": te["bad"]})
        unsaved_ms = save_ms = clr_ms = None
        wrote_disk = False
        try:
            t0 = clock()
            change(f, bad_src)
            unsaved_ms, _ = client.wait_diagnostic(uri, te["line"] - 1, since=t0, want_error=True, timeout=3.0, version=versions[f])
            if unsaved_ms is None and stats.get("mode") not in ("lightweight", "no_compiler"):
                (root / f).write_text(bad_src, encoding="utf-8")
                wrote_disk = True
                t_save = clock()
                save(f, bad_src)
                save_ms, _ = client.wait_diagnostic(uri, te["line"] - 1, since=t_save, want_error=True, timeout=45.0)
        finally:
            t_clr = clock()
            if wrote_disk:
                (root / f).write_text(orig, encoding="utf-8")
            if client.proc.poll() is None:
                change(f, orig)
                if wrote_disk:
                    save(f, orig)
        if client.proc.poll() is None and (unsaved_ms is not None or save_ms is not None):
            clr_timeout = 45.0 if wrote_disk else 3.0
            clr_ms, _ = client.wait_diagnostic(uri, te["line"] - 1, since=t_clr, want_error=False, timeout=clr_timeout)
        if wrote_disk and client.proc.poll() is None:
            client.wait_progress_since(t_clr, detect_timeout=1.5, finish_timeout=45.0,
                                       watch_children=stats.get("mode") == "macros")
            time.sleep(0.2)
        diag_stats["type_err_unsaved_ms"] = unsaved_ms
        diag_stats["type_err_save_ms"] = save_ms
        diag_stats["type_clear_ms"] = clr_ms

    sf = scenarios.get("save_file")
    if sf and sf in files and client.proc.poll() is None and stats.get("mode") != "lightweight":
        watch_children = stats.get("mode") == "macros"
        orig = files[sf]
        t_noop = clock()
        save(sf, orig)
        noop_recompiled, noop_ms = client.wait_progress_since(t_noop, detect_timeout=1.5, finish_timeout=45.0,
                                                              watch_children=watch_children)
        save_stats["noop_save_recompiled"] = noop_recompiled
        save_stats["noop_save_ms"] = noop_ms

        mod = orig + "\n# benchmark save check\n"
        (root / sf).write_text(mod, encoding="utf-8")
        try:
            t_edit = clock()
            change(sf, mod)
            save(sf, mod)
            edit_recompiled, edit_ms = client.wait_progress_since(t_edit, detect_timeout=2.0, finish_timeout=45.0,
                                                                  watch_children=watch_children)
            save_stats["edit_save_recompiled"] = edit_recompiled
            save_stats["edit_save_ms"] = edit_ms
        finally:
            (root / sf).write_text(orig, encoding="utf-8")
            if client.proc.poll() is None:
                t_rev = clock()
                change(sf, orig)
                save(sf, orig)
                client.wait_progress_since(t_rev, detect_timeout=2.0, finish_timeout=45.0,
                                           watch_children=watch_children)

    return diag_stats, save_stats


def _client_lock(client):
    lock = getattr(client, "state_lock", None)
    return lock if hasattr(lock, "__enter__") else nullcontext()


def _capture_startup(client, stats, *, warm):
    with _client_lock(client):
        started = getattr(client, "started", None)
        begin = getattr(client, "begin", None)
        end = getattr(client, "end", None)
        end_message = getattr(client, "end_message", None)
        restore = getattr(client, "restore", None)
        state = getattr(client, "state", None)
    if isinstance(started, (int, float)):
        if isinstance(begin, (int, float)):
            stats["compile_begin_ms"] = round((begin - started) * 1000, 3)
        if isinstance(end, (int, float)):
            stats["analysis_s"] = round(end - started, 3)
        if warm and isinstance(restore, (int, float)):
            stats.update(restore=state, reopen_ms=round((restore - started) * 1000, 2))
    if isinstance(end_message, str):
        stats["analysis_message"] = end_message
    return state


def measure(client, root, probes, files, stats, args, *, init_options=None, scenarios=None):
    caps = client.initialize(root, args.startup_timeout, init_options=init_options)
    supported = advertised_providers(caps)
    stats["providers"] = sorted(supported)
    stats["capabilities"] = all_advertised_capabilities(caps)
    stats["raw_providers"] = raw_advertised_providers(caps)
    sem_cap = caps.get("semanticTokensProvider")
    legend_size = len(sem_cap["legend"]["tokenTypes"]) if isinstance(sem_cap, dict) and isinstance(sem_cap.get("legend"), dict) else None
    ca_cap = caps.get("codeActionProvider")
    resolve_code_action = isinstance(ca_cap, dict) and bool(ca_cap.get("resolveProvider"))

    samples = stats["samples"]
    for rows in samples.values():
        for row in rows:
            if probe_required_provider(probes[row["id"]-1]) not in supported:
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

    def record(row, msg, ms, *, context=None):
        p = probes[row["id"]-1]
        status = response(root, p, msg, context=context)
        row.update(status=status, ms=round(ms, 6))
        if p["method"] == "completion" and "error" not in msg:
            rk = completion_rank(p["symbol"], msg.get("result"))
            if rk is not None:
                row["rank"] = rk
        if args.verbose and status != "hit":
            print(stats["phase"], row["id"], p["method"], status, str(msg)[:450], file=sys.stderr)

    stats["phase"] = "cold"
    pending = {}
    for row in samples["cold"]:
        if row["status"] != "unsupported":
            p = probes[row["id"]-1]
            serial, start = client.submit(lsp_method(p), params(root, p))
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
        srv = stats["server"]
        is_macros = stats.get("mode") == "macros"
        wait_limit = max(args.startup_timeout, 65) if is_macros else (
            max(args.startup_timeout, 45) if srv == "clear-ls" else (
                args.startup_timeout if srv == "marmennill" or srv.startswith("microlite") else 3))
        deadline = clock() + wait_limit
        quiet_since = None
        while True:
            if client.proc.poll() is not None:
                raise ConnectionError("Server exited")
            if srv == "clear-ls":
                with _client_lock(client):
                    active = any(t not in CLEAR_LS_BACKGROUND_TITLES for t in client.active_progress.values())
                    saw_any = client.begin is not None or client.restore is not None
                    saw_check = any(kind == "end" and title == "Checking project" for _, _, kind, title, _ in client.progress_log)
                if saw_any and not active:
                    if quiet_since is None:
                        quiet_since = clock()
                    elif clock() - quiet_since >= (0.4 if saw_check else 1.2):
                        client.end = client.last_progress_end or quiet_since
                        break
                else:
                    quiet_since = None
                if clock() >= deadline:
                    break
            else:
                if client.end or client.state == "ready":
                    break
                if not client.begin and clock() >= deadline:
                    break
            time.sleep(.01)
        if is_macros and client.proc.poll() is None:
            spawn_deadline = clock() + 0.8
            saw_child = False
            while clock() < spawn_deadline:
                if client.active_children():
                    saw_child = True
                    break
                time.sleep(0.02)
            if saw_child:
                while clock() < deadline:
                    if client.proc.poll() is not None:
                        raise ConnectionError("Server exited")
                    if not client.active_children():
                        client.end = clock()
                        break
                    time.sleep(0.05)

    stats["_startup_state"] = _capture_startup(client, stats, warm=bool(stats.get("warm")))
    stats["_startup_frozen"] = True

    clean_errors = 0
    for f in files:
        diags = client.diagnostics_for((root / f).as_uri())
        clean_errors += sum(1 for d in diags if d.get("severity", 1) == 1)

    consecutive = 0
    for phase in ("steady", "dirty"):
        stats["phase"] = phase
        for row in samples[phase]:
            if row["status"] == "unsupported":
                continue
            p = probes[row["id"]-1]
            m = p["method"]
            file = p["file"]
            row.update(status="pending")
            ctx = {"legend_size": legend_size, "source": files[file]}
            reverts = []
            try:
                if m == "crossDirty":
                    tf = p["target_file"]
                    t_body = edited(files[tf], p["target_edit"])
                    start = clock()
                    change(tf, t_body)
                    reverts.append((tf, files[tf]))
                    msg, now, ms = client.request(lsp_method(p), params(root, p), args.timeout)
                    record(row, msg, (now - start) * 1000, context=ctx)
                elif m == "formatting":
                    dirty_src = edited(files[file], p["edit"])
                    ctx["dirty_source"] = dirty_src
                    start = clock()
                    change(file, dirty_src)
                    reverts.append((file, files[file]))
                    msg, now, ms = client.request(lsp_method(p), params(root, p), args.timeout)
                    elapsed_ms = (now - start) * 1000
                    if "error" not in msg and isinstance(msg.get("result"), list):
                        fmt_src = apply_text_edits(dirty_src, msg["result"])
                        if crystal_format(dirty_src) == fmt_src:
                            change(file, fmt_src)
                            clean_msg, _, _ = client.request(lsp_method(p), params(root, p), args.timeout)
                            if "error" not in clean_msg and isinstance(clean_msg.get("result"), list):
                                ctx["clean_edits"] = clean_msg["result"]
                    record(row, msg, elapsed_ms, context=ctx)
                elif m == "rangeFormatting":
                    dirty_src = edited(files[file], p["edit"])
                    ctx["dirty_source"] = dirty_src
                    start = clock()
                    change(file, dirty_src)
                    reverts.append((file, files[file]))
                    msg, now, ms = client.request(lsp_method(p), params(root, p), args.timeout)
                    record(row, msg, (now - start) * 1000, context=ctx)
                elif m == "codeAction":
                    dirty_src = edited(files[file], p["edit"])
                    ctx["dirty_source"] = dirty_src
                    uri = (root / file).as_uri()
                    t_edit = clock()
                    change(file, dirty_src)
                    reverts.append((file, files[file]))
                    _, diags = client.wait_diagnostic(uri, p["line"] - 1, since=t_edit, want_error=True,
                                                      timeout=0.5, version=versions[file])
                    pos = p["pos"]
                    exp = p["expect"]
                    if exp["kind"] == "typo":
                        end_char = pos["character"] + len(exp["bad"])
                        rng = {"start": pos, "end": {"line": pos["line"], "character": end_char}}
                        if not diags:
                            diags = [{
                                "range": rng,
                                "severity": 1,
                                "message": f"undefined method '{exp['bad']}'\nDid you mean '{exp['fixed']}'?",
                            }]
                    else:
                        header_len = len(dirty_src.splitlines()[pos["line"]])
                        rng = {"start": pos, "end": {"line": pos["line"], "character": header_len}}
                        if not diags and exp.get("owner"):
                            diags = [{
                                "range": rng,
                                "severity": 1,
                                "message": f"abstract 'def {exp['owner']}#{exp['method']}' must be implemented by '__BenchStubImpl'",
                            }]
                    ca_params = {
                        "textDocument": {"uri": uri},
                        "range": rng,
                        "context": {"diagnostics": diags},
                    }
                    start = clock()
                    msg, now, ms = client.request("textDocument/codeAction", ca_params, args.timeout)
                    elapsed_ms = (now - start) * 1000
                    if resolve_code_action and "error" not in msg and isinstance(msg.get("result"), list):
                        resolved = []
                        for act in msg["result"]:
                            if isinstance(act, dict) and not act.get("edit") and act.get("data") is not None:
                                r_msg, _, _ = client.request("codeAction/resolve", act, args.timeout)
                                resolved.append(r_msg.get("result") or act)
                            else:
                                resolved.append(act)
                        msg = dict(msg, result=resolved)
                    record(row, msg, elapsed_ms, context=ctx)
                elif phase == "dirty":
                    body = edited(files[file], p["edit"])
                    ctx["source"] = body
                    start = clock()
                    change(file, body)
                    reverts.append((file, files[file]))
                    msg, now, ms = client.request(lsp_method(p), params(root, p), args.timeout)
                    record(row, msg, (now - start) * 1000, context=ctx)
                else:
                    msg, now, ms = client.request(lsp_method(p), params(root, p), args.timeout)
                    record(row, msg, ms, context=ctx)
                consecutive = 0
            except TimeoutError:
                row.update(status="timeout")
                stats["timeouts"] += 1
                consecutive += 1
                if consecutive >= 3:
                    raise
            finally:
                if client.proc.poll() is None:
                    for rf, orig_text in reversed(reverts):
                        change(rf, orig_text)
        if phase == "steady":
            stats["parent_mb"] = client.monitor.snapshot()

    if scenarios is not None and client.proc.poll() is None:
        time.sleep(0.25)
        stats["phase"] = "diagnostics"
        diag_stats, save_stats = run_diagnostics_and_saves(client, root, files, versions, scenarios, stats, args)
        diag_stats["clean_errors"] = clean_errors
        stats["diagnostics"] = diag_stats
        stats["save_cycle"] = save_stats
    stats["phase"] = "shutdown"


def run(name, binary, root, project, env, warm, args, *, label=None, mode=None, init_options=None, extra_args=(),
        extra_raw_providers=()):
    root = Path(root).resolve()
    label = label or (name + (" (disk cache)" if warm else ""))
    print(f"{project.name} / {label}", file=sys.stderr, flush=True)
    probes, files = load(root, project.name, project.probes)
    scenarios = load_scenarios(project.name, project.probes)
    stats = dict(server=name, label=label, warm=warm, phase="initialize", timeouts=0, crashes=0,
                 samples=schedule(probes))
    if mode:
        stats["mode"] = mode
    with tempfile.TemporaryFile() as log:
        client = Client(binary, root, env, log, extra_args=extra_args)

        def expire():
            stats["wall_cap"] = True
            client.monitor.kill_tree()

        watchdog = threading.Timer(args.session_timeout, expire)
        watchdog.start()
        try:
            measure(client, root, probes, files, stats, args, init_options=init_options, scenarios=scenarios)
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
        if extra_raw_providers and "raw_providers" in stats:
            stats["raw_providers"] = sorted(set(stats["raw_providers"]) | set(extra_raw_providers))
        frozen = stats.pop("_startup_frozen", False)
        startup_state = stats.pop("_startup_state", None)
        if not frozen:
            startup_state = _capture_startup(client, stats, warm=warm)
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
        if warm and not stats.get("reopen_ms"):
            failure = "cache not restored"
        elif mode == "cold_compile" and startup_state != "ready" and stats.get("analysis_message") not in (None, "Completed successfully."):
            failure = f"analysis: {stats['analysis_message'].rstrip('.')}"
    if failure:
        rows = stats["samples"].get(phase, [])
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
    env = dict(os.environ, XDG_CACHE_HOME=temp,
               MARMENNILL_SNAPSHOT_CACHE="1",
               MARMENNILL_SNAPSHOT_CACHE_DIR=str(Path(temp) / "snapshots"),
               CLEAR_LS_CACHE_DIR=str(Path(temp) / "clear-ls"))
    env.pop("MARMENNILL_WORKER_BIN", None)
    return env


def probe_full_providers(binary, project, timeout):
    with tempfile.TemporaryDirectory() as temp:
        root = project.server_workspace(Path(temp) / project.source.name)
        env = dict(environment(temp), MARMENNILL_SNAPSHOT_CACHE="0",
                   MARMENNILL_WORKER_BIN="/nonexistent-worker")
        stats = {}
        with tempfile.TemporaryFile() as log:
            client = Client(binary, root, env, log)
            try:
                caps = client.initialize(root, timeout, pull_diagnostics=True)
                return raw_advertised_providers(caps)
            except (TimeoutError, OSError):
                return []
            finally:
                client.close(stats)


def compare(name, binary, project, args, *, extra_raw_providers=()):
    if name == "marmennill":
        with tempfile.TemporaryDirectory() as lw_temp:
            lw_root = project.server_workspace(Path(lw_temp) / project.source.name)
            lw_env = dict(environment(lw_temp), MARMENNILL_SNAPSHOT_CACHE="0",
                          MARMENNILL_WORKER_BIN="/nonexistent-worker")
            yield run(name, binary, lw_root, project, lw_env, False, args,
                      label="marmennill (lightweight)", mode="lightweight",
                      extra_raw_providers=extra_raw_providers)
    with tempfile.TemporaryDirectory() as temp:
        root = project.server_workspace(Path(temp) / project.source.name)
        env = environment(temp)
        cold_label = "marmennill (cold compile)" if name == "marmennill" else ("clear-ls (cold)" if name == "clear-ls" else name)
        cold_mode = "cold_compile" if name == "marmennill" else None
        cold = run(name, binary, root, project, env, False, args, label=cold_label, mode=cold_mode,
                   extra_raw_providers=extra_raw_providers)
        yield cold
        if name in ("marmennill", "clear-ls") and not cold.get("failure"):
            yield run(name, binary, root, project, env, True, args,
                      label=f"{name} (disk cache)", mode="disk_cache",
                      extra_raw_providers=extra_raw_providers)
    if name == "clear-ls":
        with tempfile.TemporaryDirectory() as nc_temp:
            nc_root = project.server_workspace(Path(nc_temp) / project.source.name)
            yield run(name, binary, nc_root, project, environment(nc_temp), False, args,
                      label="clear-ls (no compiler)", mode="no_compiler",
                      init_options={"compiler": {"enabled": False}},
                      extra_raw_providers=extra_raw_providers)
    if name == "microlite":
        with tempfile.TemporaryDirectory() as mac_temp:
            mac_root = project.server_workspace(Path(mac_temp) / project.source.name)
            yield run(name, binary, mac_root, project, environment(mac_temp), False, args,
                      label="microlite (--macros)", mode="macros",
                      extra_args=("--stdio", "--macros"),
                      extra_raw_providers=extra_raw_providers)
    if name == "microlite" and project.pinned and project.name in MICROLITE_CONFIGS:
        cfg_label, cfg_body = MICROLITE_CONFIGS[project.name]
        with tempfile.TemporaryDirectory() as cfg_temp:
            cfg_root = project.server_workspace(Path(cfg_temp) / project.source.name)
            (cfg_root / ".microlite.json").write_text(json.dumps(cfg_body, indent=2) + "\n")
            yield run(name, binary, cfg_root, project, environment(cfg_temp), False, args,
                      label=cfg_label, mode="configured",
                      extra_raw_providers=extra_raw_providers)
        with tempfile.TemporaryDirectory() as cfg_mac_temp:
            cfg_mac_root = project.server_workspace(Path(cfg_mac_temp) / project.source.name)
            (cfg_mac_root / ".microlite.json").write_text(json.dumps(cfg_body, indent=2) + "\n")
            yield run(name, binary, cfg_mac_root, project, environment(cfg_mac_temp), False, args,
                      label=cfg_label.replace("microlite (", "microlite (--macros, ", 1), mode="macros",
                      extra_args=("--stdio", "--macros"),
                      extra_raw_providers=extra_raw_providers)
    if name == "clear-ls" and project.pinned and project.name in CLEAR_LS_CONFIGS:
        cfg_label, cfg_opts = CLEAR_LS_CONFIGS[project.name]
        with tempfile.TemporaryDirectory() as cfg_temp:
            cfg_root = project.server_workspace(Path(cfg_temp) / project.source.name)
            yield run(name, binary, cfg_root, project, environment(cfg_temp), False, args,
                      label=cfg_label, mode="configured", init_options=cfg_opts,
                      extra_raw_providers=extra_raw_providers)


def cli_comparison(binary, project):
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

    core_titles = ("Server", "Definition", "Type def", "Impl", "Hover", "References",
                   "Completion", "Comp Top-1/5", "Rename", "Prepare", "Inlay hints", "Sig help")
    core_align = [":---", *(["---:"] * 11)]
    extra_titles = ("Server", "DocSym", "WsSym", "Highlight", "SemTok", "Folding", "Selection",
                    "Format", "RangeFmt", "CodeAct", "Dirty", "Broken", "CrossDirty", "Negative")
    extra_align = [":---", *(["---:"] * 13)]
    perf_titles = (
        "Server", "Analysis s", "Reopen ms", "Open <200ms %", "Open p50 ms", "Open p95 ms",
        "Steady <200ms %", "Steady p50 ms", "Steady p95 ms", "Dirty p50 ms", "Dirty p95 ms",
        "Parent MB", "Peak tree MB", "Errors", "Timeouts", "Status",
    )
    perf_align = [":---", *(["---:"] * 14), ":---"]
    diag_titles = ("Server", "Clean errs", "Syntax err ms", "Syntax clr ms",
                   "Type unsaved ms", "Type save ms", "Type clr ms", "No-op recompile", "Edit save ms")
    diag_align = [":---", *(["---:"] * 6), ":---:", "---:"]

    for project, results in report["projects"].items():
        lines.append(f"## {project}\n")
        header(core_titles, core_align)
        acc_best = {
            f: best_values(
                [r["accuracy"][f]["hits"] / r["accuracy"][f]["total"]
                 if f in r["accuracy"] and r["accuracy"][f]["total"] else None
                 for r in results],
                higher=True,
            )
            for f in FEATURES
        }
        mrr_best = best_values(
            [r["completion_ranking"]["mrr"] if "completion_ranking" in r else None for r in results],
            higher=True,
        )
        for idx, r in enumerate(results):
            scores = r["accuracy"]
            def cell(feat):
                if feat not in scores:
                    return None
                return bold_if(percentage(scores[feat]["hits"], scores[feat]["total"]), idx in acc_best[feat])
            rk = r.get("completion_ranking")
            rk_cell = bold_if(f'{percentage(rk["top1"], rk["total"])} / {percentage(rk["top5"], rk["total"])}',
                              idx in mrr_best) if rk else None
            row(r["label"], cell("definition"), cell("typeDefinition"), cell("implementation"),
                cell("hover"), cell("references"), cell("completion"), rk_cell,
                cell("rename"), cell("prepareRename"), cell("inlayHint"), cell("signatureHelp"))
        lines.append("")

        header(extra_titles, extra_align)
        for idx, r in enumerate(results):
            scores = r["accuracy"]
            def cell(feat):
                if feat not in scores:
                    return None
                return bold_if(percentage(scores[feat]["hits"], scores[feat]["total"]), idx in acc_best[feat])
            row(r["label"], *(cell(f) for f in EXTRA_FEATURES))
        lines.append("")

        header(perf_titles, perf_align)
        def ok_val(r, val):
            return None if r.get("failure") else val
        win_analysis = best_values([ok_val(r, r.get("analysis_s")) for r in results])
        win_reopen = best_values([ok_val(r, r.get("reopen_ms")) for r in results])
        win_cold_rate = best_values(
            [ok_val(r, r["latency_ms"]["cold"]["under_200"] / r["latency_ms"]["cold"]["total"])
             if r["latency_ms"]["cold"]["total"] else None for r in results], higher=True)
        win_steady_rate = best_values(
            [ok_val(r, r["latency_ms"]["steady"]["under_200"] / r["latency_ms"]["steady"]["total"])
             if r["latency_ms"]["steady"]["total"] else None for r in results], higher=True)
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
            parent_s = f'{r["parent_mb"]:,.1f}' if r.get("parent_mb") is not None else None
            peak_s = f'{r["peak_tree_mb"]:,.1f}' if r.get("peak_tree_mb") is not None else None
            status = r.get("failure", "complete")
            if r.get("shutdown_timeout"):
                status += ", shutdown timeout"
            analysis_s = f'{r["analysis_s"]:,.3f}' if r.get("analysis_s") is not None else None
            reopen_ms = f'{r["reopen_ms"]:,.2f}' if r.get("reopen_ms") is not None else None
            row(r["label"], bold_if(analysis_s, idx in win_analysis), bold_if(reopen_ms, idx in win_reopen),
                bold_if(rate("cold"), idx in win_cold_rate), q_cell("cold", "p50"), q_cell("cold", "p95"),
                bold_if(rate("steady"), idx in win_steady_rate), q_cell("steady", "p50"), q_cell("steady", "p95"),
                q_cell("dirty", "p50"), q_cell("dirty", "p95"),
                bold_if(parent_s, idx in win_parent), bold_if(peak_s, idx in win_peak),
                r["errors"], r["timeouts"], status)
        lines.append("")

        if any("diagnostics" in r for r in results):
            header(diag_titles, diag_align)
            win_syn = best_values([r.get("diagnostics", {}).get("syntax_err_ms") for r in results])
            win_tu = best_values([r.get("diagnostics", {}).get("type_err_unsaved_ms") for r in results])
            win_ts = best_values([r.get("diagnostics", {}).get("type_err_save_ms") for r in results])
            win_es = best_values([r.get("save_cycle", {}).get("edit_save_ms") for r in results])
            for idx, r in enumerate(results):
                dg = r.get("diagnostics") or {}
                sc = r.get("save_cycle") or {}
                def ms_cell(val, win=False):
                    return bold_if(f"{val:,.2f}", win) if val is not None else None
                noop = None
                if "noop_save_recompiled" in sc:
                    noop = "yes" if sc["noop_save_recompiled"] else "no"
                row(r["label"], dg.get("clean_errors"),
                    ms_cell(dg.get("syntax_err_ms"), idx in win_syn),
                    ms_cell(dg.get("syntax_clear_ms")),
                    ms_cell(dg.get("type_err_unsaved_ms"), idx in win_tu),
                    ms_cell(dg.get("type_err_save_ms"), idx in win_ts),
                    ms_cell(dg.get("type_clear_ms")),
                    noop,
                    ms_cell(sc.get("edit_save_ms"), idx in win_es))
            lines.append("")

    if report.get("bytes") and report["projects"]:
        first_sessions = next(iter(report["projects"].values()))
        by_server = {}
        for s in first_sessions:
            if s["server"] not in by_server or by_server[s["server"]].get("mode") == "lightweight":
                by_server[s["server"]] = s
        lines.append("## Capabilities and binary size\n")
        cap_cols = (
            "definition", "typeDefinition", "implementation", "hover", "references",
            "completion", "rename", "prepareRename", "inlayHint", "signatureHelp",
            "documentSymbol", "workspaceSymbol", "documentHighlight", "semanticTokens",
            "foldingRange", "selectionRange", "formatting", "rangeFormatting", "codeAction",
            "callHierarchy", "typeHierarchy",
        )
        cap_short = (
            "Server", "Disk MB", "Def", "TDef", "Impl", "Hov", "Ref", "Cmp", "Ren", "PRen",
            "Inl", "Sig", "DSym", "WSym", "Hi", "Sem", "Fld", "Sel", "Fmt", "RFmt", "Act", "CallH", "TypeH",
        )
        header(cap_short, [":---", "---:", *([":---:"] * len(cap_cols))])
        for srv, sz in report["bytes"].items():
            caps_set = set((by_server.get(srv) or {}).get("capabilities") or [])
            row(srv, f"{sz / 1e6:.1f}", *("yes" if c in caps_set else "—" for c in cap_cols))
        lines.append("")

    if report.get("cli"):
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
            row(project, f'`{cli["cursor"]}`', cli["cache"] or "unavailable",
                bold_if(hover_s, both and hover <= context_ms),
                bold_if(context_s, both and context_ms <= hover), ratio)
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
    parser.add_argument("--startup-timeout", type=float, default=35)
    parser.add_argument("--session-timeout", type=float, default=300)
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
                  bytes={n: Path(b).stat().st_size for n, b in servers.items()},
                  fixture_sha256={f: digest(HERE / f) for f in ("db_example.cr", "kemal_example.cr", "kemal.lock")}
                  if not args.repo else {},
                  probe_sha256={}, src_sha256={}, projects={}, cli={})
    args.output.parent.mkdir(exist_ok=True, parents=True)
    full_providers = {} if args.cli_only else {
        n: probe_full_providers(b, selected[0], args.startup_timeout) for n, b in servers.items()
    }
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
                for session in compare(name, binary, project, args,
                                       extra_raw_providers=full_providers.get(name, ())):
                    results.append(session)
                    args.output.write_text(json.dumps(report, indent=2) + "\n")
        if args.context or args.cli_only:
            report["cli"][project.name] = cli_comparison(servers["marmennill"], project)
        args.output.write_text(json.dumps(report, indent=2) + "\n")
    tables = markdown(report)
    args.output.with_suffix(".md").write_text(tables, encoding="utf-8")
    print(tables)


if __name__ == "__main__":
    main()
