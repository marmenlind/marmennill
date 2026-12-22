"""Stdio client with timestamped responses and Linux process-tree sampling. Keep reading progress while a request is pending."""
import json
import os
import queue
import signal
import subprocess
import threading
import time
from pathlib import Path

clock = time.perf_counter
PROC = Path("/proc")
STARTUP_PROGRESS_PREFIXES = ("workspace/compile", "microlite/indexing")
CLEAR_LS_BACKGROUND_TITLES = ("Warming up workspace",)
CLEAR_LS_PROGRESS_TITLES = ("Indexing workspace", "Checking project", "Exporting stdlib facts")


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
            table[int(entry.name)] = (*map(int, fields[1:4]), int(fields[21]),
                                      comm.split(b"(", 1)[1].decode(errors="replace"),
                                      int(fields[11]) + int(fields[12]))
        except OSError:
            continue
    return table


class Monitor:
    def __init__(self, pid):
        self.pid = pid
        self.children = set()
        self.peak = 0
        self.count = 0
        self.lock = threading.Lock()
        self.done = threading.Event()
        self.thread = threading.Thread(target=self.sample, daemon=True)
        self.thread.start()

    def sample(self):
        tick = clock()
        while not self.done.is_set():
            self.snapshot()
            tick += .025
            self.done.wait(max(0, tick - clock()))

    def snapshot(self):
        if not PROC.is_dir():
            return None
        table = processes()
        group = members(self.pid, table)
        page = os.sysconf("SC_PAGE_SIZE")
        with self.lock:
            self.children.update(table[p][4] for p in group if p != self.pid)
            self.peak = max(self.peak, sum(table[p][3] for p in group) * page)
            self.count += 1
        if self.pid in group:
            return round(table[self.pid][3] * page / 1e6, 1)

    def kill_tree(self):
        targets = members(self.pid, processes()) if PROC.is_dir() else {self.pid}
        for pid in targets:
            try:
                os.kill(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
        return len(targets)

    def finish(self, stats):
        self.done.set()
        self.thread.join()
        stats.update(orphans=self.kill_tree(), peak_tree_mb=round(self.peak / 1e6, 1) if self.peak else None,
                     rss_samples=self.count, children=sorted(self.children))


class Client:
    def __init__(self, binary, root, env, stderr, extra_args=()):
        self.lock = threading.Lock()
        self.state_lock = threading.Lock()
        self.inbox = queue.Queue()
        self.serial = 0
        self.begin = self.end = self.restore = self.last_progress_end = None
        self.state = self.token = self.end_message = None
        self.active_progress = {}
        self.progress_log = []
        self.diagnostics_log = []
        self.latest_diagnostics = {}
        self.started = clock()
        self.proc = subprocess.Popen([binary, *extra_args], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=stderr, cwd=root, env=env, start_new_session=True)
        self.monitor = Monitor(self.proc.pid)
        self.reader = threading.Thread(target=self.read, daemon=True)
        self.reader.start()

    def active_children(self):
        if not PROC.is_dir():
            return []
        table = processes()
        return [table[p][4] for p in members(self.proc.pid, table) if p != self.proc.pid]

    def send(self, **fields):
        data = json.dumps({"jsonrpc": "2.0", **fields}, ensure_ascii=False).encode()
        with self.lock:
            self.proc.stdin.write(f"Content-Length: {len(data)}\r\n\r\n".encode() + data)
            self.proc.stdin.flush()

    def read(self):
        stream = self.proc.stdout
        try:
            while True:
                headers = {}
                while True:
                    line = stream.readline()
                    if not line:
                        return
                    if not line.strip():
                        break
                    key, _, value = line.partition(b":")
                    headers[key.lower()] = value.strip()
                message = json.loads(stream.read(int(headers[b"content-length"])))
                now = clock()
                if "method" not in message:
                    self.inbox.put((now, message))
                    continue
                method = message["method"]
                params = message.get("params") or {}
                if "id" in message:
                    result = None
                    if method == "workspace/configuration":
                        result = [None] * len(params["items"])
                    self.send(id=message["id"], result=result)
                elif method == "$/progress":
                    value = params.get("value") or {}
                    kind = value.get("kind")
                    tok = params.get("token")
                    title = value.get("title") or ""
                    msg_text = value.get("message")
                    with self.state_lock:
                        if kind == "begin":
                            self.active_progress[tok] = title
                        elif kind == "end":
                            ended_title = self.active_progress.pop(tok, "")
                            if not title:
                                title = ended_title
                            if msg_text not in ("Superseded.", "Cancelled.") and title not in CLEAR_LS_BACKGROUND_TITLES:
                                self.last_progress_end = now
                        self.progress_log.append((now, tok, kind, title, msg_text))
                        if kind == "begin" and (str(tok).startswith(STARTUP_PROGRESS_PREFIXES) or title in CLEAR_LS_PROGRESS_TITLES) and not self.end:
                            if self.begin is None:
                                self.begin = now
                            if str(tok).startswith(STARTUP_PROGRESS_PREFIXES):
                                self.token = tok
                        if kind == "end" and self.begin and self.token is not None and tok == self.token and not self.end:
                            self.end_message = msg_text
                            if msg_text not in ("Superseded.", "Cancelled."):
                                self.end = now
                        if kind == "end" and title == "Indexing workspace" and not self.restore:
                            self.restore = now
                            self.state = "indexed"
                elif method == "marmennill/projectStatus":
                    with self.state_lock:
                        load_status = (params.get("cacheLoad") or {}).get("status")
                        if not self.restore:
                            if params.get("state") in ("ready", "warm_stale") and not self.begin:
                                self.state = params["state"]
                                self.restore = now
                            elif load_status in ("exact", "warm_stale"):
                                self.state = "ready" if load_status == "exact" else "warm_stale"
                                self.restore = now
                elif method == "textDocument/publishDiagnostics":
                    uri = params.get("uri", "")
                    version = params.get("version")
                    diags = params.get("diagnostics") or []
                    with self.state_lock:
                        self.latest_diagnostics[uri] = (now, version, diags)
                        self.diagnostics_log.append((now, uri, version, diags))
        except (OSError, KeyError, ValueError, TypeError) as exc:
            self.inbox.put(ConnectionError(f"Invalid stream: {exc}"))
        finally:
            self.inbox.put(ConnectionError("Server closed stdout"))

    def diagnostics_for(self, uri):
        with self.state_lock:
            entry = self.latest_diagnostics.get(uri)
            return list(entry[2]) if entry else []

    def wait_diagnostic(self, uri, line, *, since, want_error, timeout, version=None):
        deadline = clock() + timeout
        while clock() < deadline:
            with self.state_lock:
                for ts, d_uri, d_ver, diags in reversed(self.diagnostics_log):
                    if ts < since or d_uri != uri:
                        continue
                    if version is not None and d_ver is not None and d_ver < version:
                        continue
                    errs = [d for d in diags if d.get("severity", 1) == 1
                            and (line is None or d["range"]["start"]["line"] <= line <= d["range"]["end"]["line"])]
                    if want_error and errs:
                        return round((ts - since) * 1000, 2), errs
                    if not want_error and not errs:
                        return round((ts - since) * 1000, 2), []
                    break
            if self.proc.poll() is not None:
                return None, []
            time.sleep(0.02)
        return None, []

    def wait_progress_since(self, since, *, detect_timeout=1.5, finish_timeout=45.0, watch_children=False):
        detect_deadline = clock() + detect_timeout
        started_tokens = set()
        saw_child = False
        while clock() < detect_deadline:
            with self.state_lock:
                for ts, tok, kind, title, _ in self.progress_log:
                    if ts >= since and kind == "begin" and title not in CLEAR_LS_BACKGROUND_TITLES:
                        started_tokens.add(tok)
            if watch_children and self.active_children():
                saw_child = True
            if started_tokens or saw_child:
                break
            if self.proc.poll() is not None:
                return False, None
            time.sleep(0.02)
        if not started_tokens and not saw_child:
            return False, None
        finish_deadline = clock() + finish_timeout
        while clock() < finish_deadline:
            with self.state_lock:
                for ts, tok, kind, title, _ in self.progress_log:
                    if ts >= since and kind == "begin" and title not in CLEAR_LS_BACKGROUND_TITLES:
                        started_tokens.add(tok)
                still_active = any(t in self.active_progress for t in started_tokens)
                last_ok = None
                for ts, tok, kind, _, msg_text in self.progress_log:
                    if ts >= since and tok in started_tokens and kind == "end" and msg_text not in ("Superseded.", "Cancelled."):
                        last_ok = ts
            children_busy = bool(watch_children and self.active_children())
            if not still_active and not children_busy:
                if saw_child and not started_tokens:
                    return True, round((clock() - since) * 1000, 2)
                if last_ok is not None:
                    done_t = max(last_ok, clock()) if saw_child else last_ok
                    return True, round((done_t - since) * 1000, 2)
            if self.proc.poll() is not None:
                return True, None
            time.sleep(0.02)
        return True, None

    def submit(self, method, params):
        self.serial += 1
        start = clock()
        self.send(id=self.serial, method=method, params=params)
        return self.serial, start

    def receive(self, deadline):
        try:
            reply = self.inbox.get(timeout=max(0, deadline - clock()))
        except queue.Empty:
            raise TimeoutError("response") from None
        if isinstance(reply, Exception):
            raise reply
        return reply

    def request(self, method, params, timeout):
        serial, start = self.submit(method, params)
        while True:
            try:
                now, message = self.receive(start + timeout)
            except TimeoutError:
                raise TimeoutError(method) from None
            if message.get("id") == serial:
                return message, now, (now - start) * 1000

    def initialize(self, root, timeout, init_options=None, *, pull_diagnostics=False):
        capabilities = {
            "window": {"workDoneProgress": True},
            "general": {"positionEncodings": ["utf-16"]},
            "workspace": {"symbol": {}, "executeCommand": {}},
            "textDocument": {
                "synchronization": {"didSave": True},
                "hover": {"contentFormat": ["markdown", "plaintext"]},
                "completion": {"completionItem": {"snippetSupport": True}},
                "definition": {"linkSupport": True},
                "declaration": {"linkSupport": True},
                "typeDefinition": {"linkSupport": True},
                "implementation": {"linkSupport": True},
                "references": {},
                "rename": {"prepareSupport": True},
                "inlayHint": {},
                "signatureHelp": {"signatureInformation": {"parameterInformation": {"labelOffsetSupport": True},
                                                           "activeParameterSupport": True}},
                "documentSymbol": {"hierarchicalDocumentSymbolSupport": True},
                "documentHighlight": {},
                "documentLink": {},
                "semanticTokens": {"requests": {"full": True},
                                   "tokenTypes": ["namespace", "type", "class", "enum", "interface", "struct",
                                                  "typeParameter", "parameter", "variable", "property", "enumMember",
                                                  "event", "function", "method", "macro", "keyword", "modifier",
                                                  "comment", "string", "number", "regexp", "operator"],
                                   "tokenModifiers": ["declaration", "definition", "readonly", "static", "deprecated",
                                                      "abstract", "async", "modification", "documentation", "defaultLibrary"],
                                   "formats": ["relative"]},
                "foldingRange": {},
                "selectionRange": {},
                "formatting": {},
                "rangeFormatting": {},
                "onTypeFormatting": {},
                "codeAction": {"dataSupport": True, "resolveSupport": {"properties": ["edit"]},
                               "codeActionLiteralSupport": {"codeActionKind": {
                                   "valueSet": ["quickfix", "refactor", "refactor.extract", "source"]}}},
                "codeLens": {},
                "callHierarchy": {},
                "typeHierarchy": {},
                "publishDiagnostics": {"versionSupport": True},
            },
        }
        if pull_diagnostics:
            capabilities["textDocument"]["diagnostic"] = {}
            capabilities["workspace"]["diagnostics"] = {"refreshSupport": True}
        opts = {"projectStatus": True}
        if init_options:
            opts.update(init_options)
        message, _, _ = self.request("initialize", {
            "processId": os.getpid(), "rootUri": root.as_uri(), "rootPath": str(root),
            "workspaceFolders": [{"uri": root.as_uri(), "name": root.name}],
            "capabilities": capabilities, "initializationOptions": opts,
        }, timeout)
        result = message.get("result")
        if not isinstance(result, dict) or not isinstance(result.get("capabilities"), dict):
            raise ConnectionError("initialize rejected")
        self.send(method="initialized", params={})
        return result["capabilities"]

    def close(self, stats):
        try:
            if self.proc.poll() is None:
                try:
                    self.request("shutdown", None, 5)
                except TimeoutError:
                    stats["shutdown_timeout"] = True
                self.send(method="exit")
                self.proc.stdin.close()
                self.proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            stats["shutdown_timeout"] = True
        except OSError:
            try:
                self.proc.wait(timeout=1)
            except subprocess.TimeoutExpired:
                pass
        finally:
            if self.proc.poll() is None:
                self.monitor.kill_tree()
                stats["forced_exit"] = True
            self.proc.wait()
            self.monitor.finish(stats)
            self.reader.join(timeout=1)
            stats["exit_code"] = self.proc.returncode
            try:
                self.proc.stdin.close()
            except BrokenPipeError:
                pass
            self.proc.stdout.close()
