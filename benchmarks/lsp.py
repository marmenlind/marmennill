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
    def __init__(self, binary, root, env, stderr):
        self.lock = threading.Lock()
        self.inbox = queue.Queue()
        self.serial = 0
        self.begin = self.end = self.restore = None
        self.state = self.token = self.end_message = None
        self.started = clock()
        self.proc = subprocess.Popen([binary], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=stderr, cwd=root, env=env, start_new_session=True)
        self.monitor = Monitor(self.proc.pid)
        self.reader = threading.Thread(target=self.read, daemon=True)
        self.reader.start()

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
                    kind = params["value"].get("kind")
                    if kind == "begin" and str(params["token"]).startswith(("workspace/compile", "microlite/indexing")) and not self.end:
                        if self.begin is None:
                            self.begin = now
                        self.token = params["token"]
                    if kind == "end" and self.begin and params["token"] == self.token and not self.end:
                        message = params["value"].get("message")
                        self.end_message = message
                        if message not in ("Superseded.", "Cancelled."):
                            self.end = now
                elif method == "marmennill/projectStatus":
                    if params["state"] in ("ready", "warm_stale") and not self.restore and not self.begin:
                        self.state = params["state"]
                        self.restore = now
        except (OSError, KeyError, ValueError, TypeError) as exc:
            self.inbox.put(ConnectionError(f"Invalid stream: {exc}"))
        finally:
            self.inbox.put(ConnectionError("Server closed stdout"))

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

    def initialize(self, root, timeout):
        capabilities = {
            "window": {"workDoneProgress": True},
            "general": {"positionEncodings": ["utf-16"]},
            "textDocument": {"hover": {"contentFormat": ["markdown", "plaintext"]},
                             "completion": {"completionItem": {"snippetSupport": True}},
                             "definition": {}, "typeDefinition": {}, "rename": {},
                             "references": {}, "inlayHint": {}},
        }
        message, _, _ = self.request("initialize", {
            "processId": os.getpid(), "rootUri": root.as_uri(), "rootPath": str(root),
            "workspaceFolders": [{"uri": root.as_uri(), "name": root.name}],
            "capabilities": capabilities, "initializationOptions": {"projectStatus": True},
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
            # stdout can close just before the exit status becomes available.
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
