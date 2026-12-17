#!/usr/bin/env python3
"""Check the source fixtures using the stock compiler, without running a server."""
import json
import shutil
import subprocess
import tempfile
from collections import defaultdict
from pathlib import Path

from probe import HERE, edited, load


def verify(binary, root, main, probes):
    cmd = [binary, main, *sorted({p["file"] for p in probes})]
    result = subprocess.run(cmd, check=True, cwd=root, stdout=subprocess.PIPE, text=True)
    facts = defaultdict(list)
    local_sites = defaultdict(set)
    for line in result.stdout.splitlines():
        fact = json.loads(line)
        key = (Path(fact["file"]).relative_to(root).as_posix(), fact["line"], fact["column"])
        facts[key].append(fact)
        if fact["variable"] and fact["method"] and fact["type"]:
            local_sites[key[0], fact["method"], fact["variable"]].add(key[1:])
    for p in probes:
        # All anchors have ASCII prefixes in these two revisions.
        key = p["file"], p["line"], p["pos"]["character"] + 1
        rows = facts[key]
        method = p["method"]
        if method in ("typeDefinition", "definition"):
            field = "declarations" if method == "typeDefinition" else "definitions"
            targets = {f"{file}:{line}" for row in rows for file, line in row[field] or []}
            ok = str(root / p["expect"]) in targets
        elif method == "completion":
            ok = any(row["definitions"] for row in rows)
        elif method in ("references", "rename"):
            # The selected locals have unique names within their method.
            expected = {(pos["line"] + 1, pos["character"] + 1) for pos in p["sites"]}
            ok = any(row["variable"] == p["symbol"] and
                     local_sites[p["file"], row["method"], p["symbol"]] == expected for row in rows)
        else:
            ok = any(row["type"] == p["expect"] for row in rows)
        if not ok:
            raise ValueError(f"Compiler disagrees at {key}: {p}, got {rows}")


def main():
    with tempfile.TemporaryDirectory() as temp:
        binary = Path(temp) / "facts"
        subprocess.run(["crystal", "build", HERE / "compiler_facts.cr", "--no-debug", "-o", binary], check=True)
        for project in ("crystal-db", "lavinmq"):
            root = Path(temp) / project
            shutil.copytree(HERE / "corpora" / project, root, symlinks=True, ignore=shutil.ignore_patterns(".git"))
            probes, files = load(root, project)
            entry = "src/lavinmq.cr"
            if project == "crystal-db":
                entry = "db_example.cr"
                shutil.copy(HERE / entry, root)
            verify(binary, root, entry, [p for p in probes if "edit" not in p])
            for p in probes:
                if "edit" in p:
                    file = root / p["file"]
                    source = files[p["file"]]
                    file.write_text(edited(source, p["edit"]))
                    verify(binary, root, entry, [p])
                    file.write_text(source)
            print(f"{project}: {len(probes)} probes verified", flush=True)


if __name__ == "__main__":
    main()
