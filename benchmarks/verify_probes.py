#!/usr/bin/env python3
"""Replay the draw and check each answer against the stock Crystal compiler.

References and renames require the exact set of typed src/ occurrences, including
the declaration. Repeated instantiations of one token count as one occurrence.
"""
import argparse
import json
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from probe import edited
from sample_probes import (CORPORA, PROJECTS, Facts, anchors, compiler, entrypoint,
                           extract, fixture, sample, workspace)


def verify(facts, p):
    at = p["file"], p["line"], p["column"]
    kind, name, scope = facts.tokens[at]
    method = p["method"]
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
    probes = json.loads(fixture(project).read_text())
    with tempfile.TemporaryDirectory() as temp:
        root = workspace(CORPORA / project, Path(temp) / project)
        main = entrypoint(root, project)
        facts = Facts(root, extract(binary, root, main))
        if sample(facts) != probes:
            raise ValueError(f"{project}: fixtures differ from seeded compiler sample")
        for p in probes:
            if "edit" in p:
                continue
            if p["group"] == "project":
                at = p["file"], p["line"], p["column"]
                sites = facts.project[at, p["symbol"]]
                if sorted(sites) != list(map(tuple, p["expect"])) or len({s[0] for s in sites}) < 2:
                    raise ValueError(f"Incomplete project set at {at}")
            else:
                verify(facts, p)
        del facts

        def check_edit(p):
            with tempfile.TemporaryDirectory() as where:
                copy = workspace(root, Path(where) / project)
                file = copy / p["file"]
                file.write_text(edited(file.read_text(), p["edit"]))
                # Compile the entire edited program. Retain only the queried line.
                rows = (r for r in extract(binary, copy, main)
                        if r["at"] and r["at"][:2] == [p["file"], p["line"]])
                verify(Facts(copy, rows), p)

        edits = [p for p in probes if "edit" in p]
        print(f"{project}: saved probes verified, compiling {len(edits)} edits", flush=True)
        with ThreadPoolExecutor(max_workers=jobs) as pool:
            list(pool.map(check_edit, edits))
        print(f"{project}: {len(probes)} probes verified", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--jobs", type=int, default=1, help="independent compiler processes")
    parser.add_argument("--project", choices=PROJECTS)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as temp:
        binary = compiler(Path(temp))
        for project in PROJECTS:
            if not args.project or args.project == project:
                verify_project(binary, project, args.jobs)


if __name__ == "__main__":
    main()
