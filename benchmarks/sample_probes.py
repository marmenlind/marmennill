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


def valid_crystal_assign_line(line):
    stripped = line.strip()
    if not stripped or stripped.startswith("#") or any(q in line for q in ('"', "'", "`", "<<", "%")):
        return False
    return bool(re.match(r"^[ \t]*@?[a-z_]\w*\s+=\s+[^=>\s]", line))


class Facts:
    """Combine instantiations at the same token before drawing any samples."""
    def __init__(self, root, rows):
        self.root = root
        self.lines = {str(f.relative_to(root)): f.read_text(encoding="utf-8").splitlines()
                      for f in (root / "src").rglob("*.cr")}
        self.types = defaultdict(set)
        self.defs = defaultdict(set)
        self.decls = defaultdict(set)
        self.local = defaultdict(set)
        self.project = defaultdict(set)
        self.tokens = {}
        self.assignments = set()
        self.impl_types = []
        self.impl_methods = []
        self.sig_args = []
        self.syntax_decls = defaultdict(list)
        self.nested_tokens = []
        self.negatives = []
        invalid = set()
        for row in rows:
            kind = row["kind"]
            at = tuple(row["at"] or ())
            if not at or at[0] not in self.lines:
                continue
            if kind == "impl_type":
                self.impl_types.append(row)
                continue
            if kind == "impl_method":
                self.impl_methods.append(row)
                continue
            if kind == "sig_arg":
                self.sig_args.append(row)
                continue
            if kind == "decl":
                self.syntax_decls[at[0]].append(row)
                continue
            if kind == "nested_token":
                self.nested_tokens.append(row)
                continue
            if kind == "negative":
                self.negatives.append(row)
                continue
            name = row["name"]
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
                if group == "cross" and len(defs) == 1:
                    dest = next(iter(defs))
                    if dest[0] in self.lines and self.token(dest, name):
                        dest_line = self.line(dest)
                        if re.match(r"^\s*(?:private\s+|protected\s+)?def\s+(?:self\.)?" + re.escape(name) + r"\b", dest_line):
                            yield probe("crossDirty", at, name, "cross_shift",
                                        [f"{dest[0]}:{dest[1] + 2}"],
                                        query_method="definition",
                                        target_file=dest[0],
                                        target_edit={"before": dest[1], "text": "# benchmark\n# cross-shift"})
                            if len(name) >= 5 and re.fullmatch(r"[a-z_][a-z0-9_]*", name):
                                bad_name = name[:-1] + ("x" if name[-1] != "x" else "z")
                                if line.count(name) == 1:
                                    yield probe("codeAction", at, bad_name, "typo",
                                                {"kind": "typo", "fixed": name, "bad": bad_name},
                                                edit={"replace_line": ln, "old": name, "new": bad_name})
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
            previous = self.lines[file][ln-2].rstrip() if ln >= 2 else ""
            continued = previous.endswith((",", "(", "[", "{", "=", "||", "&&", "\\", ":"))
            if (kind in ("local", "parameter", "ivar") and not prefix.strip() and
                    line[col-1:].startswith(name + ".") and not continued):
                yield probe("hover", (file, ln+1, col), "bench_tmp", "insert", t,
                            edit={"before": ln, "text": f"bench_tmp = {name}\nbench_tmp"})
                m = re.match(r"([a-z_]\w*[?!]?)", line[col - 1 + len(name) + 1:])
                if m and (file, ln, col + len(name) + 1) in self.tokens:
                    tok = self.tokens[(file, ln, col + len(name) + 1)]
                    if tok[0] == "call" and tok[1] == m.group(1) and self.defs[(file, ln, col + len(name) + 1)]:
                        yield probe("broken", (file, ln, col + len(name) + 1), "", "trailing_dot",
                                    m.group(1), query_method="completion",
                                    edit={"before": ln, "text": f"{name}."})
            if kind in ("local", "parameter", "ivar", "call") and re.match(r"\s*[@a-z]", line):
                method = "definition" if kind == "call" and defs else "hover"
                shifted_defs = [(f, dln + 2 if f == file and dln >= ln else dln, dcol) for f, dln, dcol in defs]
                yield probe(method, (file, ln+2, col), name, "shift", anchors(shifted_defs) if method == "definition" else t,
                            edit={"before": ln, "text": "# benchmark\n# shifted"})
                yield probe("broken", at, name, "broken_file",
                            anchors(defs) if method == "definition" else t,
                            query_method=method,
                            edit={"append": "\ndef __bench_broken(\n"})

        for (scope, name), sites in sorted(self.local.items()):
            first = min(sites)
            if len(sites) >= 2 and self.binding(first, name) and first[1] > scope[1]:
                yield from ranges(first, name, "local", sites)
                yield probe("documentHighlight", first, name, "local",
                            [[s[1], s[2]] for s in sorted(sites)])
        for (dest, name), sites in sorted(self.project.items()):
            if len({s[0] for s in sites}) > 1:
                yield from ranges(dest, name, "project", sites)

        seen_impl_types = set()
        for row in self.impl_types:
            f, ln, col = row["at"]
            short = row["name"].split("::")[-1]
            line = self.lines[f][ln - 1]
            m = re.search(r"(?:abstract\s+)?(?:class|struct|module)\s+(?:\w+::)*(" + re.escape(short) + r")\b", line)
            if not m:
                continue
            key = (f, ln, m.start(1) + 1, short)
            if key in seen_impl_types:
                continue
            seen_impl_types.add(key)
            groups = [anchors([tuple(d) for d in g]) for g in row["groups"]]
            groups = [g for g in groups if g]
            if groups:
                yield probe("implementation", (f, ln, m.start(1) + 1), short, "type", groups)

        seen_impl_methods = set()
        for row in self.impl_methods:
            at = tuple(row["at"])
            name = row["name"]
            if not self.token(at, name) or at in seen_impl_methods:
                continue
            seen_impl_methods.add(at)
            targets = anchors([tuple(d) for d in row["definitions"]])
            if targets:
                yield probe("implementation", at, name, "method", [[t] for t in targets])
                owner = row.get("owner", "")
                if owner and not row.get("generic") and re.fullmatch(r"[A-Z]\w*(?:::[A-Z]\w*)*", owner):
                    f = at[0]
                    header_is_class = any(
                        d["decl_kind"] == "class" and d["name"] == owner.split("::")[-1] and d.get("abstract")
                        for d in self.syntax_decls.get(f, [])
                    )
                    if header_is_class:
                        stub = f"\nclass __BenchStubImpl < {owner}\nend\n"
                        yield probe("codeAction", (f, len(self.lines[f]) + 2, 1), "", "abstract_stub",
                                    {"kind": "abstract_stub", "method": name, "owner": owner},
                                    edit={"append": stub})

        seen_sig = set()
        for row in self.sig_args:
            at = tuple(row["at"])
            call_at = tuple(row["call_at"])
            name = row["name"]
            if not re.fullmatch(r"[a-z_]\w*[?!]?", name):
                continue
            line = self.lines[call_at[0]][call_at[1] - 1]
            if not line.startswith(f"{name}(", call_at[2] - 1):
                continue
            if at in seen_sig or at[2] <= call_at[2] + len(name):
                continue
            seen_sig.add(at)
            grp = "later" if row["arg_index"] >= 1 else "first"
            yield probe("signatureHelp", at, "", grp,
                        {"callee": name, "arg_index": row["arg_index"], "params": row["params"]})

        name_counts = defaultdict(set)
        for f, decls in self.syntax_decls.items():
            for d in decls:
                if re.fullmatch(r"[A-Za-z_]\w*[?!]?", d["name"]):
                    name_counts[d["name"]].add(f"{f}:{d['at'][1]}")

        for f, decls in sorted(self.syntax_decls.items()):
            valid_decls = [d for d in decls if re.fullmatch(r"[A-Za-z_]\w*[?!]?", d["name"]) and not d.get("abstract")]
            if len(valid_decls) >= 3:
                step = max(1, len(valid_decls) // 5)
                picked = valid_decls[::step][:5]
                expect_syms = [{"name": d["name"], "line": d["at"][1], "kind": d["decl_kind"]} for d in picked]
                yield probe("documentSymbol", (f, 1, 1), "", "file", expect_syms)
            multi_blocks = [d for d in decls if d["end_line"] - d["at"][1] >= 3]
            if len(multi_blocks) >= 2:
                picked_blocks = [[d["at"][1], d["end_line"]] for d in multi_blocks[:4]]
                yield probe("foldingRange", (f, 1, 1), "", "file", picked_blocks)
            decl_tokens = []
            for d in valid_decls:
                d_ln, d_col = d["at"][1], d["at"][2]
                d_name = d["name"]
                d_line = self.lines[f][d_ln - 1]
                if d["decl_kind"] == "def" and d_line.startswith(d_name, d_col - 1):
                    decl_tokens.append((d_ln, d_col, len(d_name)))
                elif d["decl_kind"] in ("class", "struct", "module", "enum"):
                    m_decl = re.search(r"(?:abstract\s+)?(?:class|struct|module|enum)\s+(?:\w+::)*(" + re.escape(d_name) + r")\b", d_line)
                    if m_decl:
                        decl_tokens.append((d_ln, m_decl.start(1) + 1, len(d_name)))
            if len(decl_tokens) >= 3:
                step = max(1, len(decl_tokens) // 4)
                yield probe("semanticTokens", (f, 1, 1), "", "file",
                            [list(t) for t in decl_tokens[::step][:4]])
            for d in valid_decls:
                if len(d["name"]) >= 6 and len(name_counts[d["name"]]) <= 3 and d["decl_kind"] in ("class", "struct", "module", "enum"):
                    yield probe("workspaceSymbol", tuple(d["at"]), "", d["decl_kind"],
                                sorted(name_counts[d["name"]]), query=d["name"])
            assign_lines = [i + 1 for i, l in enumerate(self.lines[f]) if valid_crystal_assign_line(l)]
            if len(assign_lines) >= 2:
                target_ln = assign_lines[0]
                old_line = self.lines[f][target_ln - 1]
                dirty_line = re.sub(r"(\s+)=(\s+)", "   =   ", old_line, count=1)
                if dirty_line != old_line:
                    yield probe("formatting", (f, 1, 1), "", "file",
                                {"dirty_line": target_ln},
                                edit={"replace_line": target_ln, "old": old_line, "new": dirty_line})
            def_blocks = [d for d in decls if d["decl_kind"] == "def" and 3 <= d["end_line"] - d["at"][1] <= 30]
            for db in def_blocks:
                inside = [ln for ln in assign_lines if db["at"][1] < ln < db["end_line"]]
                above = [ln for ln in assign_lines if ln < db["at"][1]]
                below = [ln for ln in assign_lines if ln > db["end_line"]]
                outside = above or below
                if inside and outside:
                    in_ln, out_ln = inside[0], outside[0]
                    old_in, old_out = self.lines[f][in_ln - 1], self.lines[f][out_ln - 1]
                    dirty_in = re.sub(r"(\s+)=(\s+)", "   =   ", old_in, count=1)
                    dirty_out = re.sub(r"(\s+)=(\s+)", "   =   ", old_out, count=1)
                    if dirty_in != old_in and dirty_out != old_out:
                        yield probe("rangeFormatting", (f, db["at"][1], 1), "", "def",
                                    {"start_line": db["at"][1], "end_line": db["end_line"],
                                     "inside_line": in_ln, "outside_line": out_ln, "outside_dirty": dirty_out},
                                    edit={"replace_lines": [
                                        {"line": in_ln, "old": old_in, "new": dirty_in},
                                        {"line": out_ln, "old": old_out, "new": dirty_out},
                                    ]})
                        break

        seen_nested = set()
        for row in self.nested_tokens:
            at = tuple(row["at"])
            name = row["name"]
            if at in seen_nested or not self.token(at, name):
                continue
            seen_nested.add(at)
            yield probe("selectionRange", at, name, "nested", {"min_depth": 3})

        seen_neg = set()
        for row in self.negatives:
            at = tuple(row["at"])
            if at in seen_neg:
                continue
            seen_neg.add(at)
            yield probe("negative", at, "", row["group"], None)

    def diagnostic_scenarios(self, seed=SEED):
        rng = random.Random(seed + 1)
        files = sorted(self.lines)
        rng.shuffle(files)
        syntax_file = next((f for f in files if len(self.lines[f]) >= 10), files[0])
        syntax_scenario = {
            "file": syntax_file,
            "line": len(self.lines[syntax_file]) + 1,
            "edit": {"append": "\ndef __bench_syntax_broken(\n"},
        }
        type_candidates = []
        for row in self.sig_args:
            if row["arg_index"] != 0:
                continue
            rests = [r for r in row.get("restrictions") or [] if r]
            if not rests or len(set(rests)) != 1:
                continue
            r = rests[0]
            if r not in ("String", "Int32", "Int64", "Bool"):
                continue
            at = tuple(row["at"])
            call_at = tuple(row["call_at"])
            name = row["name"]
            line = self.lines[call_at[0]][call_at[1] - 1]
            if not line.startswith(f"{name}(", call_at[2] - 1):
                continue
            m = re.match(r"([^,()]+)", line[at[2] - 1:])
            if not m:
                continue
            old_arg = m.group(1).strip()
            if not old_arg or any(ch in old_arg for ch in ('"', "'", ":", "{", "}", "[", "]", "*")):
                continue
            bad_arg = "12345" if r == "String" else '"__bench_type_error__"'
            old_call = f"{name}({old_arg}"
            bad_call = f"{name}({bad_arg}"
            if line.count(old_call) == 1:
                type_candidates.append({
                    "file": call_at[0],
                    "line": call_at[1],
                    "old": old_call,
                    "bad": bad_call,
                    "restriction": r,
                })
        type_candidates.sort(key=lambda c: (c["file"], c["line"], c["old"]))
        rng.shuffle(type_candidates)
        save_file = next((f for f in files if f != syntax_file and len(self.lines[f]) >= 5), syntax_file)
        return {
            "syntax_error": syntax_scenario,
            "type_error_candidates": type_candidates[:15],
            "save_file": save_file,
        }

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
        bucket = "dirty" if ("edit" in p and p["method"] in ("hover", "definition")) else p["method"]
        pools[bucket].append(p)

    def draw(feature, *, allow_short=False, **quotas):
        pool = sorted(pools[feature], key=lambda p: (p["file"], p["line"], p["column"], p["symbol"], p["group"]))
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
            if strict and not allow_short and (feature in ("references", "rename", "dirty") or len(left) < missing):
                raise ValueError(f"{feature} insufficient candidates: {quotas} ({len(pool)} available)")
            chosen.extend(left[:missing])
        return chosen

    def draw_distinct_files(feature, count, **quotas):
        pool = sorted(pools[feature], key=lambda p: (p["file"], p["line"], p["column"], p["symbol"], p["group"]))
        rng.shuffle(pool)
        chosen, seen_files, left = [], set(), []
        for p in pool:
            if quotas and quotas.get(p["group"], 0) == 0:
                left.append(p)
                continue
            if p["file"] in seen_files:
                left.append(p)
                continue
            chosen.append(p)
            seen_files.add(p["file"])
            if quotas:
                quotas[p["group"]] -= 1
            if len(chosen) == count:
                return chosen
        for p in left:
            if len(chosen) == count:
                break
            chosen.append(p)
        return chosen

    renames = draw("rename", project=8, local=7)
    prepare_renames = [
        dict(method="prepareRename", file=p["file"], line=p["line"], column=p["column"],
             symbol=p["symbol"], group=p["group"], expect=[p["line"], p["column"], len(p["symbol"])])
        for p in renames
    ]
    neg_raw = draw("negative", allow_short=True, comment=3, string=3, number=2, blank=2)
    neg_methods = ("definition", "hover", "typeDefinition", "references", "prepareRename")
    negatives = [dict(p, query_method=neg_methods[i % len(neg_methods)]) for i, p in enumerate(neg_raw)]

    steady = [
        *draw("definition", cross=10, path=8, external=7, dispatch=5, shorthand=5),
        *draw("typeDefinition", local=7, parameter=6, ivar=6, call=6),
        *draw("implementation", allow_short=True, type=5, method=5),
        *draw("hover", local=9, parameter=9, ivar=8, call=9),
        *draw("references", project=10, local=10),
        *draw("completion", dot=25),
        *renames,
        *prepare_renames,
        *draw("inlayHint", assignment=15),
        *draw("signatureHelp", allow_short=True, first=8, later=7),
        *draw_distinct_files("documentSymbol", 10),
        *draw_distinct_files("workspaceSymbol", 10),
        *draw_distinct_files("documentHighlight", 10),
        *draw_distinct_files("semanticTokens", 5),
        *draw_distinct_files("foldingRange", 5),
        *draw_distinct_files("selectionRange", 10),
        *negatives,
    ]
    rng.shuffle(steady)

    mutating = [
        *draw("dirty", insert=14, shift=6),
        *draw("broken", allow_short=True, trailing_dot=5, broken_file=5),
        *draw("crossDirty", allow_short=True, cross_shift=4),
        *draw_distinct_files("formatting", 5),
        *draw_distinct_files("rangeFormatting", 5),
        *draw("codeAction", allow_short=True, typo=2, abstract_stub=2),
    ]
    return steady + mutating


def verify_type_error_candidate(root, main, candidate):
    with tempfile.TemporaryDirectory() as where:
        copy = workspace(root, Path(where) / "project")
        file = copy / candidate["file"]
        lines = file.read_text(encoding="utf-8").splitlines(keepends=True)
        idx = candidate["line"] - 1
        if lines[idx].count(candidate["old"]) != 1:
            return False
        lines[idx] = lines[idx].replace(candidate["old"], candidate["bad"], 1)
        file.unlink()
        file.write_text("".join(lines), encoding="utf-8")
        proc = subprocess.run(["crystal", "build", "--no-codegen", main], cwd=copy,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        if proc.returncode == 0:
            return False
        err = proc.stderr + proc.stdout
        if "Syntax error" in err:
            return False
        return f"{candidate['file']}:{candidate['line']}" in err


def pick_scenarios(facts, root, main, seed=SEED):
    raw = facts.diagnostic_scenarios(seed)
    chosen_type_err = None
    for cand in raw["type_error_candidates"]:
        if verify_type_error_candidate(root, main, cand):
            chosen_type_err = {k: cand[k] for k in ("file", "line", "old", "bad")}
            break
    return {
        "syntax_error": raw["syntax_error"],
        "type_error": chosen_type_err,
        "save_file": raw["save_file"],
    }


def compile_edits(binary, root, main, probes, jobs=1):
    """Check inserted types and shifted targets in separately compiled copies."""
    def check(p):
        with tempfile.TemporaryDirectory() as where:
            copy = workspace(root, Path(where) / "project")
            file = copy / p["file"]
            body = edited(file.read_text(encoding="utf-8"), p["edit"])
            file.unlink()
            file.write_text(body, encoding="utf-8")
            at = p["file"], p["line"], p["column"]
            rows = (r for r in extract(binary, copy, main) if tuple(r["at"] or ()) == at)
            facts = Facts(copy, rows)
            if at not in facts.tokens or facts.tokens[at][1] != p["symbol"]:
                raise ValueError(f"Missing edited token at {at}")
            expected = anchors(facts.defs[at]) if p["method"] == "definition" else facts.concrete(at)
            if not expected:
                raise ValueError(f"No compiler answer at {at}")
            return dict(p, expect=expected)

    dirty = [p for p in probes if "edit" in p and p["method"] in ("hover", "definition")]
    with ThreadPoolExecutor(max_workers=jobs) as pool:
        return list(pool.map(check, dirty))


def draw_suite(binary, project, root, facts, seed, jobs=1):
    probes = sample(facts, seed, strict=project.pinned)
    if not probes:
        raise ValueError(f"{project.name}: no typed src/ candidates. Try --main with a driver.")
    if not project.pinned:
        edits = compile_edits(binary, root, project.main, probes, jobs)
        edit_iter = iter(edits)
        probes = [next(edit_iter) if ("edit" in p and p["method"] in ("hover", "definition")) else p for p in probes]
    scenarios = pick_scenarios(facts, root, project.main, seed)
    env = project.envelope(seed, probes)
    env["scenarios"] = scenarios
    return env


def write_suite(path, data):
    meta = {k: v for k, v in data.items() if k != "probes"}
    lines = ",\n    ".join(map(json.dumps, data["probes"]))
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(meta, indent=2)[:-2] + ',\n  "probes": [\n    ' + lines + '\n  ]\n}\n', encoding="utf-8")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--seed", type=int, default=SEED)
    parser.add_argument("--jobs", type=int, default=1)
    parser.add_argument("--check", action="store_true", help="fail if saved fixtures differ from the draw")
    project_arguments(parser, sampling=True)
    args = parser.parse_args()
    selected = list(projects(parser, args, sampling=True))
    with tempfile.TemporaryDirectory() as temp:
        binary = compiler(Path(temp))
        for project in selected:
            with tempfile.TemporaryDirectory() as work:
                root = project.compiler_workspace(Path(work) / project.source.name)
                facts = Facts(root, extract(binary, root, project.main))
                data = draw_suite(binary, project, root, facts, args.seed, args.jobs)
            if args.check:
                saved = read_suite(project.probes)
                if saved != data:
                    raise SystemExit(f"{project.probes} differs from seeded draw")
                print(f"{project.name}: ok ({len(data['probes'])} probes)")
            else:
                write_suite(project.probes, data)
                print(f"{project.name}: wrote {len(data['probes'])} probes to {project.probes}")


if __name__ == "__main__":
    main()
