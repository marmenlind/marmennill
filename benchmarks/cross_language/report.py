"""Published tables are generated from the same raw results as local runs."""
import re

from workload import STEADY, language_id
from run_benchmarks import percentile


def latency_ms(rows):
    samples = {"steady": [], "dirty": []}
    for row in rows:
        # A dirty probe sends two requests. Each reply has its own clock and verdict.
        replies = row["replies"]
        phase = "dirty" if len(replies) == 2 else "steady"
        samples[phase].extend(r["ms"] for r in replies if r["method"] in STEADY and r["hit"])
    return {k: dict(n=len(v), p50=percentile(v, .5), p95=percentile(v, .95))
            for k, v in samples.items()}


def best_indices(values, higher=False):
    valid = [v for v in values if v is not None]
    if not valid:
        return set()
    target = max(valid) if higher else min(valid)
    return {i for i, v in enumerate(values) if v is not None and abs(v - target) <= 1e-9}


def bold_if(text, win):
    return f"**{text}**" if win and text is not None and text != "—" else text


def markdown(report):
    lines = []
    languages = {"python": "Python", "go": "Go", "zig": "Zig", "rust": "Rust",
                 "typescript": "TypeScript", "crystal": "Crystal"}

    def row(*values):
        lines.append("| " + " | ".join("—" if x is None else str(x) for x in values) + " |")

    def table(columns, aligns):
        if lines:
            lines.append("")
        row(*columns)
        row(*aligns)

    items = list(report["projects"].items())
    datas = [d for _, d in items]

    table(("Language", "Project", "Commit", "Files", "Nonblank LOC", "Total LOC"),
          (":---", ":---", ":---", "---:", "---:", "---:"))
    for language, data in items:
        repo, sha = data["project"], data["sha"]
        row(languages[language_id(language)], f"[{repo}](https://github.com/{repo}/tree/{sha})", f"`{sha}`",
            f'{data["files"]:,}', f'{data["nonblank"]:,}', f'{data["total"]:,}')

    def project(data):
        return data["project"].split("/")[-1]

    verified_all = [latency_ms(d["cold"]["probes"]) for d in datas]
    win_cnav = best_indices([d["cold"]["first_ms"] for d in datas])
    win_cana = best_indices([d["cold"]["analysis_ms"] for d in datas])
    win_wnav = best_indices([d["warm"]["first_ms"] for d in datas])
    win_wrdy = best_indices([d["warm"]["ready_ms"] for d in datas])
    win_sp50 = best_indices([v["steady"]["p50"] if v["steady"]["n"] else None for v in verified_all])
    win_sp95 = best_indices([v["steady"]["p95"] if v["steady"]["n"] else None for v in verified_all])
    win_dp50 = best_indices([v["dirty"]["p50"] if v["dirty"]["n"] else None for v in verified_all])
    win_dp95 = best_indices([v["dirty"]["p95"] if v["dirty"]["n"] else None for v in verified_all])
    win_par = best_indices([d["cold"]["parent_mb"] for d in datas])
    win_ptree = best_indices([d["cold"]["peak_tree_mb"] for d in datas])

    table(("Server", "Project", "Cold first nav ms", "Cold analysis s", "Warm first nav ms", "Warm ready ms",
           "Steady p50 ms", "Steady p95 ms", "Dirty p50 ms", "Dirty p95 ms", "Steady parent MB", "Peak tree MB"),
          (":---", ":---", *(["---:"] * 10)))
    for idx, (data, verified) in enumerate(zip(datas, verified_all)):
        cold, warm = data["cold"], data["warm"]

        def nav(session):
            ms = session["first_ms"]
            return f"{ms:,.2f}" if ms is not None else "miss"

        def q_val(phase, key):
            t = verified[phase]
            return f'{t[key]:,.2f}' if t["n"] else None

        row(
            data["server"],
            project(data),
            bold_if(nav(cold), idx in win_cnav),
            bold_if(f'{cold["analysis_ms"]/1000:,.3f}', idx in win_cana),
            bold_if(nav(warm), idx in win_wnav),
            bold_if(f'{warm["ready_ms"]:,.2f}', idx in win_wrdy),
            bold_if(q_val("steady", "p50"), idx in win_sp50),
            bold_if(q_val("steady", "p95"), idx in win_sp95),
            bold_if(q_val("dirty", "p50"), idx in win_dp50),
            bold_if(q_val("dirty", "p95"), idx in win_dp95),
            bold_if(f'{cold["parent_mb"]:,.1f}', idx in win_par),
            bold_if(f'{cold["peak_tree_mb"]:,.1f}', idx in win_ptree),
        )

    mem_keys = ("tree_mb", "peak_parent_mb", "peak_child_mb", "peak_children_mb", "peak_tree_mb")
    mem_wins = {k: best_indices([d["cold"][k] for d in datas]) for k in mem_keys}
    table(("Server", "Project", "Steady tree MB", "Peak parent MB", "Peak single child MB",
           "Peak children MB", "Peak tree MB"),
          (":---", ":---", *(["---:"] * 5)))
    for idx, data in enumerate(datas):
        cold = data["cold"]
        row(
            data["server"],
            project(data),
            *(bold_if(f"{cold[k]:,.1f}", idx in mem_wins[k]) for k in mem_keys),
        )

    table(("Server", "Project", "Definition", "Hover", "Type definition", "References",
           "Completion", "Rename", "Dirty pairs", "Total"),
          (":---", ":---", *(["---:"] * 8)))
    counts = dict(definition=6, hover=6, typeDefinition=4, references=4, completion=4, rename=2, dirty=4)
    win_hits = best_indices([d["cold"]["hits"] for d in datas], higher=True)
    for idx, data in enumerate(datas):
        cold = data["cold"]
        row(
            data["server"],
            project(data),
            *(f'{cold["accuracy"][m]}/{n}' for m, n in counts.items()),
            bold_if(f'{cold["hits"]}/30', idx in win_hits),
        )

    win_diag = best_indices([d["warm"]["diagnostic"]["ms"] if d["warm"]["diagnostic"] else None for d in datas])
    disk_totals = [
        report["bytes"][d["server"]] + (report["bytes"]["node"] if d["server"] in ("pyright", "typescript-language-server") else 0)
        for d in datas
    ]
    win_disk = best_indices(disk_totals)
    table(("Server", "Project", "Type error ms", "Call hierarchy", "Type hierarchy", "Implementation",
           "Import fix", "Import completion", "Extract function", "Disk MB"),
          (":---", ":---", "---:", *( [":---:"] * 6 ), "---:"))
    for idx, data in enumerate(datas):
        providers = data["cold"]["providers"]
        error = data["warm"]["diagnostic"]
        actions = data["warm"]["actions"]
        server = data["server"]
        size = f'{report["bytes"][server] / 1e6:,.1f}'
        if server in ("pyright", "typescript-language-server"):
            size += f' + {report["bytes"]["node"] / 1e6:,.1f} Node'

        def offered(key, pattern):
            titles = actions[key]
            if isinstance(titles, dict):
                return "error"
            return "yes" if any(re.search(pattern, title, re.I) for title in titles) else None

        err_s = f'{error["ms"]:,.2f}' if error else None
        row(
            server,
            project(data),
            bold_if(err_s, idx in win_diag),
            *("yes" if k in providers else None for k in ("callHierarchy", "typeHierarchy", "implementation")),
            offered("quickfix", r"^(add import|import )"),
            "yes" if actions["completion_edit"] else None,
            offered("extract", r"extract .*function"),
            bold_if(size, idx in win_disk),
        )
    return "\n".join(lines)
