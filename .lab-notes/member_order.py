import argparse
import shutil
import sys
import tempfile
import threading
import time
from pathlib import Path

sys.path.insert(0, "/harness")
from bench import LSPClient, extract_completion_labels, load_oracle_records, to_lsp_pos


class PhaseClient(LSPClient):
    phase = "before declarations"

    def _dispatch_incoming(self, message):
        if message.get("method") == "$/progress":
            params = message["params"]
            if str(params["token"]).startswith("workspace/compile/"):
                kind = params["value"]["kind"]
                if kind == "begin":
                    self.phase = "declarations"
                elif kind == "end":
                    self.phase = "published"
                    self.published.set()
        super()._dispatch_incoming(message)


def macro_control(root, directory, call):
    scratch = Path(directory) / "lavinmq"
    shutil.copytree(root, scratch, symlinks=True)
    entry = scratch / "src/lavinmq.cr"
    with entry.open("a") as source:
        source.write("""
macro visit_member_tree(receiver)
  {{ receiver }}.each_entry("probe") { |s, q, f| nil }
end

def visit_second_tree
  other = LavinMQ::MQTT::SubscriptionTree(String).new
""")
        source.write("  visit_member_tree(other)\n" if call else "  nil\n")
        source.write("end\nvisit_second_tree\n")
    tree = scratch / "src/lavinmq/mqtt/subscription_tree.cr"
    lines = tree.read_text().splitlines(keepends=True)
    row = 156
    assert "yield s, q, f" in lines[row]
    lines[row] = lines[row].replace("yield s, q, f", "yield s, q, f; s.to_s")
    tree.write_text("".join(lines))
    return scratch, lines[row].index("s.to_s") + 3


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("suite", choices=["lavinmq", "synthetic"])
    parser.add_argument("--root", type=Path)
    parser.add_argument("--binary", default=str(Path(__file__).resolve().parents[1] / "bin/marmennill"))
    parser.add_argument("--macro-control", choices=["unused", "called"])
    args = parser.parse_args()
    root = args.root or Path("/corpora-dev") / args.suite
    if args.macro_control and args.suite != "lavinmq":
        parser.error("--macro-control uses the LavinMQ project")
    with tempfile.TemporaryDirectory() as directory:
        col = None
        if args.macro_control:
            root, col = macro_control(root, directory, args.macro_control == "called")
        measure(args, root, col)


def measure(args, root, completion_column):
    if args.suite == "lavinmq":
        oracle = "lavinmq-dev-sample.jsonl"
        target = ("src/lavinmq/mqtt/subscription_tree.cr", 157, 46)
    else:
        oracle = "synthetic.jsonl"
        target = ("src/models.cr", 47, 18)
    records = load_oracle_records([Path("/corpora-dev/ground-truth") / oracle], 200)
    start = time.monotonic()
    client = PhaseClient(args.binary, root)
    client.published = threading.Event()

    def request(kind, location):
        filename, line, col = location
        params = {
            "textDocument": {"uri": client.ensure_open(root / filename)},
            "position": to_lsp_pos(line, col),
        }
        result, latency, timed_out, error = client.request("textDocument/" + kind, params, timeout=10)
        if timed_out or error:
            raise RuntimeError((kind, location, error))
        return result, latency

    def hover(label, location):
        phase = client.phase
        elapsed = time.monotonic() - start
        result, ms = request("hover", location)
        value = result["contents"]["value"].splitlines()[1] if result else None
        print(f"{label} at {elapsed:.3f}s, {phase}, {value}, {ms:.2f} ms, peak {client.peak_rss_mb:.2f} MiB", flush=True)
        return value

    try:
        _, error = client.initialize(30)
        if error:
            raise RuntimeError(error)
        for record in records:
            kind = record["kind"]
            if kind not in ("definition", "hover"):
                raise RuntimeError(f"Unexpected {kind} before scored cursor")
            location = record["file"], record["line"], record["col"]
            if kind == "hover" and location == target:
                break
            request(kind, location)
        else:
            raise RuntimeError("Scored cursor missing")
        first = hover("first", target)
        repeated = hover("repeat", target)
        if args.suite == "lavinmq":
            assert hover("control", (*target[:2], 49)) == "q : UInt8"
        if args.macro_control:
            expected = {"LavinMQ::MQTT::Subscriber"}
            if args.macro_control == "called":
                expected.add("String")
            assert first == repeated and first.startswith("s : ") and set(first[4:].split(" | ")) == expected
        if completion_column:
            for label in ("first completion", "repeat completion"):
                phase = client.phase
                result, ms = request("completion", (*target[:2], completion_column))
                labels = extract_completion_labels(result)
                observed = {name for name in ("deliver", "upcase") if name in labels}
                print(f"{label}, {phase}, {sorted(observed)}, {ms:.2f} ms", flush=True)
                expected = {"deliver", "upcase"} if args.macro_control == "called" else {"deliver"}
                assert observed == expected
        if not client.published.wait(60):
            raise RuntimeError("Full publication timed out")
        hover("published", target)
        if args.macro_control:
            entry = root / "src/lavinmq.cr"
            changed = entry.read_text().replace("SubscriptionTree(String).new", "SubscriptionTree(Int32).new")
            client.ensure_open(entry)
            client.change_doc(entry, changed)
            edited = hover("unsaved caller", target)
            expected = {"LavinMQ::MQTT::Subscriber", "Int32"} if args.macro_control == "called" else {"LavinMQ::MQTT::Subscriber"}
            assert edited and edited.startswith("s : ") and set(edited[4:].split(" | ")) == expected
    finally:
        client.proc.terminate()
        client.proc.wait()


if __name__ == "__main__":
    main()
