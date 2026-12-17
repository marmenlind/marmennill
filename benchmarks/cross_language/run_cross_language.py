#!/usr/bin/env python3
"""Replay matched editor sessions on Linux x86-64. Python standard library only."""
import argparse
import ctypes
import hashlib
import json
import os
import platform
import queue
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

from workload import CORPORA, FEATURES, HERE, NODE, PROJECTS, STEADY, TOOLS, correct, inventory, load
from report import markdown
from lsp import clock
from run_benchmarks import percentile

COMMANDS = {
    "crystal": [HERE.parents[1] / "bin/marmennill", "--stdio"],
    "go": [TOOLS / "gopath/bin/gopls"],
    "rust": [TOOLS / "rust-analyzer"],
    "zig": [TOOLS / "zls"],
    "typescript": [NODE / ".bin/typescript-language-server", "--stdio"],
    "python": [NODE / ".bin/pyright-langserver", "--stdio"],
}
ACTIONS = {
    "crystal": ("src/lavinmq/launcher.cr", 76, 'CSV.parse("a,b")', "CSV"),
    "go": ("plugin/forward/forward.go", 138, 'fmt.Println(state)', "fmt"),
    "rust": ("rumqttd/src/main.rs", 89, "let _ = Duration::from_secs(5);", "Duration"),
    "zig": ("src/main.zig", 344, "_ = DocumentStore;", "DocumentStore"),
    "typescript": ("src/hono-base.ts", 354, "void new HTTPException(400)", "HTTPException"),
    "python": ("aiohttp/web.py", 302, 'Path("example")', "Path"),
}


def offline():
    """Deny IPv4/IPv6 socket creation in this process and all descendants."""
    if sys.platform != "linux" or platform.machine() != "x86_64":
        raise RuntimeError("Requires Linux x86-64")
    import socket
    import struct
    # Classic BPF for seccomp_data.nr and args[0]. Linux x86-64 SYS_socket = 41.
    insns = [(0x20, 0, 0, 0), (0x15, 0, 4, 41), (0x20, 0, 0, 16),
             (0x15, 1, 0, socket.AF_INET), (0x15, 0, 1, socket.AF_INET6),
             (0x06, 0, 0, 0x50001), (0x06, 0, 0, 0x7fff0000)]
    buf = ctypes.create_string_buffer(b"".join(struct.pack("HBBI", *row) for row in insns))
    program = struct.pack("HP", len(insns), ctypes.addressof(buf))
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.prctl(38, 1, 0, 0, 0) or libc.prctl(22, 2, program, 0, 0):
        raise OSError(ctypes.get_errno(), "Cannot enforce offline execution")
    for family in (socket.AF_INET, socket.AF_INET6):
        try:
            socket.socket(family).close()
        except PermissionError:
            continue
        raise RuntimeError("Offline check failed")


def environment(cache):
    # Both processes see the same empty-at-start directories. Only downloaded
    # packages, installed tools and the OS page cache survive between runs.
    env = {k: os.environ[k] for k in ("PATH", "LANG", "LD_LIBRARY_PATH") if k in os.environ}
    paths = [NODE / ".bin", TOOLS / "go/bin", TOOLS / "cargo/bin", TOOLS / "zig", TOOLS / "venv/bin"]
    (cache / "zig").mkdir()
    (cache / "zig/p").symlink_to(TOOLS / "zig-cache/p")
    env.update(PATH=os.pathsep.join(map(str, paths + [env["PATH"]])), HOME=str(cache),
               XDG_CACHE_HOME=str(cache / "cache"), XDG_CONFIG_HOME=str(cache / "config"),
               GOCACHE=str(cache / "go"), GOPATH=str(TOOLS / "gopath"), GOPROXY="off",
               GOTOOLCHAIN="local", GOSUMDB="off", CARGO_NET_OFFLINE="true",
               CARGO_TARGET_DIR=str(cache / "target"), CARGO_HOME=str(TOOLS / "cargo"),
               RUSTUP_HOME=str(TOOLS / "rustup"), ZIG_GLOBAL_CACHE_DIR=str(cache / "zig"),
               MARMENNILL_SNAPSHOT_CACHE="1", MARMENNILL_SNAPSHOT_CACHE_DIR=str(cache / "snapshot"),
               CRYSTAL_CACHE_DIR=str(cache / "crystal"), npm_config_offline="true")
    return env


def members(pid, processes):
    """Include process-group and session members plus descendants that changed groups."""
    found = {pid}
    found.update(p for p, (_, group, session, *_) in processes.items() if pid in (group, session))
    while True:
        new = {p for p, (parent, *_) in processes.items() if parent in found}
        if new <= found:
            return found & processes.keys()
        found.update(new)


def processes():
    table = {}
    for entry in os.scandir("/proc"):
        if not entry.name.isdigit():
            continue
        try:
            with open(entry.path + "/stat", "rb") as f:
                comm, data = f.read().rsplit(b")", 1)
            fields = data.split()
            # ppid, process group, session, resident pages and process name
            table[int(entry.name)] = (*map(int, fields[1:4]), int(fields[21]),
                                      comm.split(b"(", 1)[1].decode(errors="replace"),
                                      int(fields[11]) + int(fields[12]))
        except OSError:
            continue
    return table


def memory(samples):
    return {key: round(max(col) / 1e6, 1) for key, col in zip(
        ("peak_parent_mb", "peak_child_mb", "peak_children_mb", "peak_tree_mb"),
        zip(*[(p, c, children, p + children) for _, p, c, children in samples]))}


class Sampler:
    def __init__(self, pid, start):
        self.pid, self.start = pid, start
        self.done = threading.Event()
        self.samples, self.names = [], set()
        self.worker_cpu, self.last_activity = {}, 0
        self.lock = threading.Lock()
        self.thread = threading.Thread(target=self.sample, daemon=True)
        self.thread.start()

    def sample(self):
        tick = self.start
        while not self.done.is_set():
            self.snapshot()
            tick += .025
            self.done.wait(max(0, tick - clock()))

    def snapshot(self):
        with self.lock:
            page = os.sysconf("SC_PAGE_SIZE")
            ms = round((clock() - self.start) * 1000, 2)
            table = processes()
            children = members(self.pid, table) - {self.pid}
            cpu = {p: table[p][5] for p in children}
            if cpu != self.worker_cpu:
                self.worker_cpu = cpu
                self.last_activity = ms
            self.names.update(table[p][4] for p in children)
            sizes = [table[p][3] * page for p in children]
            parent = table[self.pid][3] * page if self.pid in table else 0
            self.samples.append([ms, parent, max(sizes, default=0), sum(sizes)])
            return dict(parent_mb=round(parent / 1e6, 1),
                        tree_mb=round((parent + sum(sizes)) / 1e6, 1))

    def finish(self, stats):
        self.done.set()
        self.thread.join()
        stats.update(memory(self.samples), workers=sorted(self.names), rss_samples=self.samples)


class Startup:
    """Track paired progress tokens. Never substitute a sleep for a missing event."""
    def __init__(self, language, uris):
        self.language, self.uris = language, set(uris)
        self.active, self.events = {}, []
        self.ready = self.restore = self.last = self.quiescent = None
        self.finished = set()
        self.diagnostics = set()
        self.codes = {}

    def observe(self, method, params, ms):
        if method == "$/progress":
            value, token = params["value"], params["token"]
            kind = value.get("kind")
            if kind == "begin":
                title = self.active[token] = value["title"]
            elif kind == "end" and token in self.active:
                title = self.active.pop(token)
                if title == "Loading build configuration" and value.get("message") != "Success":
                    raise RuntimeError("Zig build configuration failed")
                self.finished.add(title)
                if self.language == "crystal" and str(token).startswith("workspace/compile"):
                    self.ready = self.ready or ms
            else:
                return
            event = [kind, title, str(token), value.get("message", "")[:120]]
        elif method == "experimental/serverStatus":
            self.quiescent = params["quiescent"]
            event = ["quiescent", self.quiescent, params.get("health")]
        elif method == "marmennill/projectStatus":
            state = params["state"]
            if state == "ready":
                self.ready = self.ready or ms
            if state in ("warm_stale", "ready") and not self.restore:
                self.restore = [state, ms]
            event = ["status", state]
        elif method == "textDocument/publishDiagnostics" and params["uri"] in self.uris:
            self.diagnostics.add(params["uri"])
            self.codes[params["uri"].split("/")[-1]] = [
                [diag.get("severity"), diag.get("code")] for diag in params["diagnostics"]]
            event = ["diagnostics", params["uri"].split("/")[-1], len(params["diagnostics"])]
        else:
            return
        self.last = ms
        self.events.append([ms, *event])

    def settled(self, ms, worker_ms=0):
        if self.active or self.last is None:
            return None
        if self.language == "crystal":
            ok = self.ready is not None
        elif self.language == "rust":
            ok = self.quiescent and {"Indexing", "cargo check"} <= self.finished
        elif self.language == "go":
            ok = {"Setting up workspace", "diagnosing initial workspace load", "diagnosing opened files"} <= self.finished
        elif self.language == "zig":
            ok = "Loading build configuration" in self.finished and self.diagnostics == self.uris
        else:
            ok = self.diagnostics == self.uris
        # ZLS can finish loading the build graph while zig build check is
        # still running. Its watch process persists even when idle.
        last = max(self.last, worker_ms) if self.language == "zig" else self.last
        if ok and ms - last >= 750:
            return self.ready or self.last
        return None


class Session:
    def __init__(self, language, root, env, files, log, args):
        self.language, self.args, self.root = language, args, root
        self.inbox = queue.Queue()
        self.serial = 0
        self.files = files
        self.versions = {f: 1 for f in files}
        self.folders = [{"uri": root.as_uri(), "name": root.name}]
        self.startup = Startup(language, [(root / f).as_uri() for f in files])
        self.start = clock()
        self.proc = subprocess.Popen(COMMANDS[language], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     cwd=root, env=env, stderr=log, start_new_session=True)
        self.monitor = Sampler(self.proc.pid, self.start)
        self.reader = threading.Thread(target=self.read, daemon=True)
        self.reader.start()

    def ms(self):
        return round((clock() - self.start) * 1000, 3)

    def read(self):
        stream = self.proc.stdout
        try:
            while True:
                headers = {}
                while line := stream.readline():
                    if not line.strip():
                        break
                    key, _, val = line.partition(b":")
                    headers[key.lower()] = val.strip()
                if not line:
                    break
                data = stream.read(int(headers[b"content-length"]))
                self.inbox.put((self.ms(), json.loads(data)))
        finally:
            self.inbox.put(None)

    def send(self, **fields):
        data = json.dumps(dict(jsonrpc="2.0", **fields), ensure_ascii=False).encode()
        self.proc.stdin.write(f"Content-Length: {len(data)}\r\n\r\n".encode() + data)
        self.proc.stdin.flush()

    def receive(self, seconds):
        try:
            item = self.inbox.get(timeout=max(0, seconds))
        except queue.Empty:
            return None
        if item is None:
            raise ConnectionError(f"Server closed stdout ({self.proc.poll()})")
        ms, msg = item
        method = msg.get("method")
        p = msg.get("params") or {}
        if method and "id" in msg:
            result = None
            if method == "workspace/configuration":
                settings = {"python": {"pythonPath": str(TOOLS / "venv/bin/python")},
                            "gopls": {"verboseWorkDoneProgress": True}}
                result = [settings.get(x.get("section")) for x in p["items"]]
            elif method == "workspace/workspaceFolders":
                result = self.folders
            self.send(id=msg["id"], result=result)
        elif method and self.startup:
            self.startup.observe(method, p, ms)
            if self.args.verbose and self.startup.last == ms:
                print(self.startup.events[-1], file=sys.stderr)
        if self.args.verbose and method in ("window/showMessage", "window/logMessage") and p["type"] <= 2:
            print(p["message"][:400], file=sys.stderr)
        return item

    def requests(self, items, timeout=None):
        pending, replies = {}, [None] * len(items)
        deadline = clock() + (timeout or self.args.timeout)
        for i, (method, p) in enumerate(items):
            self.serial += 1
            pending[self.serial] = i
            self.send(id=self.serial, method=method, params=p)
        while pending:
            item = self.receive(deadline - clock())
            if item is None or clock() > deadline:
                raise TimeoutError(items[0][0])
            _, msg = item
            if "method" not in msg and msg.get("id") in pending:
                replies[pending.pop(msg["id"])] = item
        return replies

    def open(self, stats):
        options = {
            "crystal": {"projectStatus": True},
            "go": {"verboseWorkDoneProgress": True},
            "zig": {"zig_exe_path": str(TOOLS / "zig/zig"), "zig_lib_path": str(TOOLS / "zig/lib")},
            "typescript": {"tsserver": {"path": str(self.root / "node_modules/typescript/lib/tsserver.js")}},
        }
        caps = {
            "window": {"workDoneProgress": True},
            "general": {"positionEncodings": ["utf-16"]},
            "experimental": {"serverStatusNotification": True},
            "workspace": {"configuration": True, "workspaceFolders": True, "applyEdit": True,
                          "workspaceEdit": {"documentChanges": True}},
            "textDocument": {"hover": {"contentFormat": ["markdown", "plaintext"]},
                             "completion": {"completionItem": {"snippetSupport": True,
                                 "resolveSupport": {"properties": ["additionalTextEdits"]}}},
                             "definition": {"linkSupport": True}, "typeDefinition": {"linkSupport": True},
                             "implementation": {}, "callHierarchy": {}, "typeHierarchy": {},
                             "references": {}, "rename": {}, "publishDiagnostics": {"versionSupport": True},
                             "codeAction": {"dataSupport": True, "resolveSupport": {"properties": ["edit"]},
                                            "codeActionLiteralSupport": {"codeActionKind": {
                                 "valueSet": ["quickfix", "refactor", "refactor.extract", "source"]}}}},
        }
        ms, msg = self.requests([("initialize", dict(processId=os.getpid(), rootUri=self.root.as_uri(),
            rootPath=str(self.root), workspaceFolders=self.folders, capabilities=caps,
            initializationOptions=options.get(self.language, {})))])[0]
        if "error" in msg:
            raise RuntimeError(msg["error"])
        caps = msg["result"]["capabilities"]
        self.resolve_completion = caps["completionProvider"].get("resolveProvider", False)
        stats["initialize_ms"] = ms
        stats["providers"] = [k[:-8] for k,v in caps.items() if k.endswith("Provider") and v not in (False, None)]
        stats["code_actions"] = caps.get("codeActionProvider")
        self.send(method="initialized", params={})
        for f, text in self.files.items():
            self.send(method="textDocument/didOpen", params={"textDocument": {
                "languageId": self.language, "version": 1, "uri": (self.root / f).as_uri(), "text": text}})

    def change(self, file, text):
        self.versions[file] += 1
        self.send(method="textDocument/didChange", params={
            "textDocument": {"uri": (self.root / file).as_uri(), "version": self.versions[file]},
            "contentChanges": [{"text": text}]})

    def query(self, probe):
        queries = probe.get("queries", [probe])
        items = [("textDocument/" + p["method"], p["params"]) for p in queries]
        start = self.ms()
        if "edit" in probe:
            self.change(probe["file"], probe["body"])
        replies = self.requests(items)
        if "edit" in probe:
            self.change(probe["file"], self.files[probe["file"]])
        rows = []
        for p, (ms, msg) in zip(queries, replies):
            hit = correct(self.root, self.language, p, msg.get("result"))
            row = dict(method=p["method"], hit=hit, ms=round(ms - start, 3))
            if "error" in msg:
                row["error"] = msg["error"]
            if not hit and p["method"] == "references":
                row["returned"] = [loc["uri"].split(self.root.as_uri() + "/")[-1] + ":" +
                                   str(loc["range"]["start"]["line"] + 1) for loc in msg.get("result") or []]
            if not hit and msg.get("result") is None:
                row["empty"] = True
            if not hit and self.args.verbose:
                print(p["method"], p["symbol"], str(msg)[:550], file=sys.stderr)
            rows.append(row)
        return dict(at_ms=start, hit=all(r["hit"] for r in rows), replies=rows)

    def wait(self, first, stats, warm):
        nav = stats["navigation"] = []
        stats["first_ms"] = None
        deadline = clock() + self.args.timeout
        until = 0
        while clock() < deadline:
            if not stats["first_ms"] and self.ms() >= until:
                row = self.query(first)
                nav.append(row)
                if row["hit"]:
                    stats["first_ms"] = round(row["at_ms"] + row["replies"][0]["ms"], 3)
                until = self.ms() + 100
            ready = self.startup.settled(self.ms(), self.monitor.last_activity)
            if ready and (stats["first_ms"] or nav[-1]["at_ms"] >= ready):
                stats.update(events=self.startup.events, analysis_ms=ready, ready_ms=ready,
                             initial_diagnostics=self.startup.codes)
                if warm and self.startup.restore:
                    stats["restore"], stats["ready_ms"] = self.startup.restore
                self.startup = None
                return
            self.receive(.01)
        raise TimeoutError(f"Waiting for {self.language} readiness: {self.startup.events[-8:]}")

    def import_completion(self, uri, line, end, name):
        # Some providers offer an import only as an extra completion edit.
        _, msg = self.requests([("textDocument/completion", {
            "textDocument": {"uri": uri}, "position": {"line": line, "character": end},
            "context": {"triggerKind": 1}})])[0]
        result = msg.get("result") or []
        items = result["items"] if isinstance(result, dict) else result
        for item in items:
            if re.split(r"[ (:]", item["label"])[0] != name:
                continue
            if not item.get("additionalTextEdits") and self.resolve_completion:
                _, reply = self.requests([("completionItem/resolve", item)])[0]
                item = reply.get("result") or item
            for edit in item.get("additionalTextEdits") or []:
                if name in edit["newText"]:
                    return edit["newText"].strip()[:160]
        return None

    def actions(self):
        # A separate, unscored request for an extract refactor on a statement,
        # then a quick fix at an unimported name. No edit is applied to disk.
        file, line, text, name = ACTIONS[self.language]
        source = self.files[file]
        lines = source.splitlines(keepends=True)
        i = line - 1
        indent = re.match(r"[ \t]*", lines[i])[0]
        uri = (self.root / file).as_uri()

        def offered(start, end, diagnostics):
            selection = {"start": {"line": i, "character": start}, "end": {"line": i, "character": end}}
            _, message = self.requests([("textDocument/codeAction", {
                "textDocument": {"uri": uri}, "range": selection,
                "context": {"diagnostics": diagnostics}})])[0]
            if "error" in message:
                return {"error": message["error"]}
            return [a["title"] for a in message.get("result") or [] if not a.get("disabled")]

        extract = offered(len(indent), len(lines[i].rstrip()), [])
        lines.insert(i, indent + text + "\n")
        start = self.ms()
        self.change(file, "".join(lines))
        try:
            diagnostics = self.line_errors(file, i, start)
            col = lines[i].index(name)
            imports = offered(col, col + len(name), diagnostics[1] if diagnostics else [])
            extra = self.import_completion(uri, i, col + len(name), name)
        finally:
            self.change(file, source)
        return dict(file=file, line=line, statement=lines[i+1].strip(), extract=extract,
                    inserted=text, quickfix=imports, completion_edit=extra)

    def line_errors(self, file, line, start):
        while self.ms() - start < 3000:
            item = self.receive(.05)
            if not item:
                continue
            ms, msg = item
            if msg.get("method") != "textDocument/publishDiagnostics" or ms < start:
                continue
            data = msg["params"]
            if data["uri"] != (self.root / file).as_uri() or data.get("version") not in (None, self.versions[file]):
                continue
            errors = [d for d in data["diagnostics"]
                      if d["range"]["start"]["line"] == line and d.get("severity", 1) == 1]
            if errors and ms - start <= 3000:
                return round(ms - start, 3), errors

    def diagnostic(self, p):
        f = p["file"]
        lines = self.files[f].splitlines(keepends=True)
        i = p["line"] - 1
        old, new = p["diagnostic"]
        if lines[i].count(old) != 1:
            raise ValueError(f"Bad diagnostic anchor in {f}")
        lines[i] = lines[i].replace(old, new)
        start = self.ms()
        self.change(f, "".join(lines))
        try:
            result = self.line_errors(f, i, start)
            if result:
                return dict(ms=result[0], message=result[1][0]["message"][:350])
        finally:
            self.change(f, self.files[f])
        return None

    def close(self, stats):
        try:
            self.requests([("shutdown", None)], 5)
            self.send(method="exit")
            self.proc.stdin.close()
            self.proc.wait(timeout=30)
        except (OSError, subprocess.TimeoutExpired) as exc:
            stats["shutdown_error"] = str(exc)
        finally:
            if self.proc.poll() is None:
                self.proc.kill()
            stats["exit_code"] = self.proc.wait()
            self.reader.join(timeout=1)
            self.monitor.finish(stats)
            try:
                os.killpg(self.proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            self.proc.stdin.close()
            self.proc.stdout.close()


def summarize(rows, probes):
    accuracy = {k: 0 for k in FEATURES}
    samples = {"steady": [], "dirty": []}
    for p, row in zip(probes, rows):
        m = p["method"]
        accuracy[m] += int(row["hit"])
        if m in STEADY or m == "dirty":
            samples["dirty" if m == "dirty" else "steady"].extend(
                r["ms"] for r in row["replies"] if "error" not in r)
    return dict(hits=sum(accuracy.values()), accuracy=accuracy,
                latency_ms={k: dict(n=len(v), p50=percentile(v, .5), p95=percentile(v, .95))
                            for k, v in samples.items()})


def run(language, root, env, probes, files, warm, args):
    print(language, "warm" if warm else "cold", file=sys.stderr, flush=True)
    stats = {}
    with tempfile.TemporaryFile() as log:
        client = Session(language, root, env, files, log, args)
        try:
            client.open(stats)
            client.wait(probes[0], stats, warm)
            if warm:
                stats["diagnostic"] = client.diagnostic(next(p for p in probes if "diagnostic" in p))
                stats["actions"] = client.actions()
            else:
                rows = stats["probes"] = [client.query(p) for p in probes]
                stats.update(client.monitor.snapshot())
                stats.update(summarize(rows, probes))
        finally:
            client.close(stats)
            if args.verbose or stats["exit_code"]:
                log.seek(max(0, log.tell() - 1500))
                print(log.read().decode(errors="replace"), file=sys.stderr)
    print(language, stats.get("hits"), stats.get("first_ms"), stats.get("ready_ms"),
          stats.get("diagnostic"), stats.get("exit_code"), file=sys.stderr)
    return stats


def compare(language, args):
    repo, _, _, server = PROJECTS[language]
    data = dict(server=server, probe_sha256=digest(HERE / "probes" / f"{language}.json"), **inventory(language))
    with tempfile.TemporaryDirectory() as tmp:
        cache = Path(tmp)
        env = environment(cache)
        root = CORPORA / repo
        if language == "zig":
            root = shutil.copytree(root, cache / repo, ignore=shutil.ignore_patterns(".zig-cache", "zig-out"))
        probes, files = load(root, language)
        data["cold"] = run(language, root, env, probes, files, False, args)
        data["warm"] = run(language, root, env, probes, files, True, args)
    return data


def digest(file):
    return hashlib.sha256(file.read_bytes()).hexdigest()


def metadata(languages):
    with tempfile.TemporaryDirectory() as tmp:
        env = environment(Path(tmp))

        def version(*command):
            return subprocess.check_output(command, cwd=TOOLS, env=env, text=True).strip()

        commands = {"crystal": ("crystal", "--version"), "shards": ("shards", "--version"),
                    "go": ("go", "version"), "rustc": ("rustc", "-V"), "cargo": ("cargo", "-V"),
                    "zig": ("zig", "version"), "node": ("node", "-v"), "npm": ("npm", "-v"),
                    "pnpm": (TOOLS / "pnpm/node_modules/.bin/pnpm", "--version"),
                    "typescript": (CORPORA / "hono/node_modules/.bin/tsc", "--version")}
        versions = {k: version(*cmd) for k, cmd in commands.items()}
        versions["python"] = platform.python_version()
        hashes = {}
        sizes = {}
        for lang in languages:
            binary = COMMANDS[lang][0]
            name = PROJECTS[lang][3]
            versions[name] = version("pyright" if lang == "python" else binary,
                                     "version" if lang == "go" else "--version")
            hashes[name] = digest(binary)
            if lang in ("python", "typescript"):
                folders = [NODE / name]
                if lang == "typescript":
                    folders.append(CORPORA / "hono/node_modules/typescript")
                sizes[name] = sum(f.stat().st_size for folder in folders for f in folder.rglob("*") if f.is_file())
            else:
                sizes[name] = binary.stat().st_size
        extra = {"node": NODE / ".bin/node", "tsserver": CORPORA / "hono/node_modules/typescript/lib/_tsserver.js",
                 "pyright-internal": NODE / "pyright/dist/pyright-internal.js"}
        for k, f in extra.items():
            hashes[k] = digest(f)
        sizes["node"] = extra["node"].stat().st_size
    cpu = next(s.split(":", 1)[1].strip() for s in Path("/proc/cpuinfo").read_text().splitlines()
               if s.startswith("model name"))
    return dict(date=time.strftime("%Y-%m-%d", time.gmtime()), kernel=platform.release(),
                distribution=platform.freedesktop_os_release()["PRETTY_NAME"], machine=platform.machine(),
                cpu=cpu, cpu_max=Path("/sys/fs/cgroup/cpu.max").read_text().strip(),
                memory_max=Path("/sys/fs/cgroup/memory.max").read_text().strip(),
                versions=versions, sha256=hashes, bytes=sizes,
                rss_columns=["elapsed_ms", "parent_bytes", "largest_child_bytes", "sum_children_bytes"],
                interval_ms=25, settle_ms=750, retry_ms=100, diagnostic_deadline_ms=3000,
                nsq=inventory("go", "nsq"), projects={})


def write_report(output, report):
    output.parent.mkdir(exist_ok=True, parents=True)
    # One row per sample keeps long traces readable in a text diff.
    text = json.dumps(report, indent=2, ensure_ascii=False)
    text = re.sub(r"\[\s+(\d+\.\d+),\s+(\d+),\s+(\d+),\s+(\d+)\s+\]", r"[\1, \2, \3, \4]", text)
    output.write_text(text + "\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--language", action="append", choices=PROJECTS)
    parser.add_argument("--output", type=Path, default=HERE / "results/latest.json")
    parser.add_argument("--timeout", type=float, default=180)
    parser.add_argument("--verbose", action="store_true")
    args = parser.parse_args()
    if args.timeout <= 0 or args.output.suffix != ".json":
        parser.error("Use a positive timeout and a .json output filename")
    offline()
    report = metadata(args.language or PROJECTS)
    for lang in args.language or PROJECTS:
        report["projects"][lang] = compare(lang, args)
        write_report(args.output, report)
    print(markdown(report))


if __name__ == "__main__":
    main()
