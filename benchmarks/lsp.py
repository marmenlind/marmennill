"""Small synchronous stdio client. Keep reading progress while a request is pending."""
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


def rss(pid):
    try:
        for line in (PROC / str(pid) / "status").read_text().splitlines():
            if line.startswith("VmRSS:"):
                return round(int(line.split()[1]) * 1024 / 1e6, 1)
    except OSError:
        pass
    return None


def worker(pid):
    try:
        return b"--analyze" in (PROC / str(pid) / "cmdline").read_bytes().split(b"\0")
    except OSError:
        return False


class Monitor:
    def __init__(self, pid):
        self.pid = pid
        self.workers = set()
        self.peak = None
        self.done = threading.Event()
        self.thread = threading.Thread(target=self.sample, daemon=True)
        self.thread.start()

    def sample(self):
        while not self.done.wait(0.02):
            # A worker may have its own process group and be launched by any thread.
            for children in (PROC / str(self.pid) / "task").glob("*/children"):
                try:
                    pids = children.read_text().split()
                except OSError:
                    continue
                for pid in map(int, pids):
                    if worker(pid):
                        self.workers.add(pid)
                        size = rss(pid)
                        if size:
                            self.peak = max(self.peak or 0, size)

    def finish(self):
        self.done.set()
        self.thread.join()
        survivors = [pid for pid in self.workers if worker(pid)]
        for pid in survivors:
            try:
                os.kill(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
        return len(survivors) if (PROC / "self/task").is_dir() else None


class Client:
    def __init__(self, binary, root, env, stderr):
        self.lock = threading.Lock()
        self.inbox = queue.Queue()
        self.serial = 0
        self.begin = self.end = self.restore = None
        self.state = self.token = None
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
                    if kind == "begin" and self.begin is None and str(params["token"]).startswith("workspace/compile"):
                        self.token = params["token"]
                        self.begin = now
                    if kind == "end" and self.begin and params["token"] == self.token and not self.end:
                        self.end = now
                elif method == "marmennill/projectStatus":
                    if params["state"] in ("ready", "warm_stale") and not self.restore and not self.begin:
                        self.state = params["state"]
                        self.restore = now
        except (OSError, KeyError, ValueError, TypeError) as exc:
            self.inbox.put(ConnectionError(f"Invalid stream: {exc}"))
        finally:
            self.inbox.put(ConnectionError("Server closed stdout"))

    def request(self, method, params, timeout):
        self.serial += 1
        start = clock()
        self.send(id=self.serial, method=method, params=params)
        while True:
            try:
                reply = self.inbox.get(timeout=max(0, start + timeout - clock()))
            except queue.Empty:
                raise TimeoutError(method) from None
            if isinstance(reply, Exception):
                raise reply
            now, message = reply
            if message.get("id") == self.serial:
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
                    stats["timeouts"] += 1
                    stats["shutdown_timeout"] = True
                self.send(method="exit")
                self.proc.stdin.close()
                self.proc.wait(timeout=5)
        except (TimeoutError, subprocess.TimeoutExpired):
            stats["timeouts"] += 1
        except OSError:
            pass
        finally:
            if self.proc.poll() is None:
                self.proc.kill()
            self.proc.wait()
            self.reader.join(timeout=1)
            stats["exit_code"] = self.proc.returncode
            stats["orphans"] = self.monitor.finish()
            stats["worker_mb"] = self.monitor.peak
            if os.name == "posix":
                try:
                    os.killpg(self.proc.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            self.proc.stdin.close()
            self.proc.stdout.close()
