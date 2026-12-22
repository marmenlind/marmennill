"""One-based source anchors in the fixture, UTF-16 positions on the wire."""
import functools
import hashlib
import json
import os
import re
import subprocess
import tempfile
from contextlib import suppress
from pathlib import Path
from urllib.parse import urlsplit
from urllib.request import url2pathname

HERE = Path(__file__).resolve().parent
SUITE_VERSION = "v2"


def edited(source, edit):
    if "append" in edit:
        return source + edit["append"]
    if "replace_line" in edit:
        lines = source.splitlines(keepends=True)
        idx = edit["replace_line"] - 1
        if edit["old"] not in lines[idx]:
            raise ValueError(f"Missing {edit['old']!r} on line {edit['replace_line']}")
        lines[idx] = lines[idx].replace(edit["old"], edit["new"], 1)
        return "".join(lines)
    if "replace_lines" in edit:
        lines = source.splitlines(keepends=True)
        for item in edit["replace_lines"]:
            idx = item["line"] - 1
            if item["old"] not in lines[idx]:
                raise ValueError(f"Missing {item['old']!r} on line {item['line']}")
            lines[idx] = lines[idx].replace(item["old"], item["new"], 1)
        return "".join(lines)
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
    lines = source.splitlines()
    if line < 1 or line > len(lines):
        raise ValueError(f"Out of range line {line} (file has {len(lines)} lines)")
    body = lines[line - 1]
    if symbol:
        if column < 1 or not body.startswith(symbol, column - 1):
            raise ValueError(f"Stale token {symbol!r} at {line}:{column}")
    elif column < 1 or column > len(body) + 1:
        raise ValueError(f"Out of range column {column} on line {line}")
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
    root = Path(root).resolve()
    path = fixture_path or fixture(project)
    data = read_suite(path)
    if data.get("project", project) != project:
        raise ValueError(f"{path}: expected project {project}")
    probes = data["probes"]
    needed_files = sorted({p["file"] for p in probes}
                          | {p["target_file"] for p in probes if "target_file" in p}
                          | ({sc["file"] for sc in (data.get("scenarios") or {}).values()
                              if isinstance(sc, dict) and "file" in sc})
                          | ({data["scenarios"]["save_file"]}
                              if isinstance(data.get("scenarios"), dict) and data["scenarios"].get("save_file") else set()))
    files = {f: (root / f).read_text(encoding="utf-8") for f in needed_files}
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
        elif p["method"] == "documentHighlight":
            p["sites"] = []
            for line, column in p["expect"]:
                pos = coordinate(source, line, column, p["symbol"])
                p["sites"].append((pos["line"], pos["character"]))
    return probes, files


def load_scenarios(project, fixture_path=None):
    path = fixture_path or fixture(project)
    return read_suite(path).get("scenarios") or {}


def replacement(name):
    return ("Renamed" if name[0].isupper() else "renamed_") + name


@functools.lru_cache(maxsize=1)
def stdlib():
    paths = subprocess.check_output(["crystal", "env", "CRYSTAL_PATH"], text=True).strip()
    return next(Path(p).resolve() for p in paths.split(os.pathsep) if (Path(p) / "prelude.cr").is_file())


def lsp_method(p):
    m = p["method"]
    if m in ("negative", "broken", "crossDirty"):
        m = p["query_method"]
    if m == "workspaceSymbol":
        return "workspace/symbol"
    if m == "semanticTokens":
        return "textDocument/semanticTokens/full"
    return "textDocument/" + m


def params(root, p):
    m = p["method"]
    if m in ("negative", "broken", "crossDirty"):
        m = p["query_method"]
    pos = p["pos"]
    uri = (root / p["file"]).as_uri()
    if m == "workspaceSymbol":
        return {"query": p["query"]}
    if m in ("documentSymbol", "semanticTokens", "foldingRange"):
        return {"textDocument": {"uri": uri}}
    if m == "selectionRange":
        return {"textDocument": {"uri": uri}, "positions": [pos]}
    if m == "formatting":
        return {"textDocument": {"uri": uri}, "options": {"tabSize": 2, "insertSpaces": True}}
    if m == "rangeFormatting":
        return {
            "textDocument": {"uri": uri},
            "range": {
                "start": {"line": p["expect"]["start_line"] - 1, "character": 0},
                "end": {"line": p["expect"]["end_line"] - 1, "character": 1000},
            },
            "options": {"tabSize": 2, "insertSpaces": True},
        }
    args = {"textDocument": {"uri": uri}}
    if m == "inlayHint":
        args["range"] = {"start": {"line": pos["line"], "character": 0},
                         "end": {"line": pos["line"] + 1, "character": 0}}
    else:
        args["position"] = pos
    if m == "completion":
        args["context"] = {"triggerKind": 2, "triggerCharacter": "."}
    if m == "references":
        args["context"] = {"includeDeclaration": True}
    if m == "rename":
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


def utf16_offset_to_index(line, units):
    if units <= 0:
        return 0
    raw = line.encode("utf-16-le")
    clamped = min(units * 2, len(raw))
    return len(raw[:clamped].decode("utf-16-le", errors="ignore"))


def apply_text_edits(source, edits):
    if not edits:
        return source
    lines = source.splitlines(keepends=True)
    offsets = [0]
    for ln in lines:
        offsets.append(offsets[-1] + len(ln))

    def to_offset(pos):
        line_idx = pos["line"]
        if line_idx <= 0:
            line_idx = 0
        if line_idx >= len(lines):
            return len(source)
        line_body = lines[line_idx].rstrip("\r\n")
        return offsets[line_idx] + utf16_offset_to_index(line_body, pos["character"])

    spans = []
    for idx, e in enumerate(edits):
        s = to_offset(e["range"]["start"])
        t = to_offset(e["range"]["end"])
        spans.append((s, t, idx, e["newText"]))
    spans.sort(key=lambda item: (item[0], item[1], item[2]), reverse=True)
    result = source
    for s, t, _, new_text in spans:
        result = result[:s] + new_text + result[t:]
    return result


def crystal_format(source):
    proc = subprocess.run(["crystal", "tool", "format", "-"], input=source,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    return proc.stdout if proc.returncode == 0 else None


def completion_rank(symbol, result):
    if not result:
        return None
    items = result.get("items", []) if isinstance(result, dict) else result
    if not isinstance(items, list):
        return None
    ordered = sorted(enumerate(items), key=lambda pair: (pair[1].get("sortText") or label(pair[1]), pair[0]))
    seen = set()
    rank = 0
    for _, item in ordered:
        name = re.split(r"[\s(:]", label(item))[0]
        if name in seen:
            continue
        seen.add(name)
        rank += 1
        if name == symbol:
            return rank
    return None


def type_key(text, *, inlay=False):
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
    for p in root.rglob("*.cr"):
        if p.is_file() and pattern.search(source := p.read_text(encoding="utf-8", errors="ignore")):
            _, declared, _, params = _scope_info(source)
            for name in declared:
                if name.partition("::")[0] == head:
                    names.setdefault(name, {})[p] = params.get(name, ())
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


def _scoped_type_matches(root, p, raw_type, expected):
    exp = type_key(expected)
    if "file" not in p or "pos" not in p:
        return False
    file = root / p["file"]
    if not file.is_file():
        return False
    source = file.read_text(encoding="utf-8")
    if "edit" in p:
        source = edited(source, p["edit"])
    namespace, declared, type_vars, scope_params = _scope_info(source, **p["pos"])
    if namespace:
        project = _project_declarations(root, namespace.partition("::")[0])
        declared = declared.union(name for name, files in project.items() if files.keys() - {file})
        scope = namespace
        while scope:
            other = (v for pth, v in project.get(scope, {}).items() if pth != file)
            type_vars = type_vars.union(scope_params[scope]) if scope in scope_params else type_vars.union(*other)
            scope = scope.rpartition("::")[0]
    candidates = type_vars.intersection(re.findall(TYPE_PATH, exp)) - declared
    declared = declared.union(name for name in candidates
                              if _project_declarations(root, name).get(name, {}).keys() - {file}
                              or name in _project_declarations(stdlib(), name))
    return relative_type_matches(type_key(raw_type, inlay=True), exp, namespace, declared, type_vars)


def _pos_le(a, b):
    return (a["line"], a["character"]) <= (b["line"], b["character"])


def _pos_in_range(pos, rng):
    return _pos_le(rng["start"], pos) and _pos_le(pos, rng["end"])


def _extract_file_edits(result, target_uri):
    edits = []
    if not isinstance(result, dict):
        return edits
    for uri, group in result.get("changes", {}).items():
        if path(uri) == path(target_uri):
            edits.extend(group)
    for group in result.get("documentChanges", []):
        if "textDocument" in group and path(group["textDocument"]["uri"]) == path(target_uri):
            edits.extend(group.get("edits", []))
    return edits


def matches(root, p, result, *, context=None):
    root = Path(root).resolve()
    context = context or {}
    method = p["method"]
    if method == "negative":
        if result is None:
            return True
        if isinstance(result, list):
            return len(result) == 0
        if isinstance(result, dict):
            if "items" in result:
                return len(result["items"]) == 0
            return len(result) == 0
        return False
    if method in ("broken", "crossDirty"):
        delegated = dict(p, method=p["query_method"])
        if delegated["method"] == "completion" and not delegated.get("symbol"):
            delegated["symbol"] = p["expect"]
        return matches(root, delegated, result, context=context)
    if not result:
        return False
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
    if method == "implementation":
        groups = []
        for group in expected:
            gset = set()
            for item in (group if isinstance(group, list) else [group]):
                file, line = item.rsplit(":", 1)
                gset.add((root / file, int(line) - 1))
            groups.append(gset)
        all_allowed = set().union(*groups) if groups else set()
        found = set()
        for loc in result if isinstance(result, list) else [result]:
            dest = path(loc.get("targetUri") or loc["uri"])
            if not dest.is_relative_to(root / "src"):
                continue
            span = loc.get("targetSelectionRange") or loc["range"]
            found.add((dest, span["start"]["line"]))
        return bool(found) and found <= all_allowed and all(bool(found & g) for g in groups)
    if method == "completion":
        return completion_rank(p["symbol"], result) is not None
    if method == "hover":
        contents = result["contents"]
        for block in contents if isinstance(contents, list) else [contents]:
            value = block["value"] if isinstance(block, dict) else block
            for line in value.splitlines():
                line = line.strip(" \t`*")
                signature = re.fullmatch(
                    r"(?:(?:private|protected|abstract)\s+)?(?:\(variable\) |def )?(?:[\w:(), +]+[#.])?" + re.escape(p["symbol"]) +
                    r"(?:\(.*\))?\s*:\s*(.+)", line)
                candidate = signature[1] if signature else line
                if type_key(candidate) == type_key(expected):
                    return True
                if signature and _scoped_type_matches(root, p, candidate, expected):
                    return True
        return False
    symbol = p.get("symbol", "")
    if method == "inlayHint":
        end = dict(p["pos"], character=p["pos"]["character"] + len(symbol.encode("utf-16-le")) // 2)
        expected_key = type_key(expected)
        raw_types = [text[2:] for text in (label(h).strip() for h in result if h["position"] == end)
                     if text.startswith(": ")]
        if not raw_types or "file" not in p:
            return any(_nil_last(type_key(t)) == _nil_last(expected_key) for t in raw_types)
        return any(_scoped_type_matches(root, p, t, expected_key) for t in raw_types)
    if method == "prepareRename":
        if isinstance(result, dict) and result.get("defaultBehavior"):
            return True
        rng = result.get("range") if isinstance(result, dict) and "range" in result else result
        if not isinstance(rng, dict) or "start" not in rng or "end" not in rng:
            return False
        pos = p["pos"]
        exp_len = len(symbol.encode("utf-16-le")) // 2
        return rng["start"] == pos and rng["end"] == dict(pos, character=pos["character"] + exp_len)
    if method == "signatureHelp":
        sigs = result.get("signatures") if isinstance(result, dict) else None
        if not isinstance(sigs, list) or not sigs:
            return False
        sig_idx = result.get("activeSignature") or 0
        if not (0 <= sig_idx < len(sigs)):
            sig_idx = 0
        sig = sigs[sig_idx]
        active_param = sig.get("activeParameter")
        if active_param is None:
            active_param = result.get("activeParameter")
        if active_param is None:
            active_param = 0
        if active_param != expected["arg_index"]:
            return False
        sig_label = sig.get("label", "")
        if expected["callee"] in sig_label:
            return True
        sig_params = sig.get("parameters") or []
        if len(sig_params) > expected["arg_index"]:
            if not expected["params"]:
                return True
            return any(pn in sig_label for pn in expected["params"])
        return False
    if method == "documentSymbol":
        flat = []
        def walk(items):
            for item in items:
                name = item.get("name", "")
                if "location" in item:
                    ln = item["location"]["range"]["start"]["line"]
                else:
                    span = item.get("selectionRange") or item.get("range")
                    ln = span["start"]["line"]
                flat.append((name, ln))
                if item.get("children"):
                    walk(item["children"])
        walk(result)
        for anchor in expected:
            want_name, want_line = anchor["name"], anchor["line"] - 1
            if not any(
                ln == want_line and (
                    nm == want_name or nm.endswith("::" + want_name) or nm.endswith("." + want_name)
                    or nm.endswith("#" + want_name) or re.split(r"[\s(:]", nm)[0] == want_name
                )
                for nm, ln in flat
            ):
                return False
        return True
    if method == "workspaceSymbol":
        targets = {(root / item.rsplit(":", 1)[0], int(item.rsplit(":", 1)[1]) - 1) for item in expected}
        q = p["query"]
        for item in result:
            nm = item.get("name", "")
            nm_base = nm.split("(", 1)[0]
            if not (nm_base == q or nm_base.endswith("::" + q) or nm_base.endswith("." + q) or nm_base.endswith("#" + q)):
                continue
            loc = item.get("location") or {}
            uri = loc.get("uri")
            rng = loc.get("range")
            if uri and rng and (path(uri), rng["start"]["line"]) in targets:
                return True
        return False
    if method == "documentHighlight":
        sym_len = len(symbol.encode("utf-16-le")) // 2
        got = []
        for item in result:
            start = item["range"]["start"]
            if item["range"]["end"] != dict(start, character=start["character"] + sym_len):
                return False
            got.append((start["line"], start["character"]))
        return sorted(got) == sorted(p["sites"])
    if method == "semanticTokens":
        data = result.get("data") if isinstance(result, dict) else None
        if not isinstance(data, list) or not data or len(data) % 5 != 0:
            return False
        legend_size = context.get("legend_size")
        source = context.get("source") or (root / p["file"]).read_text(encoding="utf-8")
        lines = source.splitlines()
        line_u16 = [len(l.encode("utf-16-le")) // 2 for l in lines]
        tokens = []
        cur_line = 0
        cur_char = 0
        for i in range(0, len(data), 5):
            dl, dc, length, ttype, tmod = data[i:i+5]
            if dl < 0 or dc < 0 or length <= 0 or ttype < 0 or tmod < 0:
                return False
            if legend_size is not None and ttype >= legend_size:
                return False
            cur_line += dl
            cur_char = dc if dl else cur_char + dc
            if cur_line >= len(lines) or cur_char + length > line_u16[cur_line]:
                return False
            tokens.append((cur_line, cur_char, cur_char + length))
        for ln, col, _ in expected:
            target_line = ln - 1
            u16_col = len(lines[target_line][:col - 1].encode("utf-16-le")) // 2
            if not any(tl == target_line and ts <= u16_col < te for tl, ts, te in tokens):
                return False
        return True
    if method == "foldingRange":
        source = context.get("source") or (root / p["file"]).read_text(encoding="utf-8")
        num_lines = len(source.splitlines())
        ranges_out = []
        for item in result:
            s, e = item.get("startLine"), item.get("endLine")
            if not isinstance(s, int) or not isinstance(e, int) or not (0 <= s < e < num_lines):
                return False
            ranges_out.append((s, e))
        for start_line, end_line in expected:
            s0 = start_line - 1
            if not any(rs == s0 and re_ in (end_line - 2, end_line - 1) for rs, re_ in ranges_out):
                return False
        return True
    if method == "selectionRange":
        if not isinstance(result, list) or len(result) != 1 or not isinstance(result[0], dict):
            return False
        source = context.get("source") or (root / p["file"]).read_text(encoding="utf-8")
        num_lines = len(source.splitlines())
        node = result[0]
        if not _pos_in_range(p["pos"], node["range"]):
            return False
        depth = 0
        prev = None
        while node is not None:
            rng = node["range"]
            s, e = rng["start"], rng["end"]
            if s["line"] < 0 or s["character"] < 0 or e["line"] > num_lines or not _pos_le(s, e):
                return False
            if prev is not None:
                if not (_pos_le(s, prev["start"]) and _pos_le(prev["end"], e)) or rng == prev:
                    return False
            prev = rng
            depth += 1
            node = node.get("parent")
        return depth >= expected.get("min_depth", 3)
    if method == "formatting":
        dirty_src = context["dirty_source"]
        formatted = apply_text_edits(dirty_src, result)
        expected_fmt = crystal_format(dirty_src)
        if expected_fmt is None or formatted != expected_fmt:
            return False
        clean_edits = context.get("clean_edits")
        if clean_edits is not None and apply_text_edits(formatted, clean_edits) != formatted:
            return False
        return True
    if method == "rangeFormatting":
        dirty_src = context["dirty_source"]
        formatted = apply_text_edits(dirty_src, result)
        out_lines = formatted.splitlines()
        delta = len(out_lines) - len(dirty_src.splitlines())
        in_idx = expected["inside_line"] - 1
        out_idx = expected["outside_line"] - 1 + (delta if expected["outside_line"] > expected["end_line"] else 0)
        if in_idx < 0 or in_idx >= len(out_lines) or out_idx < 0 or out_idx >= len(out_lines):
            return False
        if "   =   " in out_lines[in_idx]:
            return False
        if out_lines[out_idx] != expected["outside_dirty"]:
            return False
        return crystal_format(formatted) is not None
    if method == "codeAction":
        dirty_src = context["dirty_source"]
        uri = (root / p["file"]).as_uri()
        for action in result:
            edit = action.get("edit") if isinstance(action, dict) else None
            file_edits = _extract_file_edits(edit, uri)
            if not file_edits:
                continue
            patched = apply_text_edits(dirty_src, file_edits)
            if patched == dirty_src or crystal_format(patched) is None:
                continue
            if expected["kind"] == "typo":
                line_text = patched.splitlines()[p["line"] - 1]
                if expected["fixed"] in line_text and expected["bad"] not in line_text:
                    return True
            elif expected["kind"] == "abstract_stub":
                if re.search(r"\bdef\s+" + re.escape(expected["method"]) + r"\b", patched):
                    return True
        return False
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
    sym_len = len(symbol.encode("utf-16-le")) // 2
    for uri, e in edits:
        dest = path(uri)
        if "column" in p and not dest.is_relative_to(root / "src"):
            continue
        start = e["range"]["start"]
        if e["range"]["end"] != dict(start, character=start["character"] + sym_len):
            return False
        sites.append((dest, start["line"], start["character"]))
    expected_sites = [(root / p["file"], s["line"], s["character"]) if isinstance(s, dict) else s
                      for s in p["sites"]]
    return sorted(sites) == sorted(expected_sites)
