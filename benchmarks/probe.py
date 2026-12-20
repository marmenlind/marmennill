"""One-based source anchors in the fixture, UTF-16 positions on the wire."""
import functools
import json
import os
import subprocess
import re
from bisect import bisect_right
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


def type_key(text, *, aliases=True):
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
    if not aliases:
        return text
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


TOKEN = re.compile(
    r"(?P<comment>#[^\n]*)|\{%[\s\S]*?%\}|(?P<expr>\{\{[\s\S]*?\}\})"
    r"|<<-'?(?P<doc>\w+)'?|(?P<quote>[\"'`]|%[qQwWrix][^\w\s)\]}>]|%[(\[{<|])"
    rf"|(?:::)?{TYPE_PATH}|[.@]?\w+[!?]?|\]\?|::|=>|==|=~|/=|//|&&|\|\||\n|\S"
)
PATH_TOKEN = re.compile(rf"(?:::)?{TYPE_PATH}")
METHOD_NAME = re.compile(rf"(?:(?:self|{PATH_TOKEN.pattern})\.)?(?:\w+[!?=]?|\[\][=?]?|[-+*/%<>=!&|^~`]+)")
NAMESPACES = {"module", "class", "struct", "enum", "lib", "annotation"}
DELIMITERS = {"(": ")", "[": "]", "{": "}", "<": ">"}
MODIFIERS = {"if", "unless", "while", "until"}
TRANSFERS = {"return", "next", "break", "yield"}


def _literal_end(source, start, opener):
    left = opener[-1]
    right = DELIMITERS.get(left, left)
    interpolate = opener != "'" and not opener.startswith(("%q", "%w", "%i"))
    depth = 1
    i = start
    while i < len(source):
        c = source[i]
        i += 1
        if c == "\\":
            i += 1
        elif c == right:
            depth -= 1
            if not depth:
                return i
        elif c == left:
            depth += 1
        elif interpolate and c == "#" and source.startswith("{", i):
            i = _literal_end(source, i + 1, "{")
        elif opener == "{" and c in "\"'`":
            i = _literal_end(source, i, c)
    return i


def _operand_expected(prev):
    return prev in MODIFIERS or prev in ("then", "else", "when", "elsif", "in", "case", "begin", "do",
                                         "with", "rescue", "ensure", "?", "!") or not (
        prev[-1].isalnum() or prev[-1] in "_?!)]}")


def _tokens(source):
    docs = []
    i, prev = 0, "\n"
    while m := TOKEN.search(source, i):
        word, i = m[0], m.end()
        if m["comment"] or (prev == "." and word == "\n"):
            continue
        if prev in ("def", "fun", "macro", ".") and (name := METHOD_NAME.match(source, m.start())):
            word, i = "name", name.end()
        elif word == ":" and (symbol := METHOD_NAME.match(source, i)):
            word, i = "0", symbol.end()
        elif m["doc"]:
            docs.append(m["doc"])
            word = "0"
        elif word == "\n" and docs:
            for doc in docs:
                while i < len(source):
                    end = source.find("\n", i)
                    if end < 0:
                        return
                    line, i = source[i:end], end + 1
                    if line.strip() == doc:
                        break
            docs.clear()
        elif m["expr"]:
            word = "0"
        elif m["quote"] or (word == "/" and (_operand_expected(prev) or prev in TRANSFERS | MODIFIERS
                                             or (source[m.start() - 1].isspace() and not source[i:i+1].isspace()))):
            i = _literal_end(source, i, word)
            word = "0"
        yield m.start(), word
        prev = word


def _record_block(tokens, start):
    depth, prev = 0, ""
    for i in range(start, len(tokens)):
        word = tokens[i][1]
        if word == "\n" and (depth or prev == ","):
            continue
        if not depth and word in (";", "\n"):
            break
        if not depth and word == "do" and (i + 1 == len(tokens) or tokens[i + 1][1] != ":"):
            return i
        depth += (word in "([{") - (word in (")", "]", "]?", "}"))
        prev = word


def _parameters(tokens, start):
    names = set()
    for i in range(start, len(tokens)):
        word = tokens[i][1]
        if word in ("*", ",", "\n"):
            continue
        if not word[0].isupper():
            break
        names.add(word)
        if i + 1 == len(tokens) or tokens[i + 1][1] != ",":
            break
    return names


@functools.lru_cache(maxsize=8)
def _scope_index(source):
    tokens = list(_tokens(source))
    stack, macros, declared, defaults = [], [], set(), {}
    namespace, params, free = "", {}, set()
    records, branches, macro_depth = {}, [], 0
    states = [(0, namespace, params, free)]
    for i, (offset, word) in enumerate(tokens):
        prev = tokens[i - 1][1] if i else "\n"
        after = tokens[i + 1][1] if i + 1 < len(tokens) else ""
        if after == ":":
            if offset + len(word) == tokens[i + 1][0]:
                continue
            if not PATH_TOKEN.fullmatch(word) and (word != "end" or prev in (",", "(", "getter", "property")):
                continue
        if word == "select":
            j = i + 1
            while j < len(tokens) and tokens[j][1] in (";", "\n"):
                j += 1
            if j == len(tokens) or tokens[j][1] != "when":
                continue
        opens = (word in ("macro", "do", "case", "begin", "select") or (word == "def" and prev != "abstract")
                 or (word in MODIFIERS and _operand_expected(prev)))
        if word.startswith("{%"):
            tag = next(iter(word[2:-2].split()), "")
            control = tag in ("for", "if", "unless", "begin", "verbatim")
            if macro_depth:
                if control:
                    branches.append(macro_depth)
                elif branches and tag in ("else", "elsif"):
                    macro_depth = branches[-1]
                elif branches and tag == "end":
                    branches.pop()
            elif control:
                macros.append((namespace, params, free, stack))
                stack = []
            elif macros and tag in ("else", "elsif", "end"):
                namespace, params, free, stack = macros[-1]
                if tag == "end":
                    macros.pop()
                else:
                    stack = []
        elif macro_depth or word == "macro":
            macro_depth += (opens or word in NAMESPACES) - (word == "end")
            if not macro_depth:
                branches.clear()
        elif word in NAMESPACES or word == "record" or (word == "union" and stack and stack[-1][0] == "lib"):
            if not PATH_TOKEN.fullmatch(after):
                if word in NAMESPACES:
                    stack.append((word, namespace, params, free))
                continue
            name = add_declared(declared, namespace, after)
            bindings = {} if after.startswith("::") else params
            if i + 2 < len(tokens) and tokens[i + 2][1] == "(":
                own = _parameters(tokens, i + 3)
                defaults.setdefault(name, own)
                bindings = {**bindings, name: own}
            if word == "record":
                if (block := _record_block(tokens, i + 2)) is not None:
                    records[block] = name, bindings
                continue
            stack.append((word, namespace, params, free))
            namespace, params = name, bindings
        elif word in ("alias", "type") and PATH_TOKEN.fullmatch(after):
            add_declared(declared, namespace, after)
        elif prev in (";", "\n", "private") and PATH_TOKEN.fullmatch(word):
            if after in ("=", ":") or (stack and stack[-1][0] == "enum"):
                add_declared(declared, namespace, word)
        elif word == "end" and stack:
            _, namespace, params, free = stack.pop()
        elif word == "forall" and stack and stack[-1][0] == "def":
            free = free | _parameters(tokens, i + 1)
        elif opens:
            stack.append((word, namespace, params, free))
            if i in records:
                namespace, params = records[i]
        if (namespace, params, free) != states[-1][1:]:
            states.append((offset + len(word), namespace, params, free))
    return states, declared, defaults


def _analyze_scope(source, pos):
    lines = source.splitlines(keepends=True)
    row = pos["line"]
    line = lines[row] if row < len(lines) else ""
    offset = sum(map(len, lines[:row])) + len(line.encode("utf-16-le")[:2 * pos["character"]].decode("utf-16-le"))
    states, declared, defaults = _scope_index(source)
    _, namespace, params, free = states[bisect_right(states, offset, key=lambda state: state[0]) - 1]
    active = free.copy()
    scope = namespace
    while scope:
        active.update(params.get(scope, defaults.get(scope, ())))
        scope = scope.rpartition("::")[0]
    return namespace, declared, active


def lexical_namespace(source, pos):
    namespace, declared, _ = _analyze_scope(source, pos)
    return namespace, declared


def relative_type_matches(got, expected, namespace, declared, type_vars=()):
    pattern = rf"(?<![\w:])((?:::)?{TYPE_PATH})(?!\w|:(?!:))"
    actual, wanted = re.split(pattern, got), re.split(pattern, expected)
    if actual[::2] != wanted[::2]:
        return False
    for short, full in zip(actual[1::2], wanted[1::2]):
        full = full.removeprefix("::")
        if short.startswith("::"):
            if type_key(short).removeprefix("::") != full:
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
            if type_key(short) != full:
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
        if not raw_types or "file" not in p:
            return any(type_key(t) == expected for t in raw_types)
        source = (root / p["file"]).read_text()
        if "edit" in p:
            source = edited(source, p["edit"])
        namespace, declared, type_vars = _analyze_scope(source, p["pos"])
        expanded = (type_key(re.sub(r"(?<=[\w)])\?", " | ::Nil", t), aliases=False) for t in raw_types)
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
