"""Pinned sources, physical line counts and protocol-independent answer keys."""
import json
import re
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
from probe import edited, matches, params, path, position

TOOLS = Path("/tmp/xlang-tools")
CORPORA = Path("/tmp/xlang-corpora")
NODE = TOOLS / "node/node_modules"
PROJECTS = {
    "crystal": ("lavinmq", "cr", ["src"], "marmennill"),
    "crystal_marmennill": ("marmennill", "cr", ["src"], "marmennill"),
    "go": ("coredns", "go", ["."], "gopls"),
    "rust": ("rumqtt", "rs", ["rumqttc/src", "rumqttd/src"], "rust-analyzer"),
    "zig": ("zls", "zig", ["src"], "zls"),
    "typescript": ("hono", "ts", ["src"], "typescript-language-server"),
    "python": ("aiohttp", "py", ["aiohttp"], "pyright"),
}
STANDARD = {
    "go": TOOLS / "go/src",
    "rust": TOOLS / "rustup/toolchains/1.100.1-x86_64-unknown-linux-gnu/lib/rustlib/src/rust/library",
    "zig": TOOLS / "zig/lib",
    "typescript": CORPORA / "hono/node_modules/typescript/lib",
    "python": NODE / "pyright/dist/typeshed-fallback/stdlib",
}
STEADY = ("definition", "hover", "typeDefinition", "references", "completion")
FEATURES = (*STEADY, "rename", "dirty")
EXCLUDE = re.compile(r"(^|[/._])(tests?|specs?|testdata|dnstest|fuzz|examples?|benches|benchmarks?|vendor|fixtures?)([/._]|$)")


def language_id(workload):
    return workload.split("_", 1)[0]


def production(file, ext, roots):
    return (any(root == "." or file.startswith(root + "/") for root in roots)
            and file.endswith("." + ext) and not EXCLUDE.search(file)
            and file not in ("directives_generate.go", "owners_generate.go"))


def production_lines(lines, ext):
    # Audited block layout in these two revisions. Match the closing brace
    # at the opener's indentation. Do not truncate files at the first test.
    end = None
    for line in lines:
        if end is not None:
            if line.rstrip() == end:
                end = None
            continue
        if ext == "rs" and line == "#[cfg(test)]":
            continue
        if ((ext == "rs" and re.match(r"^mod tests? \{", line)) or
                (ext == "zig" and re.match(r"^ *(?:test .*\{|fn test[A-Z])", line))):
            end = line[:len(line) - len(line.lstrip())] + "}"
            continue
        yield line
    if end is not None:
        raise ValueError("Unclosed inline test block")


def inventory(language, name=None):
    repo, ext, roots, _ = PROJECTS[language]
    root = CORPORA / (name or repo)
    pins = (HERE / "setup_ecosystem.sh").read_text()
    project, sha = re.search(rf"^checkout (\S+/{root.name}) ([a-f0-9]{{40}})$", pins, re.M).groups()

    def git(*args):
        return subprocess.check_output(["git", *args], cwd=root, text=True).strip()

    if git("rev-parse", "HEAD") != sha or git("status", "--porcelain"):
        raise ValueError(f"Expected clean checkout of {project} at {sha}")
    files = total = nonblank = 0
    for f in git("ls-files", *roots).splitlines():
        if production(f, ext, roots):
            lines = list(production_lines((root / f).read_text().splitlines(), ext))
            files += 1
            total += len(lines)
            nonblank += sum(bool(line.strip()) for line in lines)
    return dict(project=project, sha=sha, files=files, nonblank=nonblank, total=total)


def anchor(root, language, spec):
    file, number = spec.rsplit(":", 1)
    target = STANDARD[language] / file[5:] if file.startswith("@std/") else root / file
    return target.resolve(), int(number)


def load(root, language):
    probes = json.loads((HERE / "probes" / f"{language}.json").read_text())
    files = {f: (root / f).read_text() for f in dict.fromkeys(p["file"] for p in probes)}

    def prepare(p, source):
        m, symbol = p["method"], p["symbol"]
        p["pos"] = position(source, p["line"], symbol, p.get("occurrence"))
        if m == "completion" and not re.search(r"\.\s*" + re.escape(symbol), source.splitlines()[p["line"]-1]):
            raise ValueError(f"Missing dot before {symbol}")
        if m in ("definition", "typeDefinition"):
            keys = p["expect"] if isinstance(p["expect"], list) else [p["expect"]]
            p["targets"] = [anchor(root, language, key) for key in keys]
            for f, n in p["targets"]:
                line = f.read_text().splitlines()[n - 1]
                if not line.strip() or (m == "definition" and symbol not in line):
                    raise ValueError(f"Bad declaration {f}:{n} for {symbol}")
        if m == "rename":
            p["sites"] = [position(source, n, symbol) for n in p["expect"]]
        if m == "references":
            p["sites"] = []
            for loc in p["expect"]:
                f, n = anchor(root, language, loc)
                pos = position(f.read_text(), n, symbol)
                p["sites"].append((f, pos["line"], pos["character"]))
        p["params"] = params(root, p)

    for p in probes:
        source = files[p["file"]]
        if p["method"] != "dirty":
            prepare(p, source)
            continue
        before = p["edit"]["before"]
        if len(p["edit"]["text"].splitlines()) != 3 or p["below"]["line"] < before:
            raise ValueError("Expected a three-line insertion above the call")
        body = edited(source, p["edit"])
        call = dict(p["below"], method="definition", file=p["file"])
        original = position(source, call["line"], call["symbol"])
        call["line"] += 3
        local = dict(p, method="hover")
        prepare(local, body)
        prepare(call, body)
        if call["pos"] != dict(original, line=original["line"] + 3):
            raise ValueError("Incorrectly shifted anchor")
        p.update(body=body, queries=[local, call])
    return probes, files


def typed(symbol, expected, result):
    """Match the type field in a signature, never an occurrence in prose."""
    contents = result["contents"]
    for block in contents if isinstance(contents, list) else [contents]:
        is_markdown = isinstance(block, dict) and block.get("kind") == "markdown"
        text = block["value"] if isinstance(block, dict) else block
        fences = re.findall(r"```[^\n]*\n(.*?)```", text, re.S)
        structured = bool(fences) or not is_markdown
        for signature in fences or [text]:
            for line in signature.splitlines():
                line = line.strip(" \t`").removesuffix("+")
                name = re.escape(symbol)
                match = re.fullmatch(rf"(?:(?:\(variable\)|var|const|let(?: mut)?) )?{name}(?:\s*:\s*|\s+)(.+)", line)
                if (structured and line in (expected, "(" + expected + ")")) or (match and match[1] == expected):
                    return True
    return False


def correct(root, language, p, result):
    if not result:
        return False
    m = p["method"]
    if m == "hover":
        return typed(p["symbol"], p["expect"], result)
    if m in ("definition", "typeDefinition"):
        for location in result if isinstance(result, list) else [result]:
            dest = path(location.get("targetUri") or location["uri"])
            start = (location.get("targetSelectionRange") or location["range"])["start"]
            if (dest, start["line"] + 1) in p["targets"]:
                return True
        return False
    if m == "references":
        _, ext, roots, _ = PROJECTS[language]
        sites = []
        for loc in result:
            f = path(loc["uri"])
            if not f.is_relative_to(root) or not production(str(f.relative_to(root)), ext, roots):
                continue
            start = loc["range"]["start"]
            if loc["range"]["end"] != dict(start, character=start["character"] + len(p["symbol"])):
                return False
            sites.append((f, start["line"], start["character"]))
        return sorted(sites) == sorted(p["sites"])
    return matches(root, p, result)
