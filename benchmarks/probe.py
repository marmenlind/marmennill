"""One-based source anchors in the fixture, UTF-16 positions on the wire."""
import functools
import hashlib
import json
import os
import subprocess
import re
import tempfile
from contextlib import suppress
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
    data = json.loads(path.read_text(encoding="utf-8"))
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
    files = {f: (root / f).read_text(encoding="utf-8") for f in sorted({p["file"] for p in probes})}
    for p in probes:
        source = files[p["file"]]
        if "edit" in p:
            source = edited(source, p["edit"])
        p["pos"] = coordinate(source, p["line"], p["column"], p["symbol"])
        if p["method"] in ("references", "rename"):
            p["sites"] = []
            for f, line, column in p["expect"]:
                text = files[f] if f in files else (root / f).read_text(encoding="utf-8")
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


def type_key(text, *, inlay=False):
    # Ignore virtual dispatch markers, normalize tuple shorthand, nilables,
    # and Crystal 1.22 stdlib type aliases. Keep partial unknowns (~T) strict.
    text = re.sub(r"(?<=[\w)])\+", "", text)
    while True:
        updated = re.sub(r"\{(?=[^{}]*\S)([^{}:]*(?:::[^{}:]*)*)\}", r"Tuple(\1)", text)
        if updated == text:
            break
        text = updated
    text = re.sub(r"(?<=[\w)])\?", " | ::Nil" if inlay else " | Nil", text)
    text = re.sub(r"(?<!\w)\(([^(),]* \| [^(),]*)\)(?!\.)", r"\1", text)
    if text.startswith("(") and text.endswith(")") and " | " in text:
        text = text[1:-1]
    if inlay:
        return text
    text = re.sub(r"(?<![\w:])(?:::)?Mutex\b", "Sync::Mutex", text)
    text = re.sub(r"(?<![\w:])(?:::)?HTTP::Params\b", "URI::Params", text)
    return text


TYPE_PATH = r"[A-Z]\w*(?:::[A-Z]\w*)*"


@functools.lru_cache(maxsize=1)
def _scope_binary():
    source = HERE / "scope_info.cr"
    digest = hashlib.sha256(source.read_bytes()).hexdigest()
    cache = Path(tempfile.gettempdir()) / ("marmennill-scope-" + str(os.getuid() if os.name != "nt" else "win"))
    cache.mkdir(mode=0o700, exist_ok=True)
    if os.name != "nt" and (cache.lstat().st_uid != os.getuid() or cache.lstat().st_mode & 0o077):
        raise PermissionError(cache)
    binary = cache / (digest + (".exe" if os.name == "nt" else ""))
    if not binary.exists():
        with tempfile.TemporaryDirectory(dir=cache) as tmp:
            output = Path(tmp) / binary.name
            subprocess.run(["crystal", "build", source, "--no-debug", "-o", output], check=True)
            with suppress(FileExistsError):
                output.rename(binary)
    return binary


@functools.lru_cache(maxsize=128)
def _scope_info(source, line=0, character=0):
    result = json.loads(subprocess.check_output([_scope_binary(), str(line), str(character)], input=source.encode()))
    return result["namespace"], frozenset(result["declared"]), frozenset(result["type_vars"]), result["params"]


@functools.lru_cache(maxsize=128)
def _project_declarations(root, head):
    names = {}
    pattern = re.compile(rf"\b{re.escape(head)}\b")
    for path in root.rglob("*.cr"):
        if path.is_file() and pattern.search(source := path.read_text(encoding="utf-8", errors="ignore")):
            _, declared, _, params = _scope_info(source)
            for name in declared:
                if name.partition("::")[0] == head:
                    names.setdefault(name, {})[path] = params.get(name, ())
    return names


def _nil_last(text):
    for match in reversed(list(re.finditer(r"(?:^|(?<=\()|(?<=, )|(?<=: ))((?:::)?Nil) \| ", text))):
        depth = 0
        end = match.end()
        while end < len(text) and (depth or text[end] not in ",)|"):
            depth += (text[end] == "(") - (text[end] == ")")
            end += 1
        if not text.startswith("|", end):
            text = text[:match.start()] + text[match.end():end] + " | " + match[1] + text[end:]
    return text


def relative_type_matches(got, expected, namespace, declared, type_vars=()):
    pattern = rf"(?<![\w:])((?:::)?{TYPE_PATH})(?!\w|:(?!:))"
    actual, wanted = re.split(pattern, _nil_last(got)), re.split(pattern, _nil_last(expected))
    if actual[::2] != wanted[::2]:
        return False
    for short, full in zip(actual[1::2], wanted[1::2]):
        head = short.partition("::")[0]
        if head in type_vars:
            if short != full or short != head or head in declared:
                return False
            continue
        full = full.removeprefix("::")
        bare = short.removeprefix("::")
        if (short != bare and bare in type_vars and bare not in declared) or (short == "Nil" and full != "Nil"):
            return False
        prefix = namespace if short == bare else ""
        while prefix:
            candidate = prefix + "::" + short
            if type_key(candidate) == full:
                break
            if candidate in declared or (prefix + "::" + head) in declared:
                return False
            prefix = prefix.rpartition("::")[0]
        else:
            if type_key(bare) != full:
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
        end = dict(p["pos"], character=p["pos"]["character"] + len(symbol.encode("utf-16-le")) // 2)
        expected = type_key(expected)
        raw_types = [text[2:] for text in (label(h).strip() for h in result if h["position"] == end)
                     if text.startswith(": ")]
        if not raw_types or "file" not in p:
            return any(_nil_last(type_key(t)) == _nil_last(expected) for t in raw_types)
        file = root / p["file"]
        source = file.read_text(encoding="utf-8")
        if "edit" in p:
            source = edited(source, p["edit"])
        namespace, declared, type_vars, params = _scope_info(source, **p["pos"])
        if namespace:
            project = _project_declarations(root, namespace.partition("::")[0])
            declared = declared.union(name for name, files in project.items() if files.keys() - {file})
            scope = namespace
            while scope:
                other = (v for path, v in project.get(scope, {}).items() if path != file)
                type_vars = type_vars.union(params[scope]) if scope in params else type_vars.union(*other)
                scope = scope.rpartition("::")[0]
        candidates = type_vars.intersection(re.findall(TYPE_PATH, expected)) - declared
        declared = declared.union(name for name in candidates
                                  if _project_declarations(root, name).get(name, {}).keys() - {file}
                                  or name in _project_declarations(stdlib(), name))
        return any(relative_type_matches(type_key(t, inlay=True), expected, namespace, declared, type_vars) for t in raw_types)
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
