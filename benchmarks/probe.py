"""One-based source anchors in the fixture, UTF-16 positions on the wire."""
import functools
import json
import os
import subprocess
import re
from pathlib import Path
from urllib.parse import urlsplit
from urllib.request import url2pathname

HERE = Path(__file__).resolve().parent
SUITE_VERSION = "v1"


def edited(source, edit):
    lines = source.splitlines(keepends=True)
    index = edit["before"] - 1
    indent = re.match(r"[ \t]*", lines[index])[0]
    lines.insert(index, "".join(indent + line + "\n" for line in edit["text"].splitlines()))
    return "".join(lines)


def position(source, line, symbol, occurrence=None):
    body = source.splitlines()[line - 1]
    matches = list(re.finditer(r"(?<![\w@])" + re.escape(symbol) + r"(?!\w)", body))
    if occurrence is None and len(matches) != 1:
        raise ValueError(f"Expected one {symbol!r} on line {line}: {body}")
    if occurrence is not None and not 1 <= occurrence <= len(matches):
        raise ValueError(f"No occurrence {occurrence} of {symbol!r} on line {line}")
    prefix = body[:matches[(occurrence or 1) - 1].start()]
    return {"line": line - 1, "character": len(prefix.encode("utf-16-le")) // 2}


def coordinate(source, line, column, symbol):
    body = source.splitlines()[line - 1]
    if column < 1 or not body.startswith(symbol, column - 1):
        raise ValueError(f"Stale token {symbol!r} at {line}:{column}")
    return {"line": line - 1, "character": len(body[:column-1].encode("utf-16-le")) // 2}


def fixture(project):
    return HERE / "probes" / (project.replace("-", "_") + ".json")


def read_suite(path):
    data = json.loads(path.read_text())
    if isinstance(data, list):
        return {"probes": data}
    if not isinstance(data, dict) or data.get("suite_version") != SUITE_VERSION:
        raise ValueError(f"{path}: expected suite_version {SUITE_VERSION}")
    probes = data.get("probes")
    if not isinstance(probes, list) or data.get("probe_count") != len(probes):
        raise ValueError(f"{path}: probe_count must match the probes array")
    if type(data.get("seed")) is not int:
        raise ValueError(f"{path}: expected an integer seed")
    for key in ("project", "repo", "repo_commit", "crystal_version", "crystal_commit"):
        if not isinstance(data.get(key), str) or not data[key]:
            raise ValueError(f"{path}: missing {key}")
    return data


def load(root, project, fixture_path=None):
    path = fixture_path or fixture(project)
    data = read_suite(path)
    if data.get("project", project) != project:
        raise ValueError(f"{path}: expected project {project}")
    probes = data["probes"]
    files = {f: (root / f).read_text() for f in sorted({p["file"] for p in probes})}
    for p in probes:
        source = files[p["file"]]
        if "edit" in p:
            source = edited(source, p["edit"])
        p["pos"] = coordinate(source, p["line"], p["column"], p["symbol"])
        if p["method"] in ("references", "rename"):
            p["sites"] = []
            for f, line, column in p["expect"]:
                text = files[f] if f in files else (root / f).read_text()
                pos = coordinate(text, line, column, p["symbol"])
                p["sites"].append((root / f, pos["line"], pos["character"]))
    return probes, files


def replacement(name):
    return ("Renamed" if name[0].isupper() else "renamed_") + name


@functools.lru_cache(maxsize=1)
def stdlib():
    paths = subprocess.check_output(["crystal", "env", "CRYSTAL_PATH"], text=True).strip()
    return next(Path(p).resolve() for p in paths.split(os.pathsep) if (Path(p) / "prelude.cr").is_file())


def params(root, p):
    pos = p["pos"]
    args = {"textDocument": {"uri": (root / p["file"]).as_uri()}}
    if p["method"] == "inlayHint":
        args["range"] = {"start": {"line": pos["line"], "character": 0},
                         "end": {"line": pos["line"] + 1, "character": 0}}
    else:
        args["position"] = pos
    if p["method"] == "completion":
        args["context"] = {"triggerKind": 2, "triggerCharacter": "."}
    if p["method"] == "references":
        args["context"] = {"includeDeclaration": True}
    if p["method"] == "rename":
        args["newName"] = replacement(p["symbol"])
    return args


def path(uri):
    parts = urlsplit(uri)
    if parts.scheme != "file":
        raise ValueError("Expected a file URI")
    return Path(url2pathname(parts.path)).resolve()


def label(item):
    value = item.get("label", "")
    return value if isinstance(value, str) else "".join(part["value"] for part in value)


def type_key(text):
    # Ignore virtual dispatch markers, normalize tuple shorthand, nilables,
    # and Crystal 1.22 stdlib type aliases. Keep partial unknowns (~T) strict.
    text = re.sub(r"(?<=[\w)])\+", "", text)
    while True:
        updated = re.sub(r"\{(?=[^{}]*\S)([^{}:]*(?:::[^{}:]*)*)\}", r"Tuple(\1)", text)
        if updated == text:
            break
        text = updated
    text = re.sub(r"(?<=[\w)])\?", " | Nil", text)
    if text.startswith("(") and text.endswith(")") and " | " in text:
        text = text[1:-1]
    text = re.sub(r"(?<![\w:])(?:::)?Mutex\b", "Sync::Mutex", text)
    text = re.sub(r"(?<![\w:])(?:::)?HTTP::Params\b", "URI::Params", text)
    return text


TYPE_PATH = r"[A-Z]\w*(?:::[A-Z]\w*)*"


def add_declared(declared, namespace, name):
    current = "" if name.startswith("::") else namespace
    for segment in name.removeprefix("::").split("::"):
        current = f"{current}::{segment}" if current else segment
        declared.add(current)
    return current


BLOCK_TOKEN = re.compile(
    r"(?<![\w.:@])(?P<end>end)\b(?!:)|(?:^|\s)do\b(?!:)"
    r"|(?:^|(?:=|\|\||&&|\(|,)\s*|^(?P<transfer>return|break|next|yield)\s+)"
    r"(?P<keyword>if|unless|case|select|begin|while|until)\b(?!:)"
)


def _analyze_scope(source, pos):
    lines = source.splitlines()
    stack = []
    namespace = ""
    probe_namespace = None
    probe_vars = set()
    declared = set()
    type_params = {}
    heredocs = []
    paren_depth = 0

    def active_vars():
        result = set()
        scope = namespace
        while scope:
            result.update(type_params.get(scope, ()))
            scope = scope.rpartition("::")[0]
        for _, params in stack:
            result.update(params)
        return result

    def guard_clause(token, clean):
        if not token["transfer"] or token["keyword"] not in ("if", "unless"):
            return False
        if ";" in clean or re.search(r"\bthen\b", clean):
            return False
        for i in range(row + 1, len(lines)):
            following = lines[i]
            if following.strip() and not following.lstrip().startswith("#"):
                return len(following) - len(following.lstrip()) <= len(line) - len(line.lstrip())
        return True

    def scan(chunk):
        nonlocal namespace, paren_depth
        clean = re.sub(r''' "(?:\\.|[^"\\])*" | '(?:\\.|[^'\\])*' ''', "0", chunk, flags=re.X)
        clean = re.sub(r"#.*", "", clean)
        heredocs.extend(re.findall(r"<<-'?([A-Za-z_]\w*)'?", clean))
        for statement in clean.split(";"):
            statement = statement.strip()
            header = re.match(
                r"(?:(?:private|protected|abstract)\s+)*(?:module|class|struct|enum|lib|annotation)\s+"
                rf"((?:::)?{TYPE_PATH})(?:\(([^)]*)\))?",
                statement,
            )
            if header:
                stack.append((namespace, set()))
                namespace = add_declared(declared, namespace, header[1])
                if header[2]:
                    type_params[namespace] = set(re.findall(r"[A-Z]\w*", header[2]))
            else:
                decl = re.match(rf"(?:private\s+)?(?:alias|record|type)\s+((?:::)?{TYPE_PATH})\b", statement)
                if not decl and paren_depth == 0:
                    decl = re.match(rf"(?:private\s+)?((?:::)?{TYPE_PATH})\s*=(?![=~>])", statement)
                if decl:
                    add_declared(declared, namespace, decl[1])
                if re.match(r"(?:(?:private|protected)\s+)?(?:def|macro)\b(?!:)", statement):
                    stack.append((namespace, set()))
                for token in BLOCK_TOKEN.finditer(statement):
                    if token["end"]:
                        if stack:
                            namespace, _ = stack.pop()
                    elif not guard_clause(token, clean):
                        stack.append((namespace, set()))
                forall = re.search(r"\bforall\s+([A-Z]\w*(?:\s*,\s*[A-Z]\w*)*)\s*$", statement)
                if stack and forall:
                    stack[-1][1].update(re.findall(r"[A-Z]\w*", forall[1]))
            paren_depth = max(0, paren_depth + statement.count("(") - statement.count(")"))

    for row, line in enumerate(lines):
        if heredocs:
            if line.strip() == heredocs[0]:
                heredocs.pop(0)
            if row == pos["line"]:
                probe_namespace = namespace
                probe_vars = active_vars()
            continue
        if row == pos["line"]:
            encoded = line.encode("utf-16-le")
            cut = 2 * pos["character"]
            scan(encoded[:cut].decode("utf-16-le"))
            probe_namespace = namespace
            probe_vars = active_vars()
            scan(encoded[cut:].decode("utf-16-le"))
        else:
            scan(line)
    if probe_namespace is None:
        probe_namespace = namespace
    return probe_namespace, declared, probe_vars


def lexical_namespace(source, pos):
    namespace, declared, _ = _analyze_scope(source, pos)
    return namespace, declared


def relative_type_matches(got, expected, namespace, declared, type_vars=()):
    pattern = rf"(?<![\w:])((?:::)?{TYPE_PATH})"
    actual, wanted = re.split(pattern, got), re.split(pattern, expected)
    if actual[::2] != wanted[::2]:
        return False
    for short, full in zip(actual[1::2], wanted[1::2]):
        full = full.removeprefix("::")
        if short.startswith("::"):
            if short.removeprefix("::") != full:
                return False
            continue
        if short == "Nil" and full != "Nil":
            return False
        head = short.partition("::")[0]
        if head in type_vars:
            return False
        prefix = namespace
        while prefix:
            candidate = prefix + "::" + short
            if candidate == full:
                break
            if candidate in declared or (prefix + "::" + head) in declared:
                return False
            prefix = prefix.rpartition("::")[0]
        else:
            if short != full:
                return False
    return True


def matches(root, p, result):
    if not result:
        return False
    method = p["method"]
    expected = p.get("expect")
    if method in ("definition", "typeDefinition"):
        targets = set()
        for item in expected if isinstance(expected, list) else [expected]:
            file, line = item.rsplit(":", 1)
            file = stdlib() / file[9:] if file.startswith("@crystal/") else root / file
            targets.add((file, int(line) - 1))
        for loc in result if isinstance(result, list) else [result]:
            dest = loc.get("targetUri") or loc["uri"]
            span = loc.get("targetSelectionRange") or loc["range"]
            if (path(dest), span["start"]["line"]) in targets:
                return True
        return False
    if method == "completion":
        items = result.get("items", []) if isinstance(result, dict) else result
        return any(p["symbol"] == re.split(r"[\s(:]", label(item))[0] for item in items)
    if method == "hover":
        contents = result["contents"]
        for block in contents if isinstance(contents, list) else [contents]:
            value = block["value"] if isinstance(block, dict) else block
            for line in value.splitlines():
                line = line.strip(" \t`*")
                signature = re.fullmatch(
                    r"(?:(?:private|protected|abstract)\s+)?(?:\(variable\) |def )?(?:[\w:(), +]+[#.])?" + re.escape(p["symbol"]) +
                    r"(?:\(.*\))?\s*:\s*(.+)", line)
                if type_key(signature[1] if signature else line) == type_key(expected):
                    return True
        return False
    symbol = p["symbol"]
    if method == "inlayHint":
        end = dict(p["pos"], character=p["pos"]["character"] + len(symbol))
        expected = type_key(expected)
        raw_types = [text[2:] for text in (label(h).strip() for h in result if h["position"] == end)
                     if text.startswith(": ")]
        types = [type_key(t) for t in raw_types]
        if expected in types:
            return True
        if not raw_types or "file" not in p:
            return False
        source = (root / p["file"]).read_text()
        if "edit" in p:
            source = edited(source, p["edit"])
        namespace, declared, type_vars = _analyze_scope(source, p["pos"])
        expanded = (type_key(re.sub(r"(?<=[\w)])\?", " | ::Nil", t)) for t in raw_types)
        return any(relative_type_matches(got, expected, namespace, declared, type_vars) for got in expanded)
    if method == "references":
        edits = [(item["uri"], item) for item in result]
    elif method == "rename":
        edits = [(uri, e) for uri, group in result.get("changes", {}).items() for e in group]
        for group in result.get("documentChanges", []):
            edits.extend((group["textDocument"]["uri"], e) for e in group["edits"])
        if any(e["newText"] != replacement(symbol) for _, e in edits):
            return False
    else:
        raise ValueError(method)
    sites = []
    for uri, e in edits:
        dest = path(uri)
        if "column" in p and not dest.is_relative_to(root / "src"):
            continue
        start = e["range"]["start"]
        if e["range"]["end"] != dict(start, character=start["character"] + len(symbol)):
            return False
        sites.append((dest, start["line"], start["character"]))
    expected_sites = [(root / p["file"], s["line"], s["character"]) if isinstance(s, dict) else s
                      for s in p["sites"]]
    return sorted(sites) == sorted(expected_sites)
