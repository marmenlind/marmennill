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


def markdown(report):
    lines = []
    languages = {"python": "Python", "go": "Go", "zig": "Zig", "rust": "Rust",
                 "typescript": "TypeScript", "crystal": "Crystal"}

    def row(*values):
        lines.append("| " + " | ".join("—" if x is None else str(x) for x in values) + " |")

    def table(*columns):
        if lines:
            lines.append("")
        row(*columns)
        row(*["---"] * len(columns))

    table("Language", "Project", "Commit", "Files", "Nonblank LOC", "Total LOC")
    for language, data in report["projects"].items():
        repo, sha = data["project"], data["sha"]
        row(languages[language_id(language)], f"[{repo}](https://github.com/{repo}/tree/{sha})", f"`{sha}`",
            data["files"], data["nonblank"], data["total"])

    def project(data):
        return data["project"].split("/")[-1]

    table("Server", "Project", "Cold first nav ms", "Cold analysis s", "Warm first nav ms", "Warm ready ms",
          "Steady p50 / p95 ms", "Dirty p50 / p95 ms", "Steady parent MB", "Peak tree MB")
    for data in report["projects"].values():
        cold, warm = data["cold"], data["warm"]
        verified = latency_ms(cold["probes"])

        def nav(session):
            ms = session["first_ms"]
            return f"{ms:.2f}" if ms is not None else "miss"

        def latency(phase):
            t = verified[phase]
            return f'{t["p50"]:.2f} / {t["p95"]:.2f}' if t["n"] else None

        row(data["server"], project(data), nav(cold), f'{cold["analysis_ms"]/1000:.3f}', nav(warm),
            f'{warm["ready_ms"]:.2f}', latency("steady"), latency("dirty"),
            cold["parent_mb"], cold["peak_tree_mb"])

    table("Server", "Project", "Steady tree MB", "Peak parent MB", "Peak single child MB",
          "Peak children MB", "Peak tree MB")
    for data in report["projects"].values():
        cold = data["cold"]
        row(data["server"], project(data), cold["tree_mb"], cold["peak_parent_mb"], cold["peak_child_mb"],
            cold["peak_children_mb"], cold["peak_tree_mb"])

    table("Server", "Project", "Definition", "Hover", "Type definition", "References",
          "Completion", "Rename", "Dirty pairs", "Total")
    counts = dict(definition=6, hover=6, typeDefinition=4, references=4, completion=4, rename=2, dirty=4)
    for data in report["projects"].values():
        cold = data["cold"]
        row(data["server"], project(data), *(f'{cold["accuracy"][m]}/{n}' for m, n in counts.items()), f'{cold["hits"]}/30')

    table("Server", "Project", "Type error ms", "Call hierarchy", "Type hierarchy", "Implementation",
          "Import fix", "Import completion", "Extract function", "Disk MB")
    for data in report["projects"].values():
        providers = data["cold"]["providers"]
        error = data["warm"]["diagnostic"]
        actions = data["warm"]["actions"]
        server = data["server"]
        size = f'{report["bytes"][server] / 1e6:.1f}'
        if server in ("pyright", "typescript-language-server"):
            size += f' + {report["bytes"]["node"] / 1e6:.1f} Node'

        def offered(key, pattern):
            titles = actions[key]
            if isinstance(titles, dict):
                return "error"
            return "yes" if any(re.search(pattern, title, re.I) for title in titles) else None

        row(server, project(data), f'{error["ms"]:.2f}' if error else None,
            *("yes" if k in providers else None for k in ("callHierarchy", "typeHierarchy", "implementation")),
            offered("quickfix", r"^(add import|import )"), "yes" if actions["completion_edit"] else None,
            offered("extract", r"extract .*function"), size)
    return "\n".join(lines)
