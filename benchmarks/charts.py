#!/usr/bin/env python3
"""Generate deterministic light and dark benchmark SVGs from checked-in JSON results.

Uses inline SVG presentation attributes (no <style> blocks or <foreignObject>)
so GitHub's raw SVG sanitizer (?sanitize=true) preserves every rule intact.
"""
import argparse
from html import escape
import json
from pathlib import Path
import sys

HERE = Path(__file__).resolve().parent
ASSETS = HERE / "assets"

FONT_SANS = "'Noto Sans', -apple-system, BlinkMacSystemFont, 'Segoe UI', Helvetica, Arial, sans-serif"
FONT_MONO = "'Noto Sans Mono', ui-monospace, SFMono-Regular, 'SF Mono', Menlo, Consolas, monospace"

THEMES = {
    "light": {
        "bg": "#FFFFFF",
        "panel_bg": "#F7F5EF",
        "border": "#D4CFC4",
        "grid": "#E7E3DA",
        "group_rule": "#C8C2B6",
        "text": "#171513",
        "muted": "#5C564E",
        "subtle": "#736C63",
        "accent_fill": "#F3E7B0",
        "accent_text": "#171513",
        "accent_border": "#171513",
        "accent_divider": "#B8B09E",
        "accent_header": "#F7F5EF",
        "peer_win_fill": "#ECE8DF",
        "peer_win_text": "#171513",
        "bar_track": "#E7E3D8",
        "bar_primary": "#171513",
        "bar_secondary": "#666057",
        "bar_primary_peak": "#8A8377",
        "bar_primary_stroke": "#3D3933",
        "bar_peer": "#ADA79C",
        "bar_peer_alt": "#C2BDB3",
        "bar_peer_peak": "#C4BFB4",
        "warn": "#9A5B13",
        "danger": "#9E2A2B",
    },
    "dark": {
        "bg": "#171513",
        "panel_bg": "#1F1C19",
        "border": "#36312B",
        "grid": "#2A2621",
        "group_rule": "#453F38",
        "text": "#F7F5EF",
        "muted": "#B8B1A6",
        "subtle": "#8F887D",
        "accent_fill": "#383016",
        "accent_text": "#EFE09A",
        "accent_border": "#C9BA74",
        "accent_divider": "#635B3A",
        "accent_header": "#24201A",
        "peer_win_fill": "#292520",
        "peer_win_text": "#F7F5EF",
        "bar_track": "#2C2823",
        "bar_primary": "#F7F5EF",
        "bar_secondary": "#A39C90",
        "bar_primary_peak": "#A8A196",
        "bar_primary_stroke": "#E0DAD0",
        "bar_peer": "#686259",
        "bar_peer_alt": "#544F47",
        "bar_peer_peak": "#7A736A",
        "warn": "#E0A458",
        "danger": "#E06C65",
    },
}


def fmt_num(val, decimals=2):
    if val is None:
        return "—"
    return f"{val:,.{decimals}f}"


def fmt_pct(hits, total):
    if not total:
        return "—"
    pct = 100.0 * hits / total
    return f"{pct:.1f}".removesuffix(".0") + "%"


class SvgBuilder:
    def __init__(self, width, height, theme_name):
        self.width = width
        self.height = height
        self.t = THEMES[theme_name]
        self.els = []
        self.rect(0.5, 0.5, width - 1, height - 1, fill=self.t["bg"], stroke=self.t["border"], rx=2)

    def add(self, raw):
        self.els.append(raw)

    def rect(self, x, y, w, h, fill="none", stroke=None, stroke_width=1, rx=0, opacity=None, stroke_dasharray=None):
        attrs = [f'x="{x:.2f}"', f'y="{y:.2f}"', f'width="{max(0.0, w):.2f}"', f'height="{max(0.0, h):.2f}"', f'fill="{fill}"']
        if rx:
            attrs.append(f'rx="{rx}"')
        if stroke:
            attrs.append(f'stroke="{stroke}"')
            if stroke_width != 1:
                attrs.append(f'stroke-width="{stroke_width}"')
        if stroke_dasharray:
            attrs.append(f'stroke-dasharray="{stroke_dasharray}"')
        if opacity is not None:
            attrs.append(f'opacity="{opacity}"')
        self.add(f'<rect {" ".join(attrs)}/>')

    def line(self, x1, y1, x2, y2, stroke, stroke_width=1, stroke_dasharray=None):
        attrs = [f'x1="{x1:.2f}"', f'y1="{y1:.2f}"', f'x2="{x2:.2f}"', f'y2="{y2:.2f}"', f'stroke="{stroke}"']
        if stroke_width != 1:
            attrs.append(f'stroke-width="{stroke_width}"')
        if stroke_dasharray:
            attrs.append(f'stroke-dasharray="{stroke_dasharray}"')
        self.add(f'<line {" ".join(attrs)}/>')

    def text(self, x, y, content, size=12, fill=None, weight="400", anchor="start", mono=False):
        fill = fill or self.t["text"]
        ff = FONT_MONO if mono else FONT_SANS
        attrs = [
            f'x="{x:.2f}"',
            f'y="{y:.2f}"',
            f'fill="{fill}"',
            f'font-family="{ff}"',
            f'font-size="{size}"',
        ]
        if weight != "400":
            attrs.append(f'font-weight="{weight}"')
        if anchor != "start":
            attrs.append(f'text-anchor="{anchor}"')
        self.add(f'<text {" ".join(attrs)}>{escape(str(content))}</text>')

    def finish(self):
        body = "\n  ".join(self.els)
        return (
            f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {self.width} {self.height}" '
            f'width="{self.width}" height="{self.height}" role="img">\n  {body}\n</svg>\n'
        )


def best_indices(values, higher_is_better=True):
    valid = [(i, v) for i, v in enumerate(values) if v is not None]
    if not valid:
        return set()
    target = max(v for _, v in valid) if higher_is_better else min(v for _, v in valid)
    return {i for i, v in valid if abs(v - target) <= 1e-9}


def draw_legend_pill(svg, x, y, fill, border, label):
    svg.rect(x, y - 9, 11, 11, fill=fill, stroke=border, stroke_width=1, rx=1)
    svg.text(x + 16, y, label, size=11, fill=svg.t["muted"])


def short_failure(session):
    fail = session.get("failure")
    if not fail:
        return None
    if fail.startswith("SIGSEGV"):
        return "SIGSEGV"
    if fail.startswith("timeout"):
        return "timeout"
    if fail.startswith("exit "):
        return fail.split(" at ")[0].split(" during ")[0]
    return fail[:14]


def lavinmq_lifecycle_rows(crystal_report, col_labels):
    lav = {r["label"]: r for r in crystal_report["projects"]["lavinmq"]}
    lav_ord = [lav[k] for k, _, _, _ in col_labels]
    rows = []

    vals, texts, subs = [], [], []
    for c_idx, r in enumerate(lav_ord):
        rm = r.get("reopen_ms")
        vals.append(rm)
        if c_idx == 0:
            texts.append("—")
            subs.append("cache disabled")
        elif rm is not None:
            texts.append(f"{rm:,.1f} ms")
            subs.append("provisional" if r.get("restore") == "warm_stale" else "disk snapshot")
        else:
            texts.append("—")
            subs.append(None)
    rows.append(("lavinmq", "lifecycle", "Disk cache ready", "snapshot restore", vals, False, texts, subs, True))

    vals, texts, subs = [], [], []
    for c_idx, r in enumerate(lav_ord):
        ana = r.get("analysis_s")
        fail = short_failure(r)
        vals.append(ana if not fail else None)
        if c_idx == 0:
            texts.append("skipped")
            subs.append("AST only")
        elif ana is not None:
            texts.append(f"{ana:,.2f} s")
            subs.append("bg refresh" if c_idx == 2 else fail)
        else:
            texts.append("—")
            subs.append(fail)
    rows.append((None, None, "Initial index / build", "launch to ready end", vals, False, texts, subs, False))

    vals, texts, subs = [], [], []
    for r in lav_ord:
        pm = r.get("parent_mb")
        fail = short_failure(r)
        vals.append(pm if not fail else None)
        texts.append(f"{pm:,.1f} MB" if pm is not None else "—")
        subs.append(f'peak {r["peak_tree_mb"]:,.0f} MB')
    rows.append((None, None, "Steady parent RAM", "lavinmq post-query", vals, False, texts, subs, False))
    return rows


def render_crystal_scorecard(crystal_report, theme_name, *, only_lavinmq=False):
    """Render DeepMind/Anthropic-style Crystal scorecard + scale bars (LavinMQ-only or all 4 repos)."""
    width = 920
    panel_y = 66
    panel_h = 138 if only_lavinmq else 202
    table_top = panel_y + panel_h + 22
    row_h = 34
    if only_lavinmq:
        projects_meta = [("lavinmq", "33.4k LOC app")]
        feature_list = (
            ("definition", "Definition", "35 probes"),
            ("typeDefinition", "Type definition", "25 probes"),
            ("hover", "Hover", "35 probes"),
            ("references", "References", "10 cross, 10 local"),
            ("completion", "Completion", "25 probes"),
            ("rename", "Rename", "8 cross, 7 local"),
            ("inlayHint", "Inlay hints", "15 probes"),
            ("dirty", "Unsaved edits", "20 compiled edits"),
        )
        # 12 LavinMQ rows (Opening, Steady, 8 features, Steady p50, Steady p95) + 3 LavinMQ lifecycle rows = 15
        num_rows = 15
    else:
        projects_meta = [
            ("lavinmq", "33.4k LOC app"),
            ("marmennill", "32.4k LOC LSP"),
            ("kemal", "web library"),
            ("crystal-db", "DB library"),
        ]
        feature_list = (
            ("definition", "Definition", "35 probes"),
            ("hover", "Hover", "35 probes"),
            ("references", "References", "10 cross, 10 local"),
            ("dirty", "Unsaved edits", "20 compiled edits"),
        )
        # 8 rows per project = 32 + 3 LavinMQ lifecycle rows placed directly under LavinMQ = 35
        num_rows = 35

    footer_h = 46 if only_lavinmq else 60
    height = table_top + 52 + num_rows * row_h + footer_h
    svg = SvgBuilder(width, height, theme_name)
    t = svg.t

    # Title & Legend
    if only_lavinmq:
        svg.text(24, 32, "Crystal LSP Comparison — LavinMQ (33.4k LOC)", size=16.5, weight="700")
        svg.text(24, 51, "190 v1 probes randomly sampled from Crystal's typed AST (seed 20261217); 3 Marmennill modes vs. Microlite & Crystalline", size=11.1, fill=t["muted"])
    else:
        svg.text(24, 32, "Crystal LSP Comparison — All 4 Projects (760 Probes)", size=16.5, weight="700")
        svg.text(24, 51, "760 v1 probes randomly sampled from Crystal's typed AST (190 × 4, seed 20261217); 3 Marmennill modes vs. Microlite & Crystalline", size=11.1, fill=t["muted"])
    draw_legend_pill(svg, 676, 31, t["accent_fill"], t["accent_border"], "Marmennill best")
    draw_legend_pill(svg, 798, 31, t["peer_win_fill"], t["group_rule"], "Peer best")

    # Top Scale Panels
    svg.rect(24, panel_y, 428, panel_h, fill=t["panel_bg"], stroke=t["border"], rx=2)
    svg.rect(468, panel_y, 428, panel_h, fill=t["panel_bg"], stroke=t["border"], rx=2)

    svg.text(38, panel_y + 22, "Steady queries answered correctly in < 200 ms", size=12.5, weight="600")
    svg.text(38, panel_y + 37, "All 170 steady probes across 8 LSP features (higher is better)", size=10.5, fill=t["muted"])

    bar_secondary = t["bar_secondary"]
    server_order = [
        ("marmennill (cold compile)", "marmennill (compiled)"),
        ("marmennill (lightweight)", "marmennill (AST)"),
        ("microlite", "microlite"),
        ("crystalline", "crystalline"),
    ]
    bar_projects = ("lavinmq",) if only_lavinmq else ("lavinmq", "marmennill")
    for idx_p, proj in enumerate(bar_projects):
        gy = (panel_y + 48) if only_lavinmq else (panel_y + 50 + idx_p * 74)
        if not only_lavinmq:
            svg.text(38, gy + 8, proj, size=11, weight="700")
        by_label = {r["label"]: r for r in crystal_report["projects"][proj]}
        pitch = 20.0 if only_lavinmq else 14.5
        bh = 13.0 if only_lavinmq else 10.0
        y0 = gy + (4 if only_lavinmq else 13)
        for s_idx, (key, disp) in enumerate(server_order):
            ry = y0 + s_idx * pitch
            r = by_label[key]
            is_m = key.startswith("marmennill")
            is_lw = key == "marmennill (lightweight)"
            q = r["latency_ms"]["steady"]
            pct = 100.0 * q["under_200"] / q["total"]
            bar_x = 160
            bar_max = 172
            svg.text(154, ry + bh - 1, disp, size=9.5 if only_lavinmq else 9.2, fill=t["text"] if is_m else t["muted"],
                     weight="600" if is_m else "400", anchor="end")
            svg.rect(bar_x, ry, bar_max, bh, fill=t["bar_track"], rx=1)
            bw = bar_max * (pct / 100.0)
            if bw > 0:
                bfill = bar_secondary if is_lw else (t["bar_primary"] if is_m else t["bar_peer"])
                svg.rect(bar_x, ry, max(2.0, bw), bh, fill=bfill, rx=1)
            fail = short_failure(r)
            tag = f"{pct:.1f}%".replace(".0%", "%")
            if fail and pct == 0:
                tag = f"0% ({fail})"
            elif fail:
                tag = f"{tag} ({fail})"
            svg.text(bar_x + bar_max + 7, ry + bh - 1, tag, size=9.5 if only_lavinmq else 9.2,
                     fill=t["danger"] if fail else (t["text"] if is_m else t["muted"]),
                     weight="700" if key == "marmennill (cold compile)" else ("600" if is_lw else "400"), mono=True)

    # Right Panel: Memory (Steady Parent solid + Transient Peak Tree translucent)
    svg.text(482, panel_y + 22, "Memory: Steady parent vs. Peak process tree (GB)", size=12.5, weight="600")
    svg.text(482, panel_y + 37, "Solid: resident parent after queries. Shaded: transient compile peak.", size=10.5, fill=t["muted"])

    max_mb = 2400.0 if only_lavinmq else 4700.0
    mem_servers = [
        ("marmennill (cold compile)", "marmennill (compiled)"),
        ("marmennill (lightweight)", "marmennill (AST)"),
        ("microlite", "microlite"),
        ("crystalline", "crystalline"),
    ]
    for idx_p, proj in enumerate(bar_projects):
        gy = (panel_y + 48) if only_lavinmq else (panel_y + 50 + idx_p * 74)
        if not only_lavinmq:
            svg.text(482, gy + 8, proj, size=11, weight="700")
        by_label = {r["label"]: r for r in crystal_report["projects"][proj]}
        pitch = 20.0 if only_lavinmq else 14.5
        bh = 13.0 if only_lavinmq else 10.0
        y0 = gy + (4 if only_lavinmq else 13)
        for s_idx, (key, disp) in enumerate(mem_servers):
            ry = y0 + s_idx * pitch
            r = by_label[key]
            is_m = key.startswith("marmennill")
            is_lw = key == "marmennill (lightweight)"
            parent = r.get("parent_mb") or 0.0
            peak = r["peak_tree_mb"]
            bar_x = 602
            bar_max = 174
            svg.text(596, ry + bh - 1, disp, size=9.5 if only_lavinmq else 9.2, fill=t["text"] if is_m else t["muted"],
                     weight="600" if is_m else "400", anchor="end")
            svg.rect(bar_x, ry, bar_max, bh, fill=t["bar_track"], rx=1)
            peak_w = bar_max * min(1.0, peak / max_mb)
            parent_w = bar_max * min(1.0, parent / max_mb)
            if peak_w > 0:
                svg.rect(bar_x, ry, max(2.0, peak_w), bh,
                         fill=t["bar_primary_peak"] if is_m else t["bar_peer_peak"],
                         stroke=t["bar_primary_stroke"] if is_m else t["bar_peer"],
                         stroke_width=0.75, rx=1, opacity=0.34)
            if parent_w > 0:
                pfill = bar_secondary if is_lw else (t["bar_primary"] if is_m else t["bar_peer"])
                svg.rect(bar_x, ry, max(2.0, parent_w), bh, fill=pfill, rx=1)
            p_txt = f"{parent / 1000:.2f}" if parent else "—"
            k_txt = f"{peak / 1000:.2f} GB"
            fail = short_failure(r)
            label = f"{p_txt} / {k_txt}" if not fail else f"{p_txt} / {k_txt}*"
            svg.text(bar_x + bar_max + 7, ry + bh - 1, label, size=9.5 if only_lavinmq else 9.2,
                     fill=t["warn"] if fail else (t["text"] if is_m else t["muted"]),
                     weight="700" if key == "marmennill (cold compile)" else ("600" if is_lw else "400"), mono=True)

    # Scorecard table: 3 Marmennill modes + 2 peers
    col_labels = [
        ("marmennill (lightweight)", "marmennill", "lightweight", "AST, no compile"),
        ("marmennill (cold compile)", "marmennill", "cold compile", "1st full build"),
        ("marmennill (disk cache)", "marmennill", "disk cache", "cached reopen"),
        ("microlite", "microlite", "0.42.3", "static Rust index"),
        ("crystalline", "crystalline", "0.20.0", "cold build"),
    ]
    n_cols = len(col_labels)
    left_x = 24
    cat_w = 96
    metric_w = 138
    data_x = left_x + cat_w + metric_w  # 258
    col_w = 637.0 / n_cols  # 5 * 127.4 = 637 -> right edge = 895

    header_y = table_top
    header_h = 48
    table_bottom = header_y + header_h + num_rows * row_h
    svg.rect(data_x, header_y, col_w * 3, header_h, fill=t["accent_header"], rx=2)

    svg.text(left_x + cat_w, header_y + 28, "Project / Metric", size=11.5, weight="600", fill=t["muted"])
    for c_idx, (_, title, mode_lbl, sub_lbl) in enumerate(col_labels):
        cx = data_x + c_idx * col_w + col_w / 2
        svg.text(cx, header_y + 16, title, size=10.8, weight="700" if c_idx < 3 else "600",
                 fill=t["text"], anchor="middle")
        svg.text(cx, header_y + 29, mode_lbl, size=9.8, weight="600" if c_idx < 3 else "400",
                 fill=t["accent_text"] if c_idx < 3 else t["muted"], anchor="middle")
        svg.text(cx, header_y + 41, sub_lbl, size=8.6, fill=t["subtle"], anchor="middle")

    svg.line(left_x, header_y + header_h, data_x + col_w * n_cols, header_y + header_h, stroke=t["group_rule"], stroke_width=1.2)

    rows_spec = []
    for proj, proj_sub in projects_meta:
        sessions = {r["label"]: r for r in crystal_report["projects"][proj]}
        raw_micro = sessions.get("microlite")
        cfg_micro = sessions.get("microlite (src/db.cr)")
        ordered = [cfg_micro if (k == "microlite" and cfg_micro) else sessions[k] for k, _, _, _ in col_labels]

        # 1. Opening <200ms % (20 startup queries before compilation finishes)
        vals, texts, subs = [], [], []
        for r in ordered:
            q = r["latency_ms"]["cold"]
            fail = short_failure(r)
            pct = (100.0 * q["under_200"] / q["total"]) if not fail else None
            vals.append(pct)
            texts.append(fmt_pct(q["under_200"], q["total"]))
            if fail and q["hits"] == 0:
                subs.append(fail)
            elif r is cfg_micro and raw_micro:
                rq = raw_micro["latency_ms"]["cold"]
                subs.append(f'cfg; {fmt_pct(rq["under_200"], rq["total"])} default')
            else:
                subs.append(f'{q["under_200"]}/{q["total"]} <200ms')
        rows_spec.append((proj, proj_sub, "Opening < 200 ms", "20 startup queries", vals, True, texts, subs, True))

        # 2. Steady <200ms %
        vals, texts, subs = [], [], []
        for r in ordered:
            q = r["latency_ms"]["steady"]
            fail = short_failure(r)
            pct = (100.0 * q["under_200"] / q["total"]) if not fail else None
            vals.append(pct)
            texts.append(fmt_pct(q["under_200"], q["total"]))
            if fail:
                subs.append(fail)
            elif r is cfg_micro and raw_micro:
                rq = raw_micro["latency_ms"]["steady"]
                subs.append(f'cfg; {fmt_pct(rq["under_200"], rq["total"])} default')
            else:
                subs.append(f'{q["under_200"]}/{q["total"]} <200ms')
        rows_spec.append((None, None, "Steady < 200 ms", "all 8 features", vals, True, texts, subs, False))

        # Feature accuracies
        for feat_key, feat_title, feat_sub in feature_list:
            vals, texts, subs = [], [], []
            for r in ordered:
                acc = r["accuracy"].get(feat_key)
                if acc:
                    vals.append(100.0 * acc["hits"] / acc["total"])
                    texts.append(fmt_pct(acc["hits"], acc["total"]))
                    if r is cfg_micro and raw_micro and feat_key in raw_micro["accuracy"]:
                        racc = raw_micro["accuracy"][feat_key]
                        subs.append(f'cfg; {fmt_pct(racc["hits"], racc["total"])} default')
                    else:
                        subs.append(f'{acc["hits"]}/{acc["total"]}')
                else:
                    vals.append(None)
                    texts.append("—")
                    subs.append(None)
            rows_spec.append((None, None, feat_title, feat_sub, vals, True, texts, subs, False))

        # Steady p50 ms
        vals, texts, subs = [], [], []
        for r in ordered:
            q = r["latency_ms"]["steady"]
            fail = short_failure(r)
            if q["hits"] and q["p50"] is not None:
                vals.append(q["p50"] if not fail else None)
                texts.append(f'{q["p50"]:,.2f} ms')
                if fail:
                    subs.append(f'{fail}, {q["hits"]} hits')
                elif r is cfg_micro and raw_micro and raw_micro["latency_ms"]["steady"]["p50"] is not None:
                    subs.append(f'cfg; {raw_micro["latency_ms"]["steady"]["p50"]:,.1f} ms def')
                else:
                    subs.append(f'{q["hits"]}/{q["total"]} hits')
            else:
                vals.append(None)
                texts.append("—")
                subs.append(fail)
        rows_spec.append((None, None, "Steady p50 latency", "median (correct only)", vals, False, texts, subs, False))

        # Steady p95 ms
        vals, texts, subs = [], [], []
        for r in ordered:
            q = r["latency_ms"]["steady"]
            fail = short_failure(r)
            if q["hits"] and q["p95"] is not None:
                vals.append(q["p95"] if not fail else None)
                texts.append(f'{q["p95"]:,.2f} ms')
                if fail:
                    subs.append(fail)
                elif r is cfg_micro and raw_micro and raw_micro["latency_ms"]["steady"]["p95"] is not None:
                    subs.append(f'cfg; {raw_micro["latency_ms"]["steady"]["p95"]:,.0f} ms def')
                else:
                    subs.append(None)
            else:
                vals.append(None)
                texts.append("—")
                subs.append(fail)
        rows_spec.append((None, None, "Steady p95 latency", "95th pct (correct only)", vals, False, texts, subs, False))

        # Insert LavinMQ lifecycle rows directly beneath the LavinMQ block
        if proj == "lavinmq":
            rows_spec.extend(lavinmq_lifecycle_rows(crystal_report, col_labels))

    for r_idx, (cat, cat_sub, m_name, m_sub, vals, hib, texts, subs, is_group_start) in enumerate(rows_spec):
        ry = header_y + header_h + r_idx * row_h
        if r_idx > 0:
            svg.line(
                left_x if is_group_start else left_x + cat_w,
                ry,
                data_x + col_w * n_cols,
                ry,
                stroke=t["group_rule"] if is_group_start else t["grid"],
                stroke_width=1.15 if is_group_start else 1,
            )
        winners = best_indices(vals, higher_is_better=hib)
        for c_idx in range(n_cols):
            if c_idx in winners:
                fill = t["accent_fill"] if c_idx < 3 else t["peer_win_fill"]
                svg.rect(data_x + c_idx * col_w + 0.5, ry + 0.5, col_w - 1, row_h - 1, fill=fill)

        if cat:
            svg.text(left_x + 2, ry + 15, cat, size=11.5, weight="700")
            if cat_sub:
                svg.text(left_x + 2, ry + 28, cat_sub, size=9.3, fill=t["muted"])

        svg.text(left_x + cat_w + 2, ry + 15, m_name, size=11.3, weight="500")
        if m_sub:
            svg.text(left_x + cat_w + 2, ry + 28, m_sub, size=9.2, fill=t["subtle"])

        for c_idx in range(n_cols):
            cx = data_x + c_idx * col_w + col_w / 2
            win = c_idx in winners
            txt = texts[c_idx]
            sub = subs[c_idx]
            muted_txt = txt in ("—", "skipped")
            txt_fill = (t["accent_text"] if c_idx < 3 else t["peer_win_text"]) if win else (t["subtle"] if muted_txt else t["text"])
            if sub:
                svg.text(cx, ry + 15, txt, size=11, weight="700" if win else "400", fill=txt_fill, anchor="middle", mono=not muted_txt)
                sub_is_err = sub in ("SIGSEGV", "timeout") or (sub and (sub.startswith("exit ") or sub.startswith("SIGSEGV") or sub.startswith("timeout")))
                svg.text(cx, ry + 28, sub, size=8.8, fill=t["danger"] if sub_is_err else t["muted"], anchor="middle")
            else:
                svg.text(cx, ry + 21, txt, size=11, weight="700" if win else "400", fill=txt_fill, anchor="middle", mono=not muted_txt)

    svg.line(left_x, table_bottom, data_x + col_w * n_cols, table_bottom, stroke=t["group_rule"], stroke_width=1.2)
    svg.line(data_x + col_w, header_y, data_x + col_w, table_bottom, stroke=t["accent_divider"], stroke_width=0.75, stroke_dasharray="3,3")
    svg.line(data_x + col_w * 2, header_y, data_x + col_w * 2, table_bottom, stroke=t["accent_divider"], stroke_width=0.75, stroke_dasharray="3,3")
    svg.rect(data_x, header_y, col_w * 3, table_bottom - header_y, fill="none", stroke=t["accent_border"], stroke_width=1.5, rx=2)

    svg.text(
        24,
        table_bottom + 24,
        "Marmennill modes: lightweight = pure AST before compilation; cold compile = 1st build from empty cache; disk cache = cached reopen.",
        size=10.2,
        fill=t["muted"],
    )
    if not only_lavinmq:
        svg.text(
            24,
            table_bottom + 40,
            "crystal-db Microlite column shows .microlite.json (src/db.cr) with default folder-name discovery noted; both full rows are in RESULTS.md.",
            size=10.0,
            fill=t["subtle"],
        )
    return svg.finish()


def render_cross_language_scorecard(xlang_report, theme_name):
    """Render 7-workload, 6-language systems scorecard + startup/memory bars."""
    width = 920
    panel_y = 66
    panel_h = 194
    table_top = 282
    row_h = 34
    num_rows = 14
    height = table_top + 48 + num_rows * row_h + 44
    svg = SvgBuilder(width, height, theme_name)
    t = svg.t

    svg.text(24, 32, "Cross-Language LSP Benchmark (25k–44k LOC)", size=16.5, weight="700")
    svg.text(24, 51, "7 workloads across 6 languages — offline seccomp sandbox, verified-only latency, whole-tree Linux /proc RSS", size=11.2, fill=t["muted"])
    draw_legend_pill(svg, 676, 31, t["accent_fill"], t["accent_border"], "Marmennill best")
    draw_legend_pill(svg, 798, 31, t["peer_win_fill"], t["group_rule"], "Peer best")

    workloads = [
        ("crystal", "marmennill", "lavinmq"),
        ("crystal_marmennill", "marmennill", "marmennill"),
        ("go", "gopls", "coredns"),
        ("rust", "rust-analyzer", "rumqtt"),
        ("zig", "zls", "zls"),
        ("typescript", "ts-langserver", "hono"),
        ("python", "pyright", "aiohttp"),
    ]
    p_data = [xlang_report["projects"][k] for k, _, _ in workloads]

    # Two top horizontal scale panels: Left = Cold First Navigation (s), Right = Steady vs Peak Tree RAM (GB)
    svg.rect(24, panel_y, 428, panel_h, fill=t["panel_bg"], stroke=t["border"], rx=2)
    svg.rect(468, panel_y, 428, panel_h, fill=t["panel_bg"], stroke=t["border"], rx=2)

    svg.text(38, panel_y + 22, "Cold first cross-file navigation (seconds)", size=12.5, weight="600")
    svg.text(38, panel_y + 37, "Process launch to first verified cross-file definition (lower is better)", size=10.5, fill=t["muted"])

    max_nav_ms = 16000.0
    for idx, ((key, srv, proj), d) in enumerate(zip(workloads, p_data)):
        ry = panel_y + 52 + idx * 18.5
        is_m = idx < 2
        ms = d["cold"]["first_ms"]
        label = f"{srv} ({proj})" if is_m else srv
        svg.text(154, ry + 9.5, label, size=10, fill=t["text"] if is_m else t["muted"],
                 weight="600" if is_m else "400", anchor="end")
        bar_x = 162
        bar_max = 216
        svg.rect(bar_x, ry, bar_max, 11, fill=t["bar_track"], rx=1.5)
        bw = bar_max * min(1.0, ms / max_nav_ms)
        svg.rect(bar_x, ry, max(2.5, bw), 11, fill=t["bar_primary"] if is_m else t["bar_peer"], rx=1.5)
        val_txt = f"{ms:.0f} ms" if ms < 1000 else f"{ms / 1000:.2f} s"
        svg.text(bar_x + bar_max + 7, ry + 9.5, val_txt, size=10,
                 fill=t["text"] if is_m else t["muted"], weight="700" if idx == 0 else ("600" if is_m else "400"), mono=True)

    svg.text(482, panel_y + 22, "Process-tree memory: Steady vs. Peak (GB)", size=12.5, weight="600")
    svg.text(482, panel_y + 37, "Solid: steady tree RSS after workload. Shaded: peak tree RSS.", size=10.5, fill=t["muted"])

    max_tree_mb = 3900.0
    for idx, ((key, srv, proj), d) in enumerate(zip(workloads, p_data)):
        ry = panel_y + 52 + idx * 18.5
        is_m = idx < 2
        steady_mb = d["cold"]["tree_mb"]
        peak_mb = d["cold"]["peak_tree_mb"]
        label = f"{srv} ({proj})" if is_m else srv
        svg.text(598, ry + 9.5, label, size=10, fill=t["text"] if is_m else t["muted"],
                 weight="600" if is_m else "400", anchor="end")
        bar_x = 606
        bar_max = 186
        svg.rect(bar_x, ry, bar_max, 11, fill=t["bar_track"], rx=1.5)
        pw = bar_max * min(1.0, peak_mb / max_tree_mb)
        sw = bar_max * min(1.0, steady_mb / max_tree_mb)
        svg.rect(bar_x, ry, max(2.5, pw), 11,
                 fill=t["bar_primary_peak"] if is_m else t["bar_peer_peak"],
                 stroke=t["bar_primary_stroke"] if is_m else t["bar_peer"],
                 stroke_width=0.75, rx=1.5, opacity=0.34)
        svg.rect(bar_x, ry, max(2.5, sw), 11, fill=t["bar_primary"] if is_m else t["bar_peer"], rx=1.5)
        svg.text(bar_x + bar_max + 7, ry + 9.5, f"{steady_mb / 1000:.2f} / {peak_mb / 1000:.2f} GB", size=9.8,
                 fill=t["text"] if is_m else t["muted"], weight="600" if is_m else "400", mono=True)

    # Bottom 7-column Scorecard Table
    n_cols = len(workloads)
    left_x = 24
    cat_w = 88
    metric_w = 142
    data_x = left_x + cat_w + metric_w  # 254
    col_w = 91.5  # 7 * 91.5 = 640.5 -> right edge = 894.5
    header_y = table_top
    header_h = 46
    table_bottom = header_y + header_h + num_rows * row_h

    svg.rect(data_x, header_y, col_w * 2, header_h, fill=t["accent_header"], rx=2)
    svg.text(left_x + cat_w, header_y + 27, "Metric", size=11.5, weight="600", fill=t["muted"])

    for c_idx, ((_, srv, proj), d) in enumerate(zip(workloads, p_data)):
        cx = data_x + c_idx * col_w + col_w / 2
        loc_k = f'{d["nonblank"] / 1000:.1f}k LOC'
        svg.text(cx, header_y + 17, srv, size=11, weight="700" if c_idx < 2 else "600", anchor="middle")
        svg.text(cx, header_y + 30, proj, size=9.8, fill=t["accent_text"] if c_idx < 2 else t["muted"], anchor="middle")
        svg.text(cx, header_y + 41, loc_k, size=8.8, fill=t["subtle"], anchor="middle")

    svg.line(left_x, header_y + header_h, data_x + col_w * 7, header_y + header_h, stroke=t["group_rule"], stroke_width=1.2)

    def row_entry(cat, m_name, m_sub, getter, fmt_fn, hib=False, sub_fn=None, group_start=False):
        vals = [getter(d) for d in p_data]
        texts = [fmt_fn(v, d) for v, d in zip(vals, p_data)]
        subs = [sub_fn(v, d) if sub_fn else None for v, d in zip(vals, p_data)]
        return (cat, m_name, m_sub, vals, hib, texts, subs, group_start)

    rows_spec = [
        row_entry("Readiness", "Cold first nav", "launch to 1st hit",
                  lambda d: d["cold"]["first_ms"],
                  lambda v, _: f"{v:,.1f} ms", hib=False, group_start=True),
        row_entry(None, "Cold analysis", "initial workspace",
                  lambda d: d["cold"]["analysis_ms"] / 1000.0,
                  lambda v, _: f"{v:,.2f} s", hib=False),
        row_entry(None, "Warm ready", "cached restart",
                  lambda d: d["warm"]["ready_ms"],
                  lambda v, _: f"{v:,.1f} ms", hib=False),
        row_entry(None, "Warm first nav", "restart to 1st hit",
                  lambda d: d["warm"]["first_ms"],
                  lambda v, _: f"{v:,.1f} ms", hib=False),
        row_entry("Latency", "Steady p50", "24 serial probes",
                  lambda d: d["cold"]["latency_ms"]["steady"]["p50"],
                  lambda v, _: f"{v:,.2f} ms", hib=False,
                  sub_fn=lambda _, d: f'n={d["cold"]["latency_ms"]["steady"]["n"]}/24', group_start=True),
        row_entry(None, "Steady p95", "verified replies",
                  lambda d: d["cold"]["latency_ms"]["steady"]["p95"],
                  lambda v, _: f"{v:,.2f} ms", hib=False),
        row_entry(None, "Dirty edit p50", "unsaved 3-line edit",
                  lambda d: d["cold"]["latency_ms"]["dirty"]["p50"],
                  lambda v, _: f"{v:,.2f} ms", hib=False,
                  sub_fn=lambda _, d: f'n={d["cold"]["latency_ms"]["dirty"]["n"]}/8'),
        row_entry(None, "Dirty edit p95", "hover + shifted def",
                  lambda d: d["cold"]["latency_ms"]["dirty"]["p95"],
                  lambda v, _: f"{v:,.2f} ms", hib=False),
        row_entry("Memory", "Steady parent", "resident server",
                  lambda d: d["cold"]["parent_mb"],
                  lambda v, _: f"{v:,.1f} MB", hib=False, group_start=True),
        row_entry(None, "Steady full tree", "parent + workers",
                  lambda d: d["cold"]["tree_mb"],
                  lambda v, _: f"{v:,.1f} MB", hib=False),
        row_entry(None, "Peak full tree", "25 ms /proc max",
                  lambda d: d["cold"]["peak_tree_mb"],
                  lambda v, _: f"{v:,.1f} MB", hib=False),
        row_entry("Scope", "Response gate", "30 cross-file checks",
                  lambda d: d["cold"]["hits"],
                  lambda v, _: f"{v}/30", hib=True, group_start=True),
        row_entry(None, "Unsaved type error", "cross-file arg mismatch",
                  lambda d: d["warm"]["diagnostic"]["ms"] if d["warm"]["diagnostic"] else None,
                  lambda v, d: f"{v:,.1f} ms" if v is not None else ("on save" if d["server"] == "marmennill" else "—"),
                  hib=False),
        row_entry(None, "Server disk size", "excl. Node runtime",
                  lambda d: xlang_report["bytes"][d["server"]] / 1e6,
                  lambda v, d: f"{v:,.1f} MB",
                  hib=False,
                  sub_fn=lambda _, d: f'+{xlang_report["bytes"]["node"] / 1e6:.0f}M Node'
                  if d["server"] in ("pyright", "typescript-language-server") else None),
    ]

    for r_idx, (cat, m_name, m_sub, vals, hib, texts, subs, is_group_start) in enumerate(rows_spec):
        ry = header_y + header_h + r_idx * row_h
        if r_idx > 0:
            svg.line(
                left_x if is_group_start else left_x + cat_w,
                ry,
                data_x + col_w * n_cols,
                ry,
                stroke=t["group_rule"] if is_group_start else t["grid"],
                stroke_width=1.15 if is_group_start else 1,
            )
        winners = best_indices(vals, higher_is_better=hib)
        for c_idx in range(n_cols):
            if c_idx in winners:
                fill = t["accent_fill"] if c_idx < 2 else t["peer_win_fill"]
                svg.rect(data_x + c_idx * col_w + 0.5, ry + 0.5, col_w - 1, row_h - 1, fill=fill)

        if cat:
            svg.text(left_x + 2, ry + 20, cat, size=11.5, weight="700")
        svg.text(left_x + cat_w + 2, ry + 15, m_name, size=11.5, weight="500")
        if m_sub:
            svg.text(left_x + cat_w + 2, ry + 28, m_sub, size=9.3, fill=t["subtle"])

        for c_idx in range(7):
            cx = data_x + c_idx * col_w + col_w / 2
            win = c_idx in winners
            txt = texts[c_idx]
            sub = subs[c_idx]
            muted_txt = txt in ("—", "on save")
            txt_fill = (t["accent_text"] if c_idx < 2 else t["peer_win_text"]) if win else (t["muted"] if muted_txt else t["text"])
            if sub:
                svg.text(cx, ry + 15, txt, size=11, weight="700" if win else "400", fill=txt_fill, anchor="middle", mono=not muted_txt)
                svg.text(cx, ry + 28, sub, size=9, fill=t["muted"], anchor="middle")
            else:
                svg.text(cx, ry + 21, txt, size=11, weight="700" if win else "400", fill=txt_fill, anchor="middle", mono=not muted_txt)

    svg.line(left_x, table_bottom, data_x + col_w * 7, table_bottom, stroke=t["group_rule"], stroke_width=1.2)
    svg.line(data_x + col_w, header_y, data_x + col_w, table_bottom, stroke=t["accent_divider"], stroke_width=0.75, stroke_dasharray="3,3")
    svg.rect(data_x, header_y, col_w * 2, table_bottom - header_y, fill="none", stroke=t["accent_border"], stroke_width=1.5, rx=2)

    svg.text(
        24,
        table_bottom + 24,
        "Methodology & caveats: benchmarks/CROSS_LANGUAGE.md — readiness signals and semantic engines differ across ecosystems.",
        size=10.5,
        fill=t["muted"],
    )
    return svg.finish()


def render_readme_overview(crystal_report, xlang_report, theme_name):
    """Render compact 2-panel README overview (Crystal 4-repo comparison + 6-language startup/RAM)."""
    width = 920
    height = 376
    svg = SvgBuilder(width, height, theme_name)
    t = svg.t

    svg.text(24, 30, "Marmennill 0.21.0 — Benchmark Overview", size=16.5, weight="700")
    svg.text(24, 48, "Left: 3 Crystal LSPs on 760 randomly sampled v1 probes. Right: 6-language startup & process-tree memory (25k–44k LOC).", size=11.1, fill=t["muted"])

    panel_y = 62
    panel_h = 282
    svg.rect(24, panel_y, 428, panel_h, fill=t["panel_bg"], stroke=t["border"], rx=2)
    svg.rect(468, panel_y, 428, panel_h, fill=t["panel_bg"], stroke=t["border"], rx=2)

    # Left: All 4 Crystal repos — Marmennill vs Best Peer vs 2nd Peer on Steady <200ms %
    svg.text(38, panel_y + 22, "Crystal LSPs — Steady correct < 200 ms (%)", size=12.5, weight="600")
    svg.text(38, panel_y + 37, "170 steady requests across 8 features per project", size=10.5, fill=t["muted"])

    projs = [
        ("lavinmq", "33.4k LOC"),
        ("marmennill", "32.4k LOC"),
        ("kemal", "library"),
        ("crystal-db", "library"),
    ]
    bar_secondary = t["bar_secondary"]
    for p_idx, (proj, p_tag) in enumerate(projs):
        gy = panel_y + 54 + p_idx * 56
        sessions = {r["label"]: r for r in crystal_report["projects"][proj]}
        m_r = sessions["marmennill (cold compile)"]
        m_pct = 100.0 * m_r["latency_ms"]["steady"]["under_200"] / m_r["latency_ms"]["steady"]["total"]
        lw_r = sessions["marmennill (lightweight)"]
        lw_pct = 100.0 * lw_r["latency_ms"]["steady"]["under_200"] / lw_r["latency_ms"]["steady"]["total"]
        peer_keys = [
            ("microlite (src/db.cr)", "microlite (cfg)") if "microlite (src/db.cr)" in sessions else ("microlite", "microlite"),
            ("crystalline", "crystalline"),
        ]
        best_peer_name, best_peer = max(
            ((disp, sessions[k]) for k, disp in peer_keys),
            key=lambda kv: kv[1]["latency_ms"]["steady"]["under_200"],
        )
        bp_pct = 100.0 * best_peer["latency_ms"]["steady"]["under_200"] / best_peer["latency_ms"]["steady"]["total"]

        svg.text(38, gy + 11, proj, size=11, weight="700")
        svg.text(38, gy + 24, p_tag, size=9.3, fill=t["subtle"])

        bar_x = 128
        bar_max = 176
        entries = [
            ("compiled", m_pct, t["bar_primary"], True, True),
            ("lightweight", lw_pct, bar_secondary, True, False),
            (best_peer_name, bp_pct, t["bar_peer"], False, False),
        ]
        for e_idx, (ename, epct, efill, is_m, is_top) in enumerate(entries):
            ry = gy + e_idx * 13
            svg.rect(bar_x, ry, bar_max, 9.5, fill=t["bar_track"], rx=1)
            if epct > 0:
                svg.rect(bar_x, ry, max(2.0, bar_max * epct / 100.0), 9.5, fill=efill, rx=1)
            pct_s = f"{epct:.1f}%".replace(".0%", "%")
            lbl = f"{pct_s} {ename}"
            svg.text(bar_x + bar_max + 6, ry + 8.5, lbl, size=9.2,
                     fill=t["text"] if is_m else t["muted"], weight="700" if is_top else ("600" if is_m else "400"), mono=is_top)

    # Right: Cross-language Cold First Navigation (top) + Steady/Peak Memory (bottom)
    svg.text(482, panel_y + 22, "Cross-language — Cold 1st nav & Memory", size=12.5, weight="600")
    svg.text(482, panel_y + 37, "Top: launch to 1st cross-file def. Bottom: steady / peak tree RAM.", size=10.5, fill=t["muted"])

    x_items = [
        ("crystal", "marmennill (lavinmq)"),
        ("crystal_marmennill", "marmennill (self)"),
        ("python", "pyright (aiohttp)"),
        ("typescript", "ts-langserver (hono)"),
        ("go", "gopls (coredns)"),
        ("rust", "rust-analyzer (rumqtt)"),
        ("zig", "zls (zls)"),
    ]
    svg.text(482, panel_y + 55, "Cold first navigation (lower is better)", size=10.2, weight="600", fill=t["muted"])
    for idx, (key, label) in enumerate(x_items):
        d = xlang_report["projects"][key]
        is_m = key.startswith("crystal")
        ms = d["cold"]["first_ms"]
        ry = panel_y + 62 + idx * 13.5
        svg.text(612, ry + 8.5, label, size=9.3, fill=t["text"] if is_m else t["muted"],
                 weight="600" if is_m else "400", anchor="end")
        bx = 618
        bm = 194
        svg.rect(bx, ry, bm, 9, fill=t["bar_track"], rx=1)
        svg.rect(bx, ry, max(2.0, bm * min(1.0, ms / 16000.0)), 9, fill=t["bar_primary"] if is_m else t["bar_peer"], rx=1)
        vtxt = f"{ms:.0f} ms" if ms < 1000 else f"{ms / 1000:.2f} s"
        svg.text(bx + bm + 6, ry + 8.5, vtxt, size=9.3, fill=t["text"] if is_m else t["muted"],
                 weight="700" if idx == 0 else "400", mono=True)

    mem_items = [
        ("zig", "zls (zls)"),
        ("python", "pyright (aiohttp)"),
        ("crystal", "marmennill (lavinmq)"),
        ("crystal_marmennill", "marmennill (self)"),
        ("typescript", "ts-langserver (hono)"),
        ("rust", "rust-analyzer (rumqtt)"),
        ("go", "gopls (coredns)"),
    ]
    base_y = panel_y + 170
    svg.text(482, base_y, "Steady / Peak process-tree RAM (lower is better)", size=10.2, weight="600", fill=t["muted"])
    for idx, (key, label) in enumerate(mem_items):
        d = xlang_report["projects"][key]
        is_m = key.startswith("crystal")
        st = d["cold"]["tree_mb"]
        pk = d["cold"]["peak_tree_mb"]
        ry = base_y + 7 + idx * 13.5
        svg.text(612, ry + 8.5, label, size=9.3, fill=t["text"] if is_m else t["muted"],
                 weight="600" if is_m else "400", anchor="end")
        bx = 618
        bm = 176
        svg.rect(bx, ry, bm, 9, fill=t["bar_track"], rx=1)
        svg.rect(bx, ry, max(2.0, bm * min(1.0, pk / 3900.0)), 9,
                 fill=t["bar_primary_peak"] if is_m else t["bar_peer_peak"],
                 stroke=t["bar_primary_stroke"] if is_m else t["bar_peer"],
                 stroke_width=0.7, rx=1, opacity=0.34)
        svg.rect(bx, ry, max(2.0, bm * min(1.0, st / 3900.0)), 9, fill=t["bar_primary"] if is_m else t["bar_peer"], rx=1)
        svg.text(bx + bm + 6, ry + 8.5, f"{st / 1000:.2f}/{pk / 1000:.2f}G", size=9.1,
                 fill=t["text"] if is_m else t["muted"], weight="600" if is_m else "400", mono=True)

    svg.text(24, height - 12, "crystal-db microlite (cfg) uses src/db.cr (default in RESULTS.md). Full tables & raw JSON traces: RESULTS.md and CROSS_LANGUAGE.md.", size=10.0, fill=t["muted"])
    return svg.finish()


def build_all(crystal_report=None, xlang_report=None):
    if crystal_report is None:
        crystal_report = json.loads((HERE / "results/0.21.0.json").read_text(encoding="utf-8"))
    if xlang_report is None:
        xlang_report = json.loads((HERE / "cross_language/results/0.21.0.json").read_text(encoding="utf-8"))
    outputs = {}
    for theme in ("light", "dark"):
        outputs[f"crystal-lavinmq-scorecard-{theme}.svg"] = render_crystal_scorecard(crystal_report, theme, only_lavinmq=True)
        outputs[f"crystal-scorecard-{theme}.svg"] = render_crystal_scorecard(crystal_report, theme, only_lavinmq=False)
        outputs[f"cross-language-scorecard-{theme}.svg"] = render_cross_language_scorecard(xlang_report, theme)
        outputs[f"readme-overview-{theme}.svg"] = render_readme_overview(crystal_report, xlang_report, theme)
    return outputs


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="verify checked-in SVGs match generated output")
    args = parser.parse_args()
    outputs = build_all()
    if args.check:
        for name, expected in outputs.items():
            path = ASSETS / name
            if not path.is_file() or path.read_text(encoding="utf-8") != expected:
                print(f"Outdated or missing SVG asset: {path}", file=sys.stderr)
                sys.exit(1)
        return
    ASSETS.mkdir(parents=True, exist_ok=True)
    for name, content in outputs.items():
        (ASSETS / name).write_text(content, encoding="utf-8", newline="\n")


if __name__ == "__main__":
    main()
