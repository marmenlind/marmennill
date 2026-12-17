#!/usr/bin/env python3
"""Sample only compiler facts and source text. No language server is involved."""
import argparse
import json
import os
import random
import re
import subprocess
import tempfile
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from probe import HERE, edited, read_suite
from projects import SEED, project_arguments, projects, workspace


def compiler(temp):
    if binary := os.environ.get("BENCHMARK_FACTS"):
        return Path(binary).resolve()
    binary = temp / "facts"
    subprocess.run(["crystal", "build", HERE / "compiler_facts.cr", "--no-debug", "-o", binary], check=True)
    return binary


def extract(binary, root, main):
    env = dict(os.environ, CRYSTAL_PATH=subprocess.check_output(
        ["crystal", "env", "CRYSTAL_PATH"], text=True).strip())
    with subprocess.Popen([binary, main], cwd=root, env=env, stdout=subprocess.PIPE) as proc:
        for line in proc.stdout:
            yield json.loads(line)
        if proc.wait():
            raise RuntimeError(f"Compilation failed in {root}")


def anchors(locations):
    return sorted({f"{f}:{line}" for f, line, _ in locations})


class Facts:
    """Combine instantiations at the same token before drawing any samples."""
    def __init__(self, root, rows):
        self.lines = {str(f.relative_to(root)): f.read_text().splitlines() for f in (root / "src").rglob("*.cr")}
        self.types = defaultdict(set)
        self.defs = defaultdict(set)
        self.decls = defaultdict(set)
        self.local = defaultdict(set)
        self.project = defaultdict(set)
        self.tokens = {}
        self.assignments = set()
        invalid = set()
        for row in rows:
            at = tuple(row["at"] or ())
            if not at or at[0] not in self.lines:
                continue
            name, kind = row["name"], row["kind"]
            scope = tuple(row["scope"] or ())
            if kind == "assign":
                if row["rhs"] != "new":
                    self.assignments.add(at)
                continue
            valid = self.token(at, name)
            definitions = set(map(tuple, row["definitions"] or []))
            for dest in definitions:
                if dest[0] not in self.lines:
                    continue
                if kind == "call":
                    if not valid or not self.token(dest, name):
                        invalid.add(dest)
                    else:
                        self.project[dest, name].add(at)
                elif kind == "path" and len(definitions) == 1 and valid:
                    f, ln, col = dest
                    match = re.match(r"(?:abstract\s+)?(?:class|struct)\s+(?:\w+::)*(" + re.escape(name) + r")\b",
                                     self.line(dest)[col-1:])
                    if match:
                        self.project[(f, ln, col + match.start(1)), name].add(at)
            if not valid or name in {"self", "_", "super", "previous_def"}:
                continue
            if kind in ("parameter", "local") and scope and scope[0] == at[0]:
                self.local[scope, name].add(at)
            if row["type"]:
                self.types[at].add(row["type"])
            self.defs[at].update(definitions)
            self.decls[at].update(tuple(d) for d in row["declarations"] or [] if d[0].startswith(("src/", "lib/")))
            token = kind, name, scope
            self.tokens[at] = min(self.tokens.get(at, token), token)
        self.project = {k: v | {k[0]} for k, v in self.project.items() if k[0] not in invalid}

    def line(self, at):
        return self.lines[at[0]][at[1]-1]

    def token(self, at, name):
        if not re.fullmatch(r"@?[A-Za-z_]\w*[?!]?", name):
            return False
        i = at[2] - 1
        line = self.line(at)
        return (i >= 0 and line.startswith(name, i) and
                not re.search(r"[\w@]$", line[:i]) and not re.match(r"\w", line[i+len(name):]))

    def concrete(self, at):
        types = self.types[at]
        if len(types) == 1:
            t, = types
            if t not in ("Nil", "NoReturn", "Void") and not t.endswith(".class") and len(t) <= 150:
                return t

    def candidates(self):
        for at, (kind, name, scope) in sorted(self.tokens.items()):
            file, ln, col = at
            line = self.line(at)
            prefix = line[:col-1]
            defs = self.defs[at]
            if kind == "path" and defs:
                yield probe("definition", at, name, "path", anchors(defs))
            if kind == "call" and defs:
                if prefix.endswith("&."):
                    group = "shorthand"
                elif len(defs) > 1:
                    group = "dispatch"
                elif any(d[0].startswith(("@crystal/", "lib/")) for d in defs):
                    group = "external"
                elif any(d[0] != file for d in defs):
                    group = "cross"
                else:
                    group = "same"
                yield probe("definition", at, name, group, anchors(defs))
                if prefix.endswith(".") and not prefix.endswith(("&.", "..")):
                    yield probe("completion", at, name, "dot", name)
            if kind == "path":
                continue
            if self.decls[at]:
                yield probe("typeDefinition", at, name, kind, anchors(self.decls[at]))
            t = self.concrete(at)
            if not t:
                continue
            yield probe("hover", at, name, kind, t)
            if not scope or scope[0] != file or ln <= scope[1]:
                continue
            if kind == "local" and at in self.assignments and self.binding(at, name):
                yield probe("inlayHint", at, name, "assignment", t)
            # Insert before a statement starting with an existing receiver read.
            previous = self.lines[file][ln-2].rstrip()
            continued = previous.endswith((",", "(", "[", "{", "=", "||", "&&", "\\", ":"))
            if (kind in ("local", "parameter", "ivar") and not prefix.strip() and
                    line[col-1:].startswith(name + ".") and not continued):
                yield probe("hover", (file, ln+1, col), "bench_tmp", "insert", t,
                            edit={"before": ln, "text": f"bench_tmp = {name}\nbench_tmp"})
            if kind in ("local", "parameter", "ivar", "call") and re.match(r"\s*[@a-z]", line):
                method = "definition" if kind == "call" and defs else "hover"
                yield probe(method, (file, ln+2, col), name, "shift", anchors(defs) if method == "definition" else t,
                            edit={"before": ln, "text": "# benchmark\n# shifted"})
        for (scope, name), sites in sorted(self.local.items()):
            first = min(sites)
            if len(sites) >= 2 and self.binding(first, name) and first[1] > scope[1]:
                yield from ranges(first, name, "local", sites)
        for (dest, name), sites in sorted(self.project.items()):
            if len({s[0] for s in sites}) > 1:
                yield from ranges(dest, name, "project", sites)

    def binding(self, at, name):
        return re.match(r"^\s*" + re.escape(name) + r"\s*=(?!=|>)", self.line(at)) and not self.line(at)[:at[2]-1].strip()


def probe(method, at, symbol, group, expect, **extra):
    return dict(method=method, file=at[0], line=at[1], column=at[2], symbol=symbol,
                group=group, expect=expect, **extra)


def ranges(at, name, group, sites):
    for method in ("references", "rename"):
        yield probe(method, at, name, group, list(map(list, sorted(sites))))


def sample(facts, seed=SEED, *, strict=True):
    rng = random.Random(seed)
    pools = defaultdict(list)
    for p in facts.candidates():
        pools["dirty" if "edit" in p else p["method"]].append(p)

    def draw(feature, **quotas):
        pool = sorted(pools[feature], key=lambda p: (p["file"], p["line"], p["column"], p["symbol"]))
        rng.shuffle(pool)
        chosen, left = [], []
        for p in pool:
            if quotas.get(p["group"], 0):
                chosen.append(p)
                quotas[p["group"]] -= 1
            else:
                left.append(p)
        missing = sum(quotas.values())
        if missing:
            if strict and (feature in ("references", "rename", "dirty") or len(left) < missing):
                raise ValueError(f"{feature} insufficient candidates: {quotas} ({len(pool)} available)")
            chosen.extend(left[:missing])
        return chosen

    steady = [
        *draw("definition", cross=10, path=8, external=7, dispatch=5, shorthand=5),
        *draw("typeDefinition", local=7, parameter=6, ivar=6, call=6),
        *draw("hover", local=9, parameter=9, ivar=8, call=9),
        *draw("references", project=10, local=10),
        *draw("completion", dot=25),
        *draw("rename", project=8, local=7),
        *draw("inlayHint", assignment=15),
    ]
    rng.shuffle(steady)
    return steady + draw("dirty", insert=14, shift=6)


def compile_edits(binary, root, main, probes, jobs=1):
    """Check inserted types and shifted targets in separately compiled copies."""
    def check(p):
        with tempfile.TemporaryDirectory() as where:
            copy = workspace(root, Path(where) / "project")
            file = copy / p["file"]
            body = edited(file.read_text(), p["edit"])
            file.unlink()
            file.write_text(body)
            at = p["file"], p["line"], p["column"]
            rows = (r for r in extract(binary, copy, main) if tuple(r["at"] or ()) == at)
            facts = Facts(copy, rows)
            if at not in facts.tokens or facts.tokens[at][1] != p["symbol"]:
                raise ValueError(f"Missing edited token at {at}")
            expected = anchors(facts.defs[at]) if p["method"] == "definition" else facts.concrete(at)
            if not expected:
                raise ValueError(f"No compiler answer at {at}")
            return dict(p, expect=expected)

    with ThreadPoolExecutor(max_workers=jobs) as pool:
        return list(pool.map(check, (p for p in probes if "edit" in p)))


def draw_suite(binary, project, root, facts, seed, jobs=1):
    probes = sample(facts, seed, strict=project.pinned)
    if not probes:
        raise ValueError(f"{project.name}: no typed src/ candidates. Try --main with a driver.")
    if not project.pinned:
        # Edits can move declarations in the same file. Use the edited compiler answer.
        edits = compile_edits(binary, root, project.main, probes, jobs)
        probes = [p for p in probes if "edit" not in p] + edits
    return project.envelope(seed, probes)


def write_suite(path, data):
    # Keep one probe per line so changes to the draw are easy to review.
    meta = {k: v for k, v in data.items() if k != "probes"}
    lines = ",\n    ".join(map(json.dumps, data["probes"]))
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(meta, indent=2)[:-2] + ',\n  "probes": [\n    ' + lines + '\n  ]\n}\n')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    project_arguments(parser, sampling=True)
    parser.add_argument("--check", action="store_true", help="compare regenerated suites without writing")
    parser.add_argument("--seed", type=int, default=SEED)
    args = parser.parse_args()
    selected = list(projects(parser, args, sampling=True))
    with tempfile.TemporaryDirectory() as temp:
        binary = compiler(Path(temp))
        for project in selected:
            root = project.compiler_workspace(Path(temp) / project.source.name)
            facts = Facts(root, extract(binary, root, project.main))
            data = draw_suite(binary, project, root, facts, args.seed)
            if args.check:
                if read_suite(project.probes) != data:
                    parser.error(f"{project.probes} differs from the seeded compiler sample or provenance")
            else:
                write_suite(project.probes, data)
            print(f"{project.name}: {data['probe_count']} probes {'matched' if args.check else 'written'}",
                  flush=True)


if __name__ == "__main__":
    main()
