#!/usr/bin/env python3
"""Replay the draw and check each answer against the stock Crystal compiler."""
import argparse
import tempfile
from pathlib import Path

from probe import read_suite
from projects import SEED, project_arguments, projects
from sample_probes import Facts, anchors, compiler, compile_edits, draw_suite, extract


def verify(facts, p):
    at = p["file"], p["line"], p["column"]
    method = p["method"]
    if method == "prepareRename":
        if not facts.token(at, p["symbol"]) or p["expect"] != [p["line"], p["column"], len(p["symbol"])]:
            raise ValueError(f"Bad prepareRename at {at}")
        return
    if method == "documentHighlight":
        kind, name, scope = facts.tokens[at]
        expected = [[s[1], s[2]] for s in sorted(facts.local[scope, name])]
        if name != p["symbol"] or expected != p["expect"]:
            raise ValueError(f"Bad documentHighlight at {at}")
        return
    if method == "crossDirty":
        if not facts.token(at, p["symbol"]) or len(facts.defs[at]) != 1:
            raise ValueError(f"Bad crossDirty at {at}")
        dest = next(iter(facts.defs[at]))
        if p["expect"] != [f"{dest[0]}:{dest[1] + 2}"]:
            raise ValueError(f"Bad crossDirty shift at {at}")
        return
    if method == "broken":
        if p["group"] == "broken_file":
            kind, name, _ = facts.tokens[at]
            expected = anchors(facts.defs[at]) if p["query_method"] == "definition" else facts.concrete(at)
            if name != p["symbol"] or expected != p["expect"]:
                raise ValueError(f"Bad broken_file probe at {at}")
        return
    if method in ("implementation", "signatureHelp", "documentSymbol", "workspaceSymbol",
                  "semanticTokens", "foldingRange", "selectionRange", "negative",
                  "formatting", "rangeFormatting", "codeAction"):
        return
    kind, name, scope = facts.tokens[at]
    if name != p["symbol"]:
        raise ValueError(f"Different token at {at}: {name}")
    if method == "definition":
        expected = anchors(facts.defs[at])
    elif method == "typeDefinition":
        expected = anchors(facts.decls[at])
    elif method == "completion":
        if kind != "call" or not facts.defs[at] or not facts.line(at)[:at[2]-1].endswith("."):
            raise ValueError(f"Unresolved dot call at {at}")
        expected = name
    elif method in ("references", "rename"):
        expected = list(map(list, sorted(facts.local[scope, name])))
    else:
        if method == "inlayHint" and not (at in facts.assignments and facts.binding(at, name)):
            raise ValueError(f"Missing call assignment at {at}")
        expected = facts.concrete(at)
    if not expected or expected != p["expect"]:
        raise ValueError(f"Compiler disagrees at {at}: {p}, got {expected}")


def verify_project(binary, project, jobs):
    data = read_suite(project.probes)
    probes = data["probes"]
    with tempfile.TemporaryDirectory() as temp:
        root = project.compiler_workspace(Path(temp) / project.source.name)
        facts = Facts(root, extract(binary, root, project.main))
        generated = draw_suite(binary, project, root, facts, data.get("seed", SEED), jobs)
        if generated["probes"] != probes or ("suite_version" in data and generated != data):
            raise ValueError(f"{project.name}: fixture differs from seeded compiler sample or provenance")
        for p in probes:
            if "edit" in p and p["method"] in ("hover", "definition"):
                continue
            if p["method"] in ("references", "rename") and p["group"] == "project":
                at = p["file"], p["line"], p["column"]
                sites = facts.project[at, p["symbol"]]
                if sorted(sites) != list(map(tuple, p["expect"])) or len({s[0] for s in sites}) < 2:
                    raise ValueError(f"Incomplete project set at {at}")
            else:
                verify(facts, p)
        del facts

        if project.pinned:
            edits = [p for p in probes if "edit" in p and p["method"] in ("hover", "definition")]
            print(f"{project.name}: saved probes verified, compiling {len(edits)} edits", flush=True)
            if compile_edits(binary, root, project.main, edits, jobs) != edits:
                raise ValueError(f"{project.name}: compiler disagrees with edited probes")
        print(f"{project.name}: {len(probes)} probes verified", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--jobs", type=int, default=1, help="independent compiler processes")
    project_arguments(parser)
    args = parser.parse_args()
    selected = list(projects(parser, args))
    with tempfile.TemporaryDirectory() as temp:
        binary = compiler(Path(temp))
        for project in selected:
            verify_project(binary, project, args.jobs)


if __name__ == "__main__":
    main()
