"""One-based source anchors in the fixture, UTF-16 positions on the wire."""
import json
import re
from pathlib import Path
from urllib.parse import urlsplit
from urllib.request import url2pathname

HERE = Path(__file__).resolve().parent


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


def load(root, project):
    probes = json.loads((HERE / "probes" / (project.replace("-", "_") + ".json")).read_text())
    files = {f: (root / f).read_text(encoding="utf-8") for f in dict.fromkeys(p["file"] for p in probes)}
    for p in probes:
        source = files[p["file"]]
        if "edit" in p:
            source = edited(source, p["edit"])
        p["pos"] = position(source, p["line"], p["symbol"], p.get("occurrence"))
        if p["method"] in ("references", "rename"):
            p["sites"] = [position(source, n, p["symbol"]) for n in p["expect"]]
    return probes, files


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
        args["newName"] = "renamed_" + p["symbol"]
    return args


def path(uri):
    parts = urlsplit(uri)
    if parts.scheme != "file":
        raise ValueError("Expected a file URI")
    return Path(url2pathname(parts.path)).resolve()


def label(item):
    value = item.get("label", "")
    return value if isinstance(value, str) else "".join(part["value"] for part in value)


def matches(root, p, result):
    if not result:
        return False
    method = p["method"]
    expected = p.get("expect")
    if method in ("definition", "typeDefinition"):
        file, line = expected.rsplit(":", 1)
        for loc in result if isinstance(result, list) else [result]:
            dest = loc.get("targetUri") or loc["uri"]
            span = loc.get("targetSelectionRange") or loc["range"]
            if path(dest) == root / file and span["start"]["line"] == int(line) - 1:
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
                # Crystal's "+" marks virtual dispatch on the same nominal type.
                line = line.removesuffix("+")
                if line == expected or re.fullmatch(
                    r"(?:\(variable\) )?" + re.escape(p["symbol"]) + r"\s*:\s*" + re.escape(expected), line
                ):
                    return True
        return False
    symbol = p["symbol"]
    if method == "inlayHint":
        end = dict(p["pos"], character=p["pos"]["character"] + len(symbol))
        return any(h["position"] == end and label(h).strip() == ": " + expected for h in result)
    if method == "references":
        edits = [(item["uri"], item) for item in result]
    elif method == "rename":
        edits = [(uri, e) for uri, group in result.get("changes", {}).items() for e in group]
        for group in result.get("documentChanges", []):
            edits.extend((group["textDocument"]["uri"], e) for e in group["edits"])
        if any(e["newText"] != "renamed_" + symbol for _, e in edits):
            return False
    else:
        raise ValueError(method)
    # Accept only the complete set of local identifier ranges, including the binding.
    sites = []
    for uri, e in edits:
        start = e["range"]["start"]
        if path(uri) != root / p["file"] or e["range"]["end"] != dict(start, character=start["character"] + len(symbol)):
            return False
        sites.append(start)
    return sorted(sites, key=lambda s: s["line"]) == p["sites"]
