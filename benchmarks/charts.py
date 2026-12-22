#!/usr/bin/env python3
"""Generate deterministic light and dark benchmark SVGs from checked-in JSON results.

Uses inline SVG presentation attributes (no <style> blocks or <foreignObject>)
so GitHub's raw SVG sanitizer (?sanitize=true) preserves every rule intact.
"""
import argparse
from html import escape
import json
from pathlib import Path
import re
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
        "positive": "#48752C",
        "negative": "#A94137",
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
        "positive": "#7BB057",
        "negative": "#D96B60",
    },
}

ICON_CHECK_CIRCLE = (
    "M12 2A10 10 0 1 0 12 22A10 10 0 1 0 12 2Z"
    "M10.6 16.6L6.35 12.35L7.75 10.95L10.6 13.8L16.25 8.15L17.65 9.55Z"
)
ICON_CANCEL = (
    "M12 2A10 10 0 1 0 12 22A10 10 0 1 0 12 2Z"
    "M8.4 17L7 15.6L10.6 12L7 8.4L8.4 7L12 10.6L15.6 7L17 8.4L13.4 12L17 15.6L15.6 17L12 13.4Z"
)
LOGO_MASCOT = (
    "M145 18C179.5 18 205 42 206.5 72L228 62L219.5 80.5L223.5 95L204.5 92"
    "C200 114 188 128 172 136C188 149 205 154 222 147C230.5 143 237 150 233 158.5"
    "C226 172 204 177.5 180 167.5C184 210 157 240 116 240C76 240 50 214 46 175"
    "L26 162L18 128L53 151L85 127L79 161L61 175C63 191 74 201 88 201"
    "C102.5 201 113 187 115 170C105 179 92 184 82.5 182C73.5 180 72.5 171 80.5 167"
    "C98 157 107 142 121.5 136C104 129 92 115 86.5 94L61 98L67 81L57 62L83.5 72"
    "C85 42 110.5 18 145 18ZM135 75C139.2 75 142.6 78.4 142.6 82.6V93.4"
    "C142.6 97.6 139.2 101 135 101C130.8 101 127.4 97.6 127.4 93.4V82.6"
    "C127.4 78.4 130.8 75 135 75ZM184.5 75C188.2 75 191.2 78 191.2 81.7V94.3"
    "C191.2 98 188.2 101 184.5 101C180.8 101 177.8 98 177.8 94.3V81.7"
    "C177.8 78 180.8 75 184.5 75Z"
)
LOGO_DIAMOND = (
    "M231.7 105.4L239.2 125.4L224.3 140.6L216.8 120.6L231.7 105.4Z"
    "M229.8 110.1L220.4 121.4L224.4 135.5L229.8 110.1Z"
)

CRYSTAL_VERSIONS = {
    "marmennill": "0.21.0",
    "clear-ls": "0.28.0",
    "microlite": "0.44.1",
    "crystalline": "0.20.0",
}

XLANG_WORKLOADS = [
    ("crystal", "marmennill", "lavinmq", "Crystal"),
    ("crystal_marmennill", "marmennill", "self", "Crystal"),
    ("go", "gopls", "ergo", "Go"),
    ("rust", "rust-analyzer", "ripgrep", "Rust"),
    ("zig", "zls", "self", "Zig"),
    ("typescript", "tsserver", "typedoc", "TypeScript"),
    ("python", "pyright", "pytest", "Python"),
]


def _crystal_ver(crystal_report):
    m = re.search(r"Crystal\s+(\d+\.\d+\.\d+)", crystal_report.get("crystal", ""))
    return m.group(1) if m else "1.22.3"


def _xlang_ver(xlang_report, key):
    versions = xlang_report.get("versions") or {}
    vkey = {
        "crystal": "marmennill",
        "crystal_marmennill": "marmennill",
        "go": "gopls",
        "rust": "rust-analyzer",
        "zig": "zls",
        "typescript": "typescript",
        "python": "pyright",
    }.get(key, key)
    raw = str(versions.get(vkey, ""))
    m = re.search(r"(\d+\.\d+\.\d+)", raw)
    return m.group(1) if m else ""


def _srv_ver_label(srv):
    ver = CRYSTAL_VERSIONS.get(srv)
    return f"{srv} {ver}" if ver else srv

CAP_MATRIX = [
    ("definition", "Def", True),
    ("typeDefinition", "TDef", True),
    ("declaration", "Decl", False),
    ("implementation", "Impl", True),
    ("hover", "Hov", True),
    ("references", "Ref", True),
    ("completion", "Cmp", True),
    ("rename", "Ren", True),
    ("inlayHint", "Inl", True),
    ("signatureHelp", "Sig", True),
    ("documentSymbol", "DSym", True),
    ("workspaceSymbol", "WSym", True),
    ("documentHighlight", "Hi", True),
    ("semanticTokens", "Sem", True),
    ("foldingRange", "Fld", True),
    ("selectionRange", "Sel", True),
    ("documentFormatting", "Fmt", True),
    ("documentRangeFormatting", "RFmt", True),
    ("documentOnTypeFormatting", "OTyp", False),
    ("codeAction", "Act", True),
    ("codeLens", "Lens", False),
    ("documentLink", "Link", False),
    ("diagnostic", "Diag", False),
    ("executeCommand", "Exec", False),
    ("callHierarchy", "Call", True),
    ("typeHierarchy", "Type", True),
]

CAP_ALIASES = {
    "documentFormatting": ("documentFormatting", "formatting"),
    "documentRangeFormatting": ("documentRangeFormatting", "rangeFormatting"),
}


def _microlite_macros_differs(crystal_report):
    for sess in crystal_report["projects"].values():
        by = {s["label"]: s for s in sess}
        if "microlite (--macros)" not in by:
            continue
        static = resolve_crystal_session(by, "microlite")
        macros = resolve_crystal_session(by, "microlite (--macros)")
        if static.get("accuracy") != macros.get("accuracy"):
            return True
    return False


def build_crystal_cols(crystal_report):
    labels = {s["label"] for sess in crystal_report["projects"].values() for s in sess}
    cols = [
        ("marmennill (disk cache)", _srv_ver_label("marmennill"), "compiled", "disk cache"),
        ("marmennill (lightweight)", _srv_ver_label("marmennill"), "AST-only", "no compiler run"),
        ("clear-ls (disk cache)", _srv_ver_label("clear-ls"), "hybrid", "disk cache"),
    ]
    if "clear-ls (no compiler)" in labels:
        cols.append(("clear-ls (no compiler)", _srv_ver_label("clear-ls"), "no compiler", "no compiler run"))
    cols.append(("microlite", _srv_ver_label("microlite"), "static", "Rust index"))
    if "microlite (--macros)" in labels and _microlite_macros_differs(crystal_report):
        cols.append(("microlite (--macros)", _srv_ver_label("microlite"), "--macros", "compiler macros"))
    cols.append(("crystalline", _srv_ver_label("crystalline"), "compiled", "cold build"))
    return cols


def fmt_pct(hits, total):
    if not total:
        return "—"
    pct = 100.0 * hits / total
    return f"{pct:.1f}".removesuffix(".0") + "%"


def fmt_ms(val):
    if val is None:
        return "—"
    if val >= 1000.0:
        return f"{val / 1000:,.2f} s"
    return f"{val:,.2f} ms"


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


def best_indices(values, higher_is_better=True):
    valid = [(i, v) for i, v in enumerate(values) if v is not None]
    if not valid:
        return set()
    target = max(v for _, v in valid) if higher_is_better else min(v for _, v in valid)
    return {i for i, v in valid if abs(v - target) <= 1e-9}


def resolve_crystal_session(sessions_by_label, col_key):
    if col_key == "microlite" and "microlite (src/db.cr)" in sessions_by_label:
        return sessions_by_label["microlite (src/db.cr)"]
    if col_key == "microlite (--macros)" and "microlite (--macros, src/db.cr)" in sessions_by_label:
        return sessions_by_label["microlite (--macros, src/db.cr)"]
    if col_key == "clear-ls (disk cache)":
        for cfg_key in ("clear-ls (src/kemal.cr)", "clear-ls (src/db.cr)"):
            if cfg_key in sessions_by_label:
                return sessions_by_label[cfg_key]
    return sessions_by_label[col_key]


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

    def circle(self, cx, cy, r, fill, stroke=None, stroke_width=1):
        attrs = [f'cx="{cx:.2f}"', f'cy="{cy:.2f}"', f'r="{r:.2f}"', f'fill="{fill}"']
        if stroke:
            attrs.append(f'stroke="{stroke}"')
            if stroke_width != 1:
                attrs.append(f'stroke-width="{stroke_width}"')
        self.add(f'<circle {" ".join(attrs)}/>')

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

    def icon(self, cx, cy, kind, size=12.0):
        path = ICON_CHECK_CIRCLE if kind == "check" else ICON_CANCEL
        fill = self.t["positive"] if kind == "check" else self.t["negative"]
        scale = size / 24.0
        tx = cx - size / 2.0
        ty = cy - size / 2.0
        self.add(
            f'<path d="{path}" fill="{fill}" fill-rule="evenodd" '
            f'transform="translate({tx:.2f} {ty:.2f}) scale({scale:.4f})"/>'
        )

    def logo(self, x, y, size=38.0):
        scale = size / 256.0
        fill = self.t["text"]
        for path in (LOGO_MASCOT, LOGO_DIAMOND):
            self.add(
                f'<path d="{path}" fill="{fill}" fill-rule="evenodd" clip-rule="evenodd" '
                f'transform="translate({x:.2f} {y:.2f}) scale({scale:.5f})"/>'
            )

    def finish(self):
        body = "\n  ".join(self.els)
        return (
            f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {self.width} {self.height}" '
            f'width="{self.width}" height="{self.height}" role="img">\n  {body}\n</svg>\n'
        )


def draw_legend_pill(svg, x, y, fill, border, label):
    svg.rect(x, y - 9, 11, 11, fill=fill, stroke=border, stroke_width=1, rx=1)
    svg.text(x + 16, y, label, size=11, fill=svg.t["muted"])


def draw_scorecard_table(svg, *, left_x, cat_w, metric_w, table_top, col_specs, rows_spec, row_h=34, header_h=48, accent_cols=3, total_data_w=678.0):
    t = svg.t
    n_cols = len(col_specs)
    data_x = left_x + cat_w + metric_w
    col_w = total_data_w / n_cols
    table_bottom = table_top + header_h + len(rows_spec) * row_h

    if accent_cols:
        svg.rect(data_x, table_top, col_w * accent_cols, header_h, fill=t["accent_header"], rx=2)
    svg.text(left_x + cat_w, table_top + 28, "Category / Metric", size=11.3, weight="600", fill=t["muted"])

    for c_idx, (title, mode_lbl, sub_lbl) in enumerate(col_specs):
        cx = data_x + c_idx * col_w + col_w / 2
        is_acc = c_idx < accent_cols
        svg.text(cx, table_top + 16, title, size=10.1, weight="700" if is_acc else "600", fill=t["text"], anchor="middle")
        svg.text(cx, table_top + 29, mode_lbl, size=9.6, weight="600" if is_acc else "400",
                 fill=t["accent_text"] if is_acc else t["muted"], anchor="middle")
        if sub_lbl:
            svg.text(cx, table_top + 41, sub_lbl, size=8.5, fill=t["subtle"], anchor="middle")

    svg.line(left_x, table_top + header_h, data_x + total_data_w, table_top + header_h, stroke=t["group_rule"], stroke_width=1.2)

    for r_idx, (cat, cat_sub, m_name, m_sub, vals, hib, texts, subs, is_group_start) in enumerate(rows_spec):
        ry = table_top + header_h + r_idx * row_h
        if r_idx > 0:
            svg.line(
                left_x if is_group_start else left_x + cat_w,
                ry,
                data_x + total_data_w,
                ry,
                stroke=t["group_rule"] if is_group_start else t["grid"],
                stroke_width=1.15 if is_group_start else 1,
            )
        winners = best_indices(vals, higher_is_better=hib) if hib is not None else set()
        for c_idx in range(n_cols):
            if c_idx in winners:
                fill = t["accent_fill"] if c_idx < accent_cols else t["peer_win_fill"]
                svg.rect(data_x + c_idx * col_w + 0.5, ry + 0.5, col_w - 1, row_h - 1, fill=fill)

        if cat:
            svg.text(left_x + 2, ry + (15 if cat_sub else 21), cat, size=11.3, weight="700")
            if cat_sub:
                svg.text(left_x + 2, ry + 28, cat_sub, size=9.1, fill=t["muted"])

        svg.text(left_x + cat_w + 2, ry + (15 if m_sub else 21), m_name, size=11.0, weight="500")
        if m_sub:
            svg.text(left_x + cat_w + 2, ry + 28, m_sub, size=8.9, fill=t["subtle"])

        for c_idx in range(n_cols):
            cx = data_x + c_idx * col_w + col_w / 2
            win = c_idx in winners
            txt = texts[c_idx]
            sub = subs[c_idx]
            if txt in ("__check__", "__cross__"):
                svg.icon(cx, ry + row_h / 2.0, "check" if txt == "__check__" else "cross", size=13.0)
                continue
            muted_txt = txt in ("—", "on save", "no compile")
            txt_fill = (t["accent_text"] if c_idx < accent_cols else t["peer_win_text"]) if win else (t["subtle"] if muted_txt else t["text"])
            weight = "700" if win else "400"
            use_mono = not muted_txt and txt != "skipped"
            if sub:
                svg.text(cx, ry + 15, txt, size=10.6, weight=weight, fill=txt_fill, anchor="middle", mono=use_mono)
                sub_is_err = sub in ("SIGSEGV", "timeout") or sub.startswith(("exit ", "SIGSEGV", "timeout"))
                svg.text(cx, ry + 28, sub, size=8.4, fill=t["danger"] if sub_is_err else t["muted"], anchor="middle")
            else:
                svg.text(cx, ry + 21, txt, size=10.6, weight=weight, fill=txt_fill, anchor="middle", mono=use_mono)

    svg.line(left_x, table_bottom, data_x + total_data_w, table_bottom, stroke=t["group_rule"], stroke_width=1.2)
    for c_idx in range(max(accent_cols, 1), n_cols):
        if c_idx > accent_cols and col_specs[c_idx][0] != col_specs[c_idx - 1][0]:
            svg.line(data_x + col_w * c_idx, table_top, data_x + col_w * c_idx, table_bottom,
                     stroke=t["grid"], stroke_width=1.0)
    if accent_cols:
        for k in range(1, accent_cols):
            svg.line(data_x + col_w * k, table_top, data_x + col_w * k, table_bottom,
                     stroke=t["accent_divider"], stroke_width=0.75, stroke_dasharray="3,3")
        svg.rect(data_x, table_top, col_w * accent_cols, table_bottom - table_top,
                 fill="none", stroke=t["accent_border"], stroke_width=1.5, rx=2)
    return table_bottom


def render_crystal_overview(crystal_report, theme_name):
    """Aggregate 4-project Crystal LSP scorecard covering all 23 probe buckets (1,265 probes)."""
    width = 960
    panel_y = 66
    by_proj = {p: {s["label"]: s for s in sess} for p, sess in crystal_report["projects"].items()}
    crystal_cols = build_crystal_cols(crystal_report)
    has_no_compiler = any(k == "clear-ls (no compiler)" for k, _, _, _ in crystal_cols)
    panel_h = 250 if has_no_compiler else 224
    table_top = panel_y + panel_h + 20
    row_h = 33
    header_h = 48

    projects_list = tuple(crystal_report["projects"])

    def agg_phase(col_key, phase):
        hits = total = under = 0
        for p in projects_list:
            q = resolve_crystal_session(by_proj[p], col_key)["latency_ms"][phase]
            hits += q["hits"]
            total += q["total"]
            under += q["under_200"]
        return hits, total, under

    def agg_feature(col_key, feat):
        hits = total = 0
        seen = False
        for p in projects_list:
            acc = resolve_crystal_session(by_proj[p], col_key)["accuracy"].get(feat)
            if acc:
                seen = True
                hits += acc["hits"]
                total += acc["total"]
        return (hits, total) if seen else None

    def agg_comp_rank(col_key):
        t1 = t5 = tot = 0
        mrr_sum = 0.0
        for p in projects_list:
            rk = resolve_crystal_session(by_proj[p], col_key).get("completion_ranking")
            if rk:
                t1 += rk["top1"]
                t5 += rk["top5"]
                tot += rk["total"]
                mrr_sum += rk["mrr"] * rk["total"]
        return (t1, t5, tot, mrr_sum / tot) if tot else None

    cold_open_by_col = {
        "marmennill (disk cache)": agg_phase("marmennill (cold compile)", "cold"),
        "clear-ls (disk cache)": agg_phase("clear-ls (cold)", "cold"),
    }

    rows_spec = []

    def add_phase_row(cat, cat_sub, name, sub, phase, use_under200, group_start=False):
        vals, texts, subs = [], [], []
        for col_key, _, _, _ in crystal_cols:
            h, tot, u200 = agg_phase(col_key, phase)
            num = u200 if use_under200 else h
            vals.append(100.0 * num / tot if tot else None)
            texts.append(fmt_pct(num, tot))
            if phase == "cold" and col_key in cold_open_by_col:
                _, c_tot, c_u200 = cold_open_by_col[col_key]
                subs.append(f"{num:,}/{tot:,} ({fmt_pct(c_u200, c_tot)} cold)")
            else:
                subs.append(f"{num:,}/{tot:,}")
        rows_spec.append((cat, cat_sub, name, sub, vals, True, texts, subs, group_start))

    add_phase_row("Totals", "4 repos", "Opening under 200 ms", "80 startup queries", "cold", True, True)
    add_phase_row(None, None, "Saved-file under 200 ms", "1,073 saved probes", "steady", True, False)
    add_phase_row(None, None, "Edit-based accuracy", "192 unsaved probes", "dirty", False, False)

    bands = [
        ("Core LSP", "semantic", [
            ("definition", "Definition", "140 probes"),
            ("typeDefinition", "Type definition", "100 probes"),
            ("implementation", "Implementation", "33 probes"),
            ("hover", "Hover", "140 probes"),
            ("references", "References", "40 cross, 40 local"),
            ("completion", "Completion", "100 dot probes"),
            ("rename", "Rename", "32 cross, 28 local"),
            ("prepareRename", "Prepare rename", "60 probes"),
            ("inlayHint", "Inlay hints", "60 probes"),
            ("signatureHelp", "Signature help", "60 probes"),
        ]),
        ("Structural", "& format", [
            ("documentSymbol", "Document symbol", "40 files"),
            ("workspaceSymbol", "Workspace symbol", "40 queries"),
            ("documentHighlight", "Doc highlight", "40 locals"),
            ("semanticTokens", "Semantic tokens", "20 files"),
            ("foldingRange", "Folding range", "20 files"),
            ("selectionRange", "Selection range", "40 nested sites"),
            ("formatting", "Formatting", "20 edited files"),
            ("rangeFormatting", "Range formatting", "20 edited blocks"),
        ]),
        ("Editing", "& safety", [
            ("codeAction", "Code actions", "16 diagnostic fixes"),
            ("dirty", "Unsaved edits", "80 valid unsaved"),
            ("broken", "Broken syntax", "40 mid-keystroke"),
            ("crossDirty", "Cross-file dirty", "16 unsaved shifts"),
            ("negative", "Non-symbol sites", "40 negative checks"),
        ]),
    ]

    for b_cat, b_sub, feats in bands:
        for idx_f, (fkey, fname, fsub) in enumerate(feats):
            vals, texts, subs = [], [], []
            for col_key, _, _, _ in crystal_cols:
                res = agg_feature(col_key, fkey)
                if res:
                    h, tot = res
                    vals.append(100.0 * h / tot)
                    texts.append(fmt_pct(h, tot))
                    subs.append(f"{h}/{tot}")
                else:
                    vals.append(None)
                    texts.append("—")
                    subs.append(None)
            rows_spec.append((b_cat if idx_f == 0 else None, b_sub if idx_f == 0 else None,
                              fname, fsub, vals, True, texts, subs, idx_f == 0))
            if fkey == "completion":
                rvals, rtexts, rsubs = [], [], []
                for col_key, _, _, _ in crystal_cols:
                    rk = agg_comp_rank(col_key)
                    if rk:
                        t1, t5, tot, mrr = rk
                        rvals.append(mrr)
                        rtexts.append(f"{fmt_pct(t1, tot)} / {fmt_pct(t5, tot)}")
                        rsubs.append(f"MRR {mrr:.3f}")
                    else:
                        rvals.append(None)
                        rtexts.append("—")
                        rsubs.append(None)
                rows_spec.append((None, None, "Completion rank", "Top-1 / Top-5 (MRR)", rvals, True, rtexts, rsubs, False))

    footer_h = 54
    height = table_top + header_h + len(rows_spec) * row_h + footer_h
    svg = SvgBuilder(width, height, theme_name)
    t = svg.t

    svg.text(24, 32, "Crystal LSP overview", size=16.5, weight="700")
    svg.text(24, 51, "1,265 compiler-sampled probes across LavinMQ, Marmennill, Kemal, and crystal-db (suite v2, seed 20261217)", size=11.0, fill=t["muted"])
    marm_best_label = f"Marmennill {CRYSTAL_VERSIONS['marmennill']} best"
    draw_legend_pill(svg, 644, 31, t["accent_fill"], t["accent_border"], marm_best_label)
    draw_legend_pill(svg, 806, 31, t["peer_win_fill"], t["group_rule"], "Peer best")
    svg.logo(width - 24 - 38, 14, 38)

    svg.rect(24, panel_y, 448, panel_h, fill=t["panel_bg"], stroke=t["border"], rx=2)
    svg.rect(488, panel_y, 448, panel_h, fill=t["panel_bg"], stroke=t["border"], rx=2)

    svg.text(38, panel_y + 22, "Saved-file accuracy under 200 ms", size=12.5, weight="600")
    svg.text(38, panel_y + 37, "LavinMQ and Marmennill (270 steady probes each, higher is better)", size=10.3, fill=t["muted"])

    server_order = [
        ("marmennill (disk cache)", f'{_srv_ver_label("marmennill")} (compiled)'),
        ("marmennill (lightweight)", f'{_srv_ver_label("marmennill")} (AST-only)'),
        ("clear-ls (disk cache)", f'{_srv_ver_label("clear-ls")} (hybrid)'),
    ]
    if has_no_compiler:
        server_order.append(("clear-ls (no compiler)", f'{_srv_ver_label("clear-ls")} (no compiler)'))
    server_order.extend([
        ("microlite", f'{_srv_ver_label("microlite")} (static)'),
        ("crystalline", f'{_srv_ver_label("crystalline")} (compiled)'),
    ])
    grp_step = 98 if has_no_compiler else 85
    bar_step = 13.2 if has_no_compiler else 13.5
    overview_projs = (("lavinmq", "33.4k LOC"), ("marmennill", "32.4k LOC"))
    for idx_p, (proj, loc_tag) in enumerate(overview_projs):
        gy = panel_y + 48 + idx_p * grp_step
        svg.text(38, gy + 8, f"{proj} ({loc_tag})", size=11, weight="700")
        by_label = by_proj[proj]
        for s_idx, (key, disp) in enumerate(server_order):
            ry = gy + 13 + s_idx * bar_step
            r = by_label[key]
            is_m = key.startswith("marmennill")
            is_lw = key == "marmennill (lightweight)"
            q = r["latency_ms"]["steady"]
            pct = 100.0 * q["under_200"] / q["total"]
            bar_x, bar_max = 180, 238
            svg.text(174, ry + 8.5, disp, size=8.4, fill=t["text"] if is_m else t["muted"],
                     weight="600" if is_m else "400", anchor="end")
            svg.rect(bar_x, ry, bar_max, 9.5, fill=t["bar_track"], rx=1)
            bw = bar_max * (pct / 100.0)
            if bw > 0:
                bfill = t["bar_secondary"] if is_lw else (t["bar_primary"] if is_m else t["bar_peer"])
                svg.rect(bar_x, ry, max(2.0, bw), 9.5, fill=bfill, rx=1)
            tag = f"{pct:.1f}%".replace(".0%", "%")
            svg.text(458, ry + 8.5, tag, size=9.0, fill=t["text"] if is_m else t["muted"],
                     weight="700" if key == "marmennill (disk cache)" else ("600" if is_lw else "400"), anchor="end", mono=True)

    svg.text(502, panel_y + 22, "Steady parent vs. peak process-tree memory", size=12.5, weight="600")
    svg.text(502, panel_y + 37, "Solid: resident parent after queries. Shaded: session peak (5 GB scale).", size=10.1, fill=t["muted"])

    max_mb = 5000.0
    for idx_p, (proj, loc_tag) in enumerate(overview_projs):
        gy = panel_y + 48 + idx_p * grp_step
        svg.text(502, gy + 8, f"{proj} ({loc_tag})", size=11, weight="700")
        by_label = by_proj[proj]
        for s_idx, (key, disp) in enumerate(server_order):
            ry = gy + 13 + s_idx * bar_step
            r = by_label[key]
            is_m = key.startswith("marmennill")
            is_lw = key == "marmennill (lightweight)"
            parent = r.get("parent_mb") or 0.0
            peak = r["peak_tree_mb"]
            bar_x, bar_max = 644, 188
            svg.text(638, ry + 8.5, disp, size=8.4, fill=t["text"] if is_m else t["muted"],
                     weight="600" if is_m else "400", anchor="end")
            svg.rect(bar_x, ry, bar_max, 9.5, fill=t["bar_track"], rx=1)
            pw = bar_max * min(1.0, peak / max_mb)
            sw = bar_max * min(1.0, parent / max_mb)
            if pw > 0:
                svg.rect(bar_x, ry, max(2.0, pw), 9.5,
                         fill=t["bar_primary_peak"] if is_m else t["bar_peer_peak"],
                         stroke=t["bar_primary_stroke"] if is_m else t["bar_peer"],
                         stroke_width=0.75, rx=1, opacity=0.34)
            if sw > 0:
                pfill = t["bar_secondary"] if is_lw else (t["bar_primary"] if is_m else t["bar_peer"])
                svg.rect(bar_x, ry, max(2.0, sw), 9.5, fill=pfill, rx=1)
            label = f"{parent / 1000:.2f} / {peak / 1000:.2f} GB"
            svg.text(922, ry + 8.5, label, size=8.9, fill=t["text"] if is_m else t["muted"],
                     weight="700" if key == "marmennill (disk cache)" else ("600" if is_lw else "400"), anchor="end", mono=True)

    col_specs = [(title, mode_lbl, sub_lbl) for _, title, mode_lbl, sub_lbl in crystal_cols]
    table_bottom = draw_scorecard_table(
        svg, left_x=24, cat_w=86, metric_w=148, table_top=table_top,
        col_specs=col_specs, rows_spec=rows_spec, row_h=row_h, header_h=header_h, accent_cols=2, total_data_w=678.0,
    )

    cryst_fail = short_failure(by_proj["crystal-db"]["crystalline"]) or "crash"
    svg.text(24, table_bottom + 22,
             f"Main columns use warm disk cache and configured library entry points for clear-ls 0.28.0 and Microlite 0.44.1. Crystalline 0.20.0 crashed on crystal-db ({cryst_fail}).",
             size=9.7, fill=t["muted"])
    svg.text(24, table_bottom + 38,
             "Capabilities, diagnostics, save cycles, library configs, CLI hover, and per-repository breakdowns follow below in RESULTS.md.",
             size=9.7, fill=t["subtle"])
    return svg.finish()


def render_crystal_systems(crystal_report, theme_name):
    """Capabilities & binary size, diagnostics & save cycles, library configs, and one-shot CLI."""
    width = 960
    t_preview = THEMES[theme_name]
    projects_list = tuple(crystal_report["projects"])
    by_proj = {p: {s["label"]: s for s in sess} for p, sess in crystal_report["projects"].items()}
    crystal_cols = build_crystal_cols(crystal_report)

    sec_a_y = 66
    sec_a_h = 166
    sec_b_y = sec_a_y + sec_a_h + 18
    diag_rows = []
    for proj in projects_list:
        sess = by_proj[proj]
        ordered = [resolve_crystal_session(sess, k) for k, _, _, _ in crystal_cols]

        def add_diag_row(cat, cat_sub, name, sub, getter, fmt_fn, hib=False, group_start=False):
            vals = [None if r.get("failure") else getter(r) for r in ordered]
            texts = [fmt_fn(v, r) for v, r in zip(vals, ordered)]
            subs = [short_failure(r) if r.get("failure") else None for r in ordered]
            diag_rows.append((cat, cat_sub, name, sub, vals, hib, texts, subs, group_start))

        add_diag_row(
            proj, "diag & save", "Unsaved syntax", "detect / clear ms",
            lambda r: (r.get("diagnostics") or {}).get("syntax_err_ms"),
            lambda v, r: fmt_ms(v) if v is not None else "—",
            hib=False, group_start=True,
        )
        # Attach clear ms as subtitle for syntax row
        syn_subs = []
        for r in ordered:
            if r.get("failure"):
                syn_subs.append(short_failure(r))
            else:
                clr = (r.get("diagnostics") or {}).get("syntax_clear_ms")
                ce = (r.get("diagnostics") or {}).get("clean_errors")
                if clr is not None:
                    syn_subs.append(f"clr {clr:,.1f} ms" + (f" ({ce}e)" if ce else ""))
                elif ce:
                    syn_subs.append(f"{ce} baseline errs")
                else:
                    syn_subs.append("0 baseline errs")
        diag_rows[-1] = (*diag_rows[-1][:7], syn_subs, True)

        if proj in ("lavinmq", "marmennill"):
            vals, texts, subs = [], [], []
            for r in ordered:
                if r.get("failure"):
                    vals.append(None)
                    texts.append("—")
                    subs.append(short_failure(r))
                    continue
                dg = r.get("diagnostics") or {}
                tu = dg.get("type_err_unsaved_ms")
                ts = dg.get("type_err_save_ms")
                tc = dg.get("type_clear_ms")
                if tu is not None:
                    vals.append(tu)
                    texts.append(fmt_ms(tu))
                    subs.append("unsaved live")
                elif ts is not None:
                    vals.append(ts)
                    texts.append(fmt_ms(ts))
                    subs.append(f"save / clr {tc / 1000:.1f}s" if tc is not None else "on save")
                else:
                    vals.append(None)
                    texts.append("—")
                    subs.append(None)
            diag_rows.append((None, None, "Type error diag", "unsaved or on-save", vals, False, texts, subs, False))

        # No-op save row: skipping a recompile wins (0 ms) over wasted recompiles
        n_vals, n_texts, n_subs = [], [], []
        for r in ordered:
            if r.get("failure"):
                n_vals.append(None)
                n_texts.append("—")
                n_subs.append(short_failure(r))
                continue
            sc = r.get("save_cycle") or {}
            noop = sc.get("noop_save_recompiled")
            nms = sc.get("noop_save_ms")
            er = sc.get("edit_save_recompiled")
            if r.get("mode") == "lightweight":
                n_vals.append(0.0)
                n_texts.append("no compile")
                n_subs.append("AST-only")
            elif noop is False and er is True:
                n_vals.append(0.0)
                n_texts.append("skipped")
                n_subs.append("0 ms (cached)")
            elif noop is False:
                n_vals.append(0.0)
                n_texts.append("no compile")
                n_subs.append("no compiler" if r.get("mode") == "no_compiler" else "static index")
            elif noop is True and nms is not None:
                n_vals.append(nms)
                n_texts.append(fmt_ms(nms))
                n_subs.append("recompiled")
            else:
                n_vals.append(None)
                n_texts.append("—")
                n_subs.append(None)
        diag_rows.append((None, None, "No-op save", "unchanged .cr file", n_vals, False, n_texts, n_subs, False))

        # Edited save row: compiler refresh latency vs. static/AST no-compile badge
        e_vals, e_texts, e_subs = [], [], []
        for r in ordered:
            if r.get("failure"):
                e_vals.append(None)
                e_texts.append("—")
                e_subs.append(short_failure(r))
                continue
            sc = r.get("save_cycle") or {}
            es = sc.get("edit_save_ms")
            if r.get("mode") == "lightweight":
                e_vals.append(None)
                e_texts.append("no compile")
                e_subs.append("AST-only")
            elif es is not None:
                e_vals.append(es)
                e_texts.append(fmt_ms(es))
                e_subs.append("recompiled")
            elif sc.get("edit_save_recompiled") is False:
                e_vals.append(None)
                e_texts.append("no compile")
                e_subs.append("no compiler" if r.get("mode") == "no_compiler" else "static index")
            else:
                e_vals.append(None)
                e_texts.append("—")
                e_subs.append(None)
        diag_rows.append((None, None, "Edited save", "modified .cr file", e_vals, None, e_texts, e_subs, False))

    diag_header_h = 46
    diag_row_h = 33
    sec_b_h = 26 + diag_header_h + len(diag_rows) * diag_row_h + 8

    sec_c_y = sec_b_y + sec_b_h + 18
    sec_c_h = 258
    footer_h = 38
    height = sec_c_y + sec_c_h + footer_h

    svg = SvgBuilder(width, height, theme_name)
    t = svg.t

    first_sessions = next(iter(crystal_report["projects"].values()))
    by_srv = {}
    for s in first_sessions:
        if s["server"] not in by_srv or by_srv[s["server"]].get("mode") == "lightweight":
            by_srv[s["server"]] = s
    has_raw_providers = all("raw_providers" in by_srv[srv] for srv in crystal_report["bytes"])

    svg.text(24, 32, "Capabilities, diagnostics, saves, configs, and CLI", size=16.2, weight="700")
    svg.text(24, 51, "26 tracked LSP capabilities, release binary sizes, diagnostic and save timings, library configs, and CLI hover (suite v2)", size=10.8, fill=t["muted"])
    marm_best_label = f"Marmennill {CRYSTAL_VERSIONS['marmennill']} best"
    draw_legend_pill(svg, 644, 31, t["accent_fill"], t["accent_border"], marm_best_label)
    draw_legend_pill(svg, 806, 31, t["peer_win_fill"], t["group_rule"], "Peer best")
    svg.logo(width - 24 - 38, 14, 38)

    svg.rect(24, sec_a_y, 912, sec_a_h, fill=t["panel_bg"], stroke=t["border"], rx=2)
    svg.text(38, sec_a_y + 22, "Advertised capabilities and binary size", size=12.5, weight="600")
    cap_sub = (
        "Providers advertised on initialize and release binary size on disk"
        if has_raw_providers else
        "Providers advertised on initialize (— pending rerun) and release binary size on disk"
    )
    svg.text(38, sec_a_y + 37, cap_sub, size=10.0, fill=t["muted"])
    svg.icon(758, sec_a_y + 18.5, "check", size=11.5)
    svg.text(768, sec_a_y + 22, "Advertised", size=9.8, fill=t["muted"])
    svg.icon(842, sec_a_y + 18.5, "cross", size=11.5)
    svg.text(852, sec_a_y + 22, "Not advertised", size=9.8, fill=t["muted"])

    servers = tuple(crystal_report["bytes"])

    mat_x = 216
    cell_w = 25.4
    hdr_y = sec_a_y + 58
    svg.text(38, hdr_y, "Server", size=10.0, weight="600", fill=t["muted"])
    svg.text(138, hdr_y, "Binary (MB)", size=9.4, weight="600", fill=t["muted"])
    for idx_c, (_, short_lbl, _) in enumerate(CAP_MATRIX):
        cx = mat_x + idx_c * cell_w + cell_w / 2
        svg.text(cx, hdr_y, short_lbl, size=7.8, weight="600", fill=t["muted"], anchor="middle")
    svg.text(922, hdr_y, "Total", size=8.8, weight="600", fill=t["muted"], anchor="end")
    svg.line(38, hdr_y + 6, 922, hdr_y + 6, stroke=t["group_rule"], stroke_width=1)

    max_bytes = max(crystal_report["bytes"].values())
    for s_idx, srv in enumerate(servers):
        ry = hdr_y + 24 + s_idx * 22
        is_m = srv == "marmennill"
        sz_mb = crystal_report["bytes"][srv] / 1e6
        raw_list = by_srv[srv].get("raw_providers")
        caps_set = set(raw_list if raw_list is not None else by_srv[srv]["capabilities"])
        if s_idx > 0:
            svg.line(38, ry - 13, 922, ry - 13, stroke=t["grid"], stroke_width=0.8)
        svg.text(38, ry, _srv_ver_label(srv), size=9.4, weight="700" if is_m else "500", fill=t["text"])
        bx, bm = 138, 36
        svg.rect(bx, ry - 8.5, bm, 9.5, fill=t["bar_track"], rx=1)
        svg.rect(bx, ry - 8.5, max(2.0, bm * (crystal_report["bytes"][srv] / max_bytes)), 9.5,
                 fill=t["bar_primary"] if is_m else t["bar_peer"], rx=1)
        svg.text(206, ry, f"{sz_mb:.1f}", size=9.0, weight="600" if is_m else "400",
                 fill=t["text"] if is_m else t["muted"], anchor="end", mono=True)
        hit_caps = 0
        for idx_c, (ckey, _, in_legacy) in enumerate(CAP_MATRIX):
            cx = mat_x + idx_c * cell_w + cell_w / 2
            aliases = CAP_ALIASES.get(ckey, (ckey,))
            if any(a in caps_set for a in aliases):
                hit_caps += 1
                svg.icon(cx, ry - 3.3, "check", size=12.0)
            elif has_raw_providers or in_legacy:
                svg.icon(cx, ry - 3.3, "cross", size=12.0)
            else:
                svg.text(cx, ry, "—", size=9.2, fill=t["subtle"], anchor="middle")
        tot_txt = f"{hit_caps}/26" if has_raw_providers else f"{hit_caps}/20"
        svg.text(922, ry, tot_txt, size=9.2,
                 weight="700" if is_m else "500", fill=t["text"] if is_m else t["muted"], anchor="end", mono=True)

    svg.text(24, sec_b_y + 14, "Diagnostics and save cycles", size=12.8, weight="700")
    col_specs = [(title, mode_lbl, sub_lbl) for _, title, mode_lbl, sub_lbl in crystal_cols]
    draw_scorecard_table(
        svg, left_x=24, cat_w=86, metric_w=148, table_top=sec_b_y + 24,
        col_specs=col_specs, rows_spec=diag_rows, row_h=diag_row_h, header_h=diag_header_h, accent_cols=2, total_data_w=678.0,
    )

    svg.rect(24, sec_c_y, 448, sec_c_h, fill=t["panel_bg"], stroke=t["border"], rx=2)
    svg.rect(488, sec_c_y, 448, sec_c_h, fill=t["panel_bg"], stroke=t["border"], rx=2)

    svg.text(38, sec_c_y + 22, "Library configs and optional flags", size=12.2, weight="600")
    svg.text(38, sec_c_y + 37, "Setting an entry point in libraries with no target, or enabling Microlite 0.44.1 --macros", size=8.8, fill=t["muted"])

    db_m_raw = by_proj["crystal-db"]["microlite"]
    db_m_cfg = by_proj["crystal-db"]["microlite (src/db.cr)"]
    km_c_raw = by_proj["kemal"]["clear-ls (cold)"]
    km_c_cfg = by_proj["kemal"]["clear-ls (src/kemal.cr)"]
    db_c_raw = by_proj["crystal-db"]["clear-ls (cold)"]
    db_c_cfg = by_proj["crystal-db"]["clear-ls (src/db.cr)"]
    lv_mi = by_proj["lavinmq"]["microlite"]
    lv_mm = by_proj["lavinmq"].get("microlite (--macros)")

    def _steady_pct_val(r):
        q = r["latency_ms"]["steady"]
        return 100.0 * q["under_200"] / q["total"]

    def _fmt_gb_mb(mb):
        return f"{mb / 1000:.2f} GB" if mb >= 1000.0 else f"{mb:.0f} MB"

    ram_scale = max(
        km_c_raw["peak_tree_mb"],
        db_c_raw["peak_tree_mb"],
        (lv_mm["peak_tree_mb"] if lv_mm else 0.0),
        4000.0,
    )
    cfg_groups = [
        (
            f'crystal-db ({_srv_ver_label("microlite")})',
            "saved-file accuracy",
            [
                ("no config", _steady_pct_val(db_m_raw), 100.0, fmt_pct(db_m_raw["latency_ms"]["steady"]["under_200"], db_m_raw["latency_ms"]["steady"]["total"]), False),
                (".microlite.json", _steady_pct_val(db_m_cfg), 100.0, fmt_pct(db_m_cfg["latency_ms"]["steady"]["under_200"], db_m_cfg["latency_ms"]["steady"]["total"]), True),
            ],
        ),
        (
            f'kemal ({_srv_ver_label("clear-ls")})',
            f'peak RAM, {km_c_raw["diagnostics"]["clean_errors"]} to {km_c_cfg["diagnostics"]["clean_errors"]} errors',
            [
                ("no config", km_c_raw["peak_tree_mb"], ram_scale, _fmt_gb_mb(km_c_raw["peak_tree_mb"]), False),
                ("compiler.entries", km_c_cfg["peak_tree_mb"], ram_scale, _fmt_gb_mb(km_c_cfg["peak_tree_mb"]), True),
            ],
        ),
        (
            f'crystal-db ({_srv_ver_label("clear-ls")})',
            f'peak RAM, {db_c_raw["diagnostics"]["clean_errors"]} to {db_c_cfg["diagnostics"]["clean_errors"]} errors',
            [
                ("no config", db_c_raw["peak_tree_mb"], ram_scale, _fmt_gb_mb(db_c_raw["peak_tree_mb"]), False),
                ("compiler.entries", db_c_cfg["peak_tree_mb"], ram_scale, _fmt_gb_mb(db_c_cfg["peak_tree_mb"]), True),
            ],
        ),
    ]
    if lv_mm is not None:
        cfg_groups.append((
            f'lavinmq ({_srv_ver_label("microlite")})',
            "peak RAM, 0 accuracy gain",
            [
                ("default", lv_mi["peak_tree_mb"], ram_scale, _fmt_gb_mb(lv_mi["peak_tree_mb"]), True),
                ("--macros", lv_mm["peak_tree_mb"], ram_scale, _fmt_gb_mb(lv_mm["peak_tree_mb"]), False),
            ],
        ))

    for idx_g, (g_title, g_note, bars) in enumerate(cfg_groups):
        gy = sec_c_y + 58 + idx_g * 49
        if idx_g > 0:
            svg.line(38, gy - 13, 458, gy - 13, stroke=t["grid"], stroke_width=0.8)
        svg.text(38, gy, g_title, size=9.6, weight="700")
        svg.text(458, gy, g_note, size=8.6, fill=t["muted"], anchor="end")
        for b_idx, (b_lbl, b_val, b_max, b_txt, is_better) in enumerate(bars):
            by = gy + 6 + b_idx * 13
            svg.text(122, by + 8.0, b_lbl, size=8.6, fill=t["text"] if is_better else t["muted"],
                     weight="600" if is_better else "400", anchor="end")
            bx, bm = 128, 268
            svg.rect(bx, by, bm, 9.0, fill=t["bar_track"], rx=1)
            if b_val > 0:
                svg.rect(bx, by, max(2.5, bm * min(1.0, b_val / b_max)), 9.0,
                         fill=t["bar_primary"] if is_better else t["bar_peer"], rx=1)
            svg.text(458, by + 8.0, b_txt, size=8.9, fill=t["text"] if is_better else t["muted"],
                     weight="600" if is_better else "400", anchor="end", mono=True)

    svg.text(502, sec_c_y + 22, "One-shot CLI hover time", size=12.2, weight="600")
    svg.text(502, sec_c_y + 37, "Single CLI query after opening the repo once (lower is better)", size=9.6, fill=t["muted"])

    cli = crystal_report["cli"]
    max_cli_ms = max(v["context_ms"] for v in cli.values() if v.get("context_ms"))
    for idx_c, proj in enumerate(projects_list):
        c = cli[proj]
        gy = sec_c_y + 58 + idx_c * 49
        if idx_c > 0:
            svg.line(502, gy - 13, 922, gy - 13, stroke=t["grid"], stroke_width=0.8)
        hm = c["hover_ms"]
        cm = c["context_ms"]
        ratio = cm / hm if cm else None
        src_raw = c.get("hover_source") or ""
        src_lbl = "from disk snapshot" if "compiled_snapshot" in src_raw else "from AST analyzer"
        svg.text(502, gy, proj, size=9.6, weight="700")
        svg.text(574, gy, src_lbl, size=8.6, fill=t["muted"])
        if ratio:
            svg.text(922, gy, f"{ratio:,.1f}× faster", size=8.8, fill=t["accent_text"], weight="600", anchor="end")

        c_ver = _crystal_ver(crystal_report)
        cli_bars = [
            (f'{_srv_ver_label("marmennill")} query', hm, fmt_ms(hm), True),
            (f"crystal {c_ver} context", cm or 0.0, fmt_ms(cm) if cm else "—", False),
        ]
        for b_idx, (b_lbl, b_val, b_txt, is_m) in enumerate(cli_bars):
            by = gy + 6 + b_idx * 13
            svg.text(612, by + 8.0, b_lbl, size=8.2, fill=t["text"] if is_m else t["muted"],
                     weight="600" if is_m else "400", anchor="end")
            bx, bm = 618, 240
            svg.rect(bx, by, bm, 9.0, fill=t["bar_track"], rx=1)
            if b_val > 0:
                svg.rect(bx, by, max(2.5, bm * min(1.0, b_val / max_cli_ms)), 9.0,
                         fill=t["bar_primary"] if is_m else t["bar_peer"], rx=1)
            svg.text(922, by + 8.0, b_txt, size=8.9, fill=t["text"] if is_m else t["muted"],
                     weight="600" if is_m else "400", anchor="end", mono=True)

    svg.text(24, height - 14,
             "No-op save: skipped (0 ms) and no-compile modes avoid wasted recompiles; Edited save trades compiler refresh against zero compile cost.",
             size=9.5, fill=t["muted"])
    return svg.finish()


def render_crystal_projects(crystal_report, theme_name):
    """Per-project breakdown across all 4 Crystal repositories (latency, key features, build, RAM)."""
    width = 960
    table_top = 68
    row_h = 33
    header_h = 48

    projects_meta = [
        ("lavinmq", "33.4k LOC app"),
        ("marmennill", "32.4k LOC LSP"),
        ("kemal", "1.8k LOC lib"),
        ("crystal-db", "2.4k LOC lib"),
    ]
    crystal_cols = build_crystal_cols(crystal_report)
    rows_spec = []

    for proj, proj_sub in projects_meta:
        sessions = {r["label"]: r for r in crystal_report["projects"][proj]}
        raw_micro = sessions.get("microlite")
        cfg_micro = sessions.get("microlite (src/db.cr)")
        cold_marm = sessions.get("marmennill (cold compile)")
        cold_clear = sessions.get("clear-ls (cold)")
        ordered = [resolve_crystal_session(sessions, k) for k, _, _, _ in crystal_cols]

        vals, texts, subs = [], [], []
        for r in ordered:
            q = r["latency_ms"]["cold"]
            fail = short_failure(r)
            vals.append((100.0 * q["under_200"] / q["total"]) if not fail else None)
            texts.append(fmt_pct(q["under_200"], q["total"]))
            if fail and q["hits"] == 0:
                subs.append(fail)
            elif r["label"] == "marmennill (disk cache)" and cold_marm:
                cq = cold_marm["latency_ms"]["cold"]
                subs.append(f'{q["p50"]:,.0f} ms ({fmt_pct(cq["under_200"], cq["total"])} cold)' if q["p50"] else "cold differs")
            elif r["label"] in ("clear-ls (disk cache)", "clear-ls (src/kemal.cr)", "clear-ls (src/db.cr)") and cold_clear and cold_clear["latency_ms"]["cold"]["under_200"] != q["under_200"]:
                cq = cold_clear["latency_ms"]["cold"]
                subs.append(f'{q["p50"]:,.0f} ms ({fmt_pct(cq["under_200"], cq["total"])} cold)' if q["p50"] else "cold differs")
            elif q["p50"] is not None:
                subs.append(f'p50 {q["p50"]:,.0f} ms')
            else:
                subs.append("—")
        rows_spec.append((proj, proj_sub, "Opening under 200 ms", "20 startup queries", vals, True, texts, subs, True))

        vals, texts, subs = [], [], []
        for r in ordered:
            q = r["latency_ms"]["steady"]
            fail = short_failure(r)
            vals.append((100.0 * q["under_200"] / q["total"]) if not fail else None)
            texts.append(fmt_pct(q["under_200"], q["total"]))
            if fail:
                subs.append(fail)
            elif r is cfg_micro and raw_micro:
                rq = raw_micro["latency_ms"]["steady"]
                subs.append(f'cfg; {fmt_pct(rq["under_200"], rq["total"])} default')
            else:
                subs.append(f'{q["under_200"]}/{q["total"]} <200ms')
        rows_spec.append((None, None, "Saved-file under 200 ms", "saved-file probes", vals, True, texts, subs, False))

        # 3. Steady p50 / p95
        vals, texts, subs = [], [], []
        for r in ordered:
            q = r["latency_ms"]["steady"]
            fail = short_failure(r)
            if q["hits"] and q["p50"] is not None:
                vals.append(q["p50"] if not fail else None)
                texts.append(f'{q["p50"]:,.2f} ms')
                subs.append(f'p95 {q["p95"]:,.1f} ms' if not fail else fail)
            else:
                vals.append(None)
                texts.append("—")
                subs.append(fail)
        rows_spec.append((None, None, "Steady latency", "p50 / p95 (correct)", vals, False, texts, subs, False))

        # 4. Dirty / edit-based latency p50 / p95
        vals, texts, subs = [], [], []
        for r in ordered:
            q = r["latency_ms"]["dirty"]
            fail = short_failure(r)
            if q["hits"] and q["p50"] is not None:
                vals.append(q["p50"] if not fail else None)
                texts.append(f'{q["p50"]:,.2f} ms')
                subs.append(f'p95 {q["p95"]:,.1f} ms')
            else:
                vals.append(None)
                texts.append("—")
                subs.append(fail)
        rows_spec.append((None, None, "Edit latency", "p50 / p95 (48 edits)", vals, False, texts, subs, False))

        # 5-10. Key per-project accuracy rows
        for fkey, ftitle, fsub in (
            ("definition", "Definition", "35 probes"),
            ("hover", "Hover", "35 probes"),
            ("implementation", "Implementation", "3–10 probes"),
            ("completion", "Completion", "25 probes (+ T1/5)"),
            ("dirty", "Unsaved edits", "20 valid unsaved"),
            ("broken", "Broken syntax", "10 mid-keystroke"),
        ):
            vals, texts, subs = [], [], []
            for r in ordered:
                acc = r["accuracy"].get(fkey)
                if acc:
                    vals.append(100.0 * acc["hits"] / acc["total"])
                    texts.append(fmt_pct(acc["hits"], acc["total"]))
                    if fkey == "completion" and r.get("completion_ranking"):
                        rk = r["completion_ranking"]
                        subs.append(f'{fmt_pct(rk["top1"], rk["total"])}/{fmt_pct(rk["top5"], rk["total"])} T1/5')
                    elif r is cfg_micro and raw_micro and fkey in raw_micro["accuracy"]:
                        racc = raw_micro["accuracy"][fkey]
                        subs.append(f'cfg; {fmt_pct(racc["hits"], racc["total"])} default')
                    else:
                        subs.append(f'{acc["hits"]}/{acc["total"]}')
                else:
                    vals.append(None)
                    texts.append("—")
                    subs.append(None)
            rows_spec.append((None, None, ftitle, fsub, vals, True, texts, subs, False))

        vals, texts, subs = [], [], []
        for c_idx, r in enumerate(ordered):
            fail = short_failure(r)
            ana = r.get("analysis_s")
            rm = r.get("reopen_ms")
            if r.get("mode") == "lightweight":
                vals.append(None)
                texts.append("no compile")
                subs.append("AST-only")
            elif r["label"] == "marmennill (disk cache)" and rm is not None:
                vals.append(rm / 1000.0 if not fail else None)
                texts.append(f"{rm:,.1f} ms")
                if ana is None:
                    subs.append(f'skip ({cold_marm["analysis_s"]:.1f}s cold)' if cold_marm and cold_marm.get("analysis_s") else "rebuild skipped")
                else:
                    subs.append(f'{cold_marm["analysis_s"]:.1f}s cold' if cold_marm and cold_marm.get("analysis_s") else f"{ana:.1f}s refresh")
            elif ana is not None:
                vals.append(ana if not fail else None)
                texts.append(f"{ana:,.2f} s")
                subs.append(f"reopen {rm:,.0f} ms" if rm is not None else ("static index" if r.get("mode") == "no_compiler" else fail))
            elif rm is not None:
                vals.append(rm / 1000.0 if not fail else None)
                texts.append(f"{rm:,.1f} ms")
                subs.append("rebuild skipped")
            else:
                vals.append(None)
                texts.append("—")
                subs.append(fail)
        rows_spec.append((None, None, "Build / Reopen", "reopen ms / cold s", vals, False, texts, subs, False))

        # 12. Parent / Peak RAM
        vals, texts, subs = [], [], []
        for r in ordered:
            fail = short_failure(r)
            pm = r.get("parent_mb")
            pk = r.get("peak_tree_mb")
            vals.append(pm if (pm is not None and not fail) else None)
            texts.append(f"{pm:,.1f} MB" if pm is not None else "—")
            subs.append(f"peak {pk:,.0f} MB" if pk is not None else fail)
        rows_spec.append((None, None, "Parent / Peak RAM", "steady / session max", vals, False, texts, subs, False))

    footer_h = 46
    height = table_top + header_h + len(rows_spec) * row_h + footer_h
    svg = SvgBuilder(width, height, theme_name)
    t = svg.t

    svg.text(24, 32, "Per-repository breakdown", size=16.5, weight="700")
    svg.text(24, 51, "Opening, saved-file, and edit latency, core accuracy, build timing, and memory per repository (suite v2, seed 20261217)", size=10.8, fill=t["muted"])
    marm_best_label = f"Marmennill {CRYSTAL_VERSIONS['marmennill']} best"
    draw_legend_pill(svg, 644, 31, t["accent_fill"], t["accent_border"], marm_best_label)
    draw_legend_pill(svg, 806, 31, t["peer_win_fill"], t["group_rule"], "Peer best")
    svg.logo(width - 24 - 38, 14, 38)

    col_specs = [(title, mode_lbl, sub_lbl) for _, title, mode_lbl, sub_lbl in crystal_cols]
    table_bottom = draw_scorecard_table(
        svg, left_x=24, cat_w=86, metric_w=148, table_top=table_top,
        col_specs=col_specs, rows_spec=rows_spec, row_h=row_h, header_h=header_h, accent_cols=2, total_data_w=678.0,
    )

    svg.text(24, table_bottom + 24,
             "Full raw per-probe timings, errors, and SHA-256 digests: benchmarks/results/0.21.0.json.",
             size=9.9, fill=t["muted"])
    return svg.finish()


def render_cross_language_scorecard(xlang_report, theme_name):
    """7-workload, 6-language performance, readiness, latency & full memory breakdown scorecard."""
    width = 920
    panel_y = 66
    panel_h = 194
    table_top = 282
    row_h = 33
    header_h = 46

    p_data = [xlang_report["projects"][k] for k, _, _, _ in XLANG_WORKLOADS]

    def row_entry(cat, cat_sub, m_name, m_sub, getter, fmt_fn, hib=False, sub_fn=None, group_start=False):
        vals = [getter(d) for d in p_data]
        texts = [fmt_fn(v, d) for v, d in zip(vals, p_data)]
        subs = [sub_fn(v, d) if sub_fn else None for v, d in zip(vals, p_data)]
        return (cat, cat_sub, m_name, m_sub, vals, hib, texts, subs, group_start)

    rows_spec = [
        row_entry("Readiness", None, "Cold first nav", "launch to 1st hit",
                  lambda d: d["cold"]["first_ms"], lambda v, _: f"{v:,.1f} ms", hib=False, group_start=True),
        row_entry(None, None, "Cold analysis", "initial workspace",
                  lambda d: d["cold"]["analysis_ms"] / 1000.0, lambda v, _: f"{v:,.2f} s", hib=False),
        row_entry(None, None, "Warm ready", "cached restart",
                  lambda d: d["warm"]["ready_ms"], lambda v, _: f"{v:,.1f} ms", hib=False),
        row_entry(None, None, "Warm first nav", "restart to 1st hit",
                  lambda d: d["warm"]["first_ms"], lambda v, _: f"{v:,.1f} ms", hib=False),
        row_entry("Latency", None, "Steady p50", "24 serial probes",
                  lambda d: d["cold"]["latency_ms"]["steady"]["p50"], lambda v, _: f"{v:,.2f} ms", hib=False,
                  sub_fn=lambda _, d: f'n={d["cold"]["latency_ms"]["steady"]["n"]}/24', group_start=True),
        row_entry(None, None, "Steady p95", "verified replies",
                  lambda d: d["cold"]["latency_ms"]["steady"]["p95"], lambda v, _: f"{v:,.2f} ms", hib=False),
        row_entry(None, None, "Dirty edit p50", "unsaved 3-line edit",
                  lambda d: d["cold"]["latency_ms"]["dirty"]["p50"], lambda v, _: f"{v:,.2f} ms", hib=False,
                  sub_fn=lambda _, d: f'n={d["cold"]["latency_ms"]["dirty"]["n"]}/8'),
        row_entry(None, None, "Dirty edit p95", "hover + shifted def",
                  lambda d: d["cold"]["latency_ms"]["dirty"]["p95"], lambda v, _: f"{v:,.2f} ms", hib=False),
        row_entry("Memory", "25 ms /proc", "Steady parent", "resident server",
                  lambda d: d["cold"]["parent_mb"], lambda v, _: f"{v:,.1f} MB", hib=False, group_start=True),
        row_entry(None, None, "Steady tree", "parent + workers",
                  lambda d: d["cold"]["tree_mb"], lambda v, _: f"{v:,.1f} MB", hib=False),
        row_entry(None, None, "Peak parent", "server process max",
                  lambda d: d["cold"]["peak_parent_mb"], lambda v, _: f"{v:,.1f} MB", hib=False),
        row_entry(None, None, "Peak child / all", "single / sum children",
                  lambda d: d["cold"]["peak_children_mb"], lambda v, _: f"{v:,.1f} MB", hib=False,
                  sub_fn=lambda _, d: f'1 child {d["cold"]["peak_child_mb"]:,.1f} MB'),
        row_entry(None, None, "Peak tree", "simultaneous sum",
                  lambda d: d["cold"]["peak_tree_mb"], lambda v, _: f"{v:,.1f} MB", hib=False),
    ]

    height = table_top + header_h + len(rows_spec) * row_h + 44
    svg = SvgBuilder(width, height, theme_name)
    t = svg.t

    svg.text(24, 32, "Cross-language performance and memory", size=16.0, weight="700")
    svg.text(24, 51, "Seven codebases across six languages — offline seccomp run, verified-only latency, Linux /proc RSS", size=11.0, fill=t["muted"])
    marm_best_label = f"Marmennill {_xlang_ver(xlang_report, 'marmennill')} best"
    draw_legend_pill(svg, 608, 31, t["accent_fill"], t["accent_border"], marm_best_label)
    draw_legend_pill(svg, 768, 31, t["peer_win_fill"], t["group_rule"], "Peer best")
    svg.logo(width - 24 - 38, 14, 38)

    svg.rect(24, panel_y, 428, panel_h, fill=t["panel_bg"], stroke=t["border"], rx=2)
    svg.rect(468, panel_y, 428, panel_h, fill=t["panel_bg"], stroke=t["border"], rx=2)

    svg.text(38, panel_y + 22, "Cold first navigation", size=12.5, weight="600")
    svg.text(38, panel_y + 37, "Launch to first verified cross-file jump (lower is better)", size=10.5, fill=t["muted"])

    max_nav_ms = 13000.0
    for idx, ((key, srv, proj, _), d) in enumerate(zip(XLANG_WORKLOADS, p_data)):
        ry = panel_y + 52 + idx * 18.5
        is_m = idx < 2
        ms = d["cold"]["first_ms"]
        ver = _xlang_ver(xlang_report, key)
        bar_lbl = f'{srv} {ver} ({proj}, {d["nonblank"] / 1000:.1f}k)'
        svg.text(216, ry + 9.5, bar_lbl, size=8.2, fill=t["text"] if is_m else t["muted"],
                 weight="600" if is_m else "400", anchor="end")
        bar_x, bar_max = 222, 170
        svg.rect(bar_x, ry, bar_max, 11, fill=t["bar_track"], rx=1.5)
        svg.rect(bar_x, ry, max(2.5, bar_max * min(1.0, ms / max_nav_ms)), 11,
                 fill=t["bar_primary"] if is_m else t["bar_peer"], rx=1.5)
        val_txt = f"{ms:.0f} ms" if ms < 1000 else f"{ms / 1000:.2f} s"
        svg.text(438, ry + 9.5, val_txt, size=9.0,
                 fill=t["text"] if is_m else t["muted"], weight="700" if idx == 0 else ("600" if is_m else "400"), anchor="end", mono=True)

    svg.text(482, panel_y + 22, "Process-tree memory", size=12.5, weight="600")
    svg.text(482, panel_y + 37, "Solid: steady tree RSS. Shaded: peak tree RSS (lower is better).", size=10.5, fill=t["muted"])

    max_tree_mb = 4000.0
    for idx, ((key, srv, proj, _), d) in enumerate(zip(XLANG_WORKLOADS, p_data)):
        ry = panel_y + 52 + idx * 18.5
        is_m = idx < 2
        steady_mb = d["cold"]["tree_mb"]
        peak_mb = d["cold"]["peak_tree_mb"]
        ver = _xlang_ver(xlang_report, key)
        bar_lbl = f'{srv} {ver} ({proj}, {d["nonblank"] / 1000:.1f}k)'
        svg.text(660, ry + 9.5, bar_lbl, size=8.2, fill=t["text"] if is_m else t["muted"],
                 weight="600" if is_m else "400", anchor="end")
        bar_x, bar_max = 666, 136
        svg.rect(bar_x, ry, bar_max, 11, fill=t["bar_track"], rx=1.5)
        svg.rect(bar_x, ry, max(2.5, bar_max * min(1.0, peak_mb / max_tree_mb)), 11,
                 fill=t["bar_primary_peak"] if is_m else t["bar_peer_peak"],
                 stroke=t["bar_primary_stroke"] if is_m else t["bar_peer"],
                 stroke_width=0.75, rx=1.5, opacity=0.34)
        svg.rect(bar_x, ry, max(2.5, bar_max * min(1.0, steady_mb / max_tree_mb)), 11,
                 fill=t["bar_primary"] if is_m else t["bar_peer"], rx=1.5)
        svg.text(882, ry + 9.5, f"{steady_mb / 1000:.2f} / {peak_mb / 1000:.2f} GB", size=8.6,
                 fill=t["text"] if is_m else t["muted"], weight="600" if is_m else "400", anchor="end", mono=True)

    col_specs = [(srv, _xlang_ver(xlang_report, key), f'{proj}, {d["nonblank"] / 1000:.1f}k') for (key, srv, proj, _), d in zip(XLANG_WORKLOADS, p_data)]
    table_bottom = draw_scorecard_table(
        svg, left_x=24, cat_w=88, metric_w=142, table_top=table_top,
        col_specs=col_specs, rows_spec=rows_spec, row_h=row_h, header_h=header_h, accent_cols=2, total_data_w=640.5,
    )

    svg.text(24, table_bottom + 24,
             "Source trees, 30-probe response gate, unsaved diagnostics, and editor features follow below in CROSS_LANGUAGE.md.",
             size=10.2, fill=t["muted"])
    return svg.finish()


def render_cross_language_features(xlang_report, theme_name):
    """Source trees, 30-probe response verification breakdown, diagnostics, features & disk size."""
    width = 920
    table_top = 66
    row_h = 32
    header_h = 46

    p_data = [xlang_report["projects"][k] for k, _, _, _ in XLANG_WORKLOADS]

    def row_entry(cat, cat_sub, m_name, m_sub, getter, fmt_fn, hib=None, sub_fn=None, group_start=False):
        vals = [getter(d) for d in p_data]
        texts = [fmt_fn(v, d) for v, d in zip(vals, p_data)]
        subs = [sub_fn(v, d) if sub_fn else None for v, d in zip(vals, p_data)]
        return (cat, cat_sub, m_name, m_sub, vals, hib, texts, subs, group_start)

    def feat_row(cat, cat_sub, name, sub, getter, group_start=False):
        vals = [None for _ in p_data]
        texts = ["__check__" if getter(d) else "__cross__" for d in p_data]
        subs = [None for _ in p_data]
        return (cat, cat_sub, name, sub, vals, None, texts, subs, group_start)

    def offered(d, key, pattern):
        items = (d["warm"].get("actions") or {}).get(key)
        return isinstance(items, list) and any(re.search(pattern, title, re.I) for title in items)

    rows_spec = [
        row_entry("Repos", "pinned", "Pinned commit", "git commit",
                  lambda d: None, lambda _, d: d["sha"][:7], hib=None,
                  sub_fn=lambda _, d: d["project"].split("/")[-1], group_start=True),
        row_entry(None, None, "Production LOC", "nonblank / total",
                  lambda d: None, lambda _, d: f'{d["nonblank"]:,}', hib=None,
                  sub_fn=lambda _, d: f'{d["total"]:,} ({d["files"]}f)'),
        row_entry("Gate", "30 probes", "Definition", "6 cross-file",
                  lambda d: d["cold"]["accuracy"]["definition"],
                  lambda v, _: f"{v}/6", hib=None, group_start=True),
        row_entry(None, None, "Hover", "6 exact types",
                  lambda d: d["cold"]["accuracy"]["hover"],
                  lambda v, _: f"{v}/6", hib=None),
        row_entry(None, None, "Type definition", "4 nominal",
                  lambda d: d["cold"]["accuracy"]["typeDefinition"],
                  lambda v, _: f"{v}/4", hib=None),
        row_entry(None, None, "References", "4 cross-file sets",
                  lambda d: d["cold"]["accuracy"]["references"],
                  lambda v, _: f"{v}/4", hib=None),
        row_entry(None, None, "Completion", "4 dot calls",
                  lambda d: d["cold"]["accuracy"]["completion"],
                  lambda v, _: f"{v}/4", hib=None),
        row_entry(None, None, "Rename", "2 local previews",
                  lambda d: d["cold"]["accuracy"]["rename"],
                  lambda v, _: f"{v}/2", hib=None),
        row_entry(None, None, "Dirty pairs", "4 hover + def",
                  lambda d: d["cold"]["accuracy"]["dirty"],
                  lambda v, _: f"{v}/4", hib=None),
        row_entry(None, None, "Total gate", "valid responses",
                  lambda d: d["cold"]["hits"], lambda v, _: f"{v}/30", hib=True),
        row_entry("Features", "and size", "Unsaved type error", "cross-file arg",
                  lambda d: d["warm"]["diagnostic"]["ms"] if d["warm"]["diagnostic"] else None,
                  lambda v, d: f"{v:,.1f} ms" if v is not None else ("on save" if d["server"] == "marmennill" else "—"),
                  hib=False, group_start=True),
        feat_row(None, None, "Call hierarchy", "LSP capability", lambda d: "callHierarchy" in d["cold"]["providers"]),
        feat_row(None, None, "Type hierarchy", "LSP capability", lambda d: "typeHierarchy" in d["cold"]["providers"]),
        feat_row(None, None, "Implementation", "LSP capability", lambda d: "implementation" in d["cold"]["providers"]),
        feat_row(None, None, "Import fix", "code action", lambda d: offered(d, "quickfix", r"^(add import|import )")),
        feat_row(None, None, "Import completion", "auto-import edit", lambda d: bool(d["warm"]["actions"].get("completion_edit"))),
        feat_row(None, None, "Extract function", "refactor action", lambda d: offered(d, "extract", r"extract .*function")),
        row_entry(None, None, "Server disk size", "excl. Node runtime",
                  lambda d: xlang_report["bytes"][d["server"]] / 1e6,
                  lambda v, _: f"{v:,.1f} MB", hib=False,
                  sub_fn=lambda _, d: f'+{xlang_report["bytes"]["node"] / 1e6:.0f}M Node'
                  if d["server"] in ("pyright", "typescript-language-server") else None),
    ]

    height = table_top + header_h + len(rows_spec) * row_h + 44
    svg = SvgBuilder(width, height, theme_name)
    t = svg.t

    svg.text(24, 32, "Cross-language repositories, response gate, and editor features", size=15.5, weight="700")
    svg.text(24, 51, "Pinned source trees (27.5k–37.4k nonblank LOC), 30-probe validity gate, diagnostics, capabilities, and disk size", size=10.8, fill=t["muted"])
    marm_best_label = f"Marmennill {_xlang_ver(xlang_report, 'marmennill')} best"
    draw_legend_pill(svg, 608, 31, t["accent_fill"], t["accent_border"], marm_best_label)
    draw_legend_pill(svg, 768, 31, t["peer_win_fill"], t["group_rule"], "Peer best")
    svg.logo(width - 24 - 38, 14, 38)

    col_specs = [(srv, _xlang_ver(xlang_report, key), proj) for (key, srv, proj, _) in XLANG_WORKLOADS]
    table_bottom = draw_scorecard_table(
        svg, left_x=24, cat_w=88, metric_w=142, table_top=table_top,
        col_specs=col_specs, rows_spec=rows_spec, row_h=row_h, header_h=header_h, accent_cols=2, total_data_w=640.5,
    )

    svg.text(24, table_bottom + 24,
             "Raw JSON traces and SHA-256 digests: benchmarks/cross_language/results/0.21.0.json.",
             size=10.2, fill=t["muted"])
    return svg.finish()


def render_readme_overview(crystal_report, xlang_report, theme_name):
    """Compact 2-panel README overview (Crystal 4-repo comparison + 6-language startup/RAM)."""
    width = 920
    height = 468
    svg = SvgBuilder(width, height, theme_name)
    t = svg.t

    svg.text(24, 30, "Marmennill 0.21.0 benchmark overview", size=16.5, weight="700")
    svg.text(24, 48, "1,265 seeded Crystal LSP probes (suite v2) and six-language startup and memory", size=11.0, fill=t["muted"])
    svg.logo(width - 24 - 38, 13, 38)

    panel_y = 62
    panel_h = 374
    svg.rect(24, panel_y, 428, panel_h, fill=t["panel_bg"], stroke=t["border"], rx=2)
    svg.rect(468, panel_y, 428, panel_h, fill=t["panel_bg"], stroke=t["border"], rx=2)

    svg.text(38, panel_y + 22, "Crystal LSP accuracy under 200 ms", size=12.5, weight="600")
    svg.text(38, panel_y + 37, "263–270 saved-file queries per repository", size=10.5, fill=t["muted"])

    projs = [
        ("lavinmq", "33.4k LOC"),
        ("marmennill", "32.4k LOC"),
        ("kemal", "1.8k LOC"),
        ("crystal-db", "2.4k LOC"),
    ]
    for p_idx, (proj, p_tag) in enumerate(projs):
        gy = panel_y + 52 + p_idx * 79
        if p_idx > 0:
            svg.line(38, gy - 8, 438, gy - 8, stroke=t["grid"], stroke_width=0.8)
        sessions = {r["label"]: r for r in crystal_report["projects"][proj]}
        m_r = resolve_crystal_session(sessions, "marmennill (disk cache)")
        lw_r = resolve_crystal_session(sessions, "marmennill (lightweight)")
        clr_r = resolve_crystal_session(sessions, "clear-ls (disk cache)")
        mic_r = resolve_crystal_session(sessions, "microlite")
        cry_r = resolve_crystal_session(sessions, "crystalline")

        def steady_pct(r):
            q = r["latency_ms"]["steady"]
            return 100.0 * q["under_200"] / q["total"]

        clr_name = f'{_srv_ver_label("clear-ls")} (cfg)' if clr_r.get("mode") == "configured" else _srv_ver_label("clear-ls")
        mic_name = f'{_srv_ver_label("microlite")} (cfg)' if mic_r.get("mode") == "configured" else _srv_ver_label("microlite")
        cry_name = f'{_srv_ver_label("crystalline")}*' if cry_r.get("failure") else _srv_ver_label("crystalline")

        svg.text(38, gy + 11, proj, size=11, weight="700")
        svg.text(38, gy + 24, p_tag, size=9.3, fill=t["subtle"])

        bar_x, bar_max = 108, 172
        entries = [
            (f'{_srv_ver_label("marmennill")} (compiled)', steady_pct(m_r), t["bar_primary"], True, True),
            (f'{_srv_ver_label("marmennill")} (AST-only)', steady_pct(lw_r), t["bar_secondary"], True, False),
            (clr_name, steady_pct(clr_r), t["bar_peer"], False, False),
            (mic_name, steady_pct(mic_r), t["bar_peer"], False, False),
            (cry_name, steady_pct(cry_r), t["bar_peer_alt"], False, False),
        ]
        for e_idx, (ename, epct, efill, is_m, is_top) in enumerate(entries):
            ry = gy + e_idx * 13
            svg.rect(bar_x, ry, bar_max, 9.0, fill=t["bar_track"], rx=1)
            if epct > 0:
                svg.rect(bar_x, ry, max(2.0, bar_max * epct / 100.0), 9.0, fill=efill, rx=1)
            pct_s = f"{epct:.1f}%".replace(".0%", "%")
            svg.text(bar_x + bar_max + 6, ry + 8.0, f"{pct_s} {ename}", size=8.2,
                     fill=t["text"] if is_m else t["muted"], weight="700" if is_top else ("600" if is_m else "400"))

    svg.text(482, panel_y + 22, "Cross-language startup and memory", size=12.5, weight="600")
    svg.text(482, panel_y + 37, "First jump and steady/peak tree memory", size=10.5, fill=t["muted"])

    x_items = [
        (key, f'{srv} {_xlang_ver(xlang_report, key)} ({proj}, {xlang_report["projects"][key]["nonblank"] / 1000:.1f}k)')
        for key, srv, proj, _ in XLANG_WORKLOADS
    ]
    svg.text(482, panel_y + 59, "Cold first navigation (lower is better)", size=10.2, weight="600", fill=t["muted"])
    for idx, (key, label) in enumerate(x_items):
        d = xlang_report["projects"][key]
        is_m = key.startswith("crystal")
        ms = d["cold"]["first_ms"]
        ry = panel_y + 70 + idx * 19.0
        svg.text(660, ry + 9.5, label, size=8.2, fill=t["text"] if is_m else t["muted"],
                 weight="600" if is_m else "400", anchor="end")
        bx, bm = 666, 166
        svg.rect(bx, ry, bm, 10.5, fill=t["bar_track"], rx=1)
        svg.rect(bx, ry, max(2.0, bm * min(1.0, ms / 13000.0)), 10.5, fill=t["bar_primary"] if is_m else t["bar_peer"], rx=1)
        vtxt = f"{ms:.0f} ms" if ms < 1000 else f"{ms / 1000:.2f} s"
        svg.text(882, ry + 9.5, vtxt, size=9.0, fill=t["text"] if is_m else t["muted"],
                 weight="700" if idx == 0 else "400", anchor="end", mono=True)

    base_y = panel_y + 216
    svg.line(482, base_y - 12, 882, base_y - 12, stroke=t["grid"], stroke_width=0.8)
    svg.text(482, base_y + 2, "Process-tree memory: steady / peak (lower is better)", size=10.2, weight="600", fill=t["muted"])
    for idx, (key, label) in enumerate(x_items):
        d = xlang_report["projects"][key]
        is_m = key.startswith("crystal")
        st = d["cold"]["tree_mb"]
        pk = d["cold"]["peak_tree_mb"]
        ry = base_y + 13 + idx * 19.0
        svg.text(660, ry + 9.5, label, size=8.2, fill=t["text"] if is_m else t["muted"],
                 weight="600" if is_m else "400", anchor="end")
        bx, bm = 666, 152
        svg.rect(bx, ry, bm, 10.5, fill=t["bar_track"], rx=1)
        svg.rect(bx, ry, max(2.0, bm * min(1.0, pk / 4000.0)), 10.5,
                 fill=t["bar_primary_peak"] if is_m else t["bar_peer_peak"],
                 stroke=t["bar_primary_stroke"] if is_m else t["bar_peer"],
                 stroke_width=0.7, rx=1, opacity=0.34)
        svg.rect(bx, ry, max(2.0, bm * min(1.0, st / 4000.0)), 10.5, fill=t["bar_primary"] if is_m else t["bar_peer"], rx=1)
        svg.text(882, ry + 9.5, f"{st / 1000:.2f}/{pk / 1000:.2f}G", size=8.6,
                 fill=t["text"] if is_m else t["muted"], weight="600" if is_m else "400", anchor="end", mono=True)

    svg.text(24, height - 12,
             "Warm disk cache and configured library entry points where supported. *Crystalline 0.20.0 crashed on crystal-db (SIGSEGV). Full tables: RESULTS.md and CROSS_LANGUAGE.md.",
             size=9.3, fill=t["muted"])
    return svg.finish()


def build_all(crystal_report=None, xlang_report=None):
    if crystal_report is None:
        crystal_report = json.loads((HERE / "results/0.21.0.json").read_text(encoding="utf-8"))
    if xlang_report is None:
        xlang_report = json.loads((HERE / "cross_language/results/0.21.0.json").read_text(encoding="utf-8"))
    outputs = {}
    for theme in ("light", "dark"):
        outputs[f"crystal-overview-{theme}.svg"] = render_crystal_overview(crystal_report, theme)
        outputs[f"crystal-systems-{theme}.svg"] = render_crystal_systems(crystal_report, theme)
        outputs[f"crystal-projects-{theme}.svg"] = render_crystal_projects(crystal_report, theme)
        outputs[f"cross-language-scorecard-{theme}.svg"] = render_cross_language_scorecard(xlang_report, theme)
        outputs[f"cross-language-features-{theme}.svg"] = render_cross_language_features(xlang_report, theme)
        outputs[f"readme-overview-{theme}.svg"] = render_readme_overview(crystal_report, xlang_report, theme)
    return outputs


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="verify checked-in SVGs match generated output")
    args = parser.parse_args()
    outputs = build_all()
    if args.check:
        existing = {p.name for p in ASSETS.glob("*.svg")} if ASSETS.is_dir() else set()
        if existing != set(outputs):
            print(f"SVG asset mismatch: extra={sorted(existing - set(outputs))} missing={sorted(set(outputs) - existing)}", file=sys.stderr)
            sys.exit(1)
        for name, expected in outputs.items():
            path = ASSETS / name
            if not path.is_file() or path.read_text(encoding="utf-8") != expected:
                print(f"Outdated or missing SVG asset: {path}", file=sys.stderr)
                sys.exit(1)
        return
    ASSETS.mkdir(parents=True, exist_ok=True)
    for stale in ASSETS.glob("*.svg"):
        if stale.name not in outputs:
            stale.unlink()
    for name, content in outputs.items():
        (ASSETS / name).write_text(content, encoding="utf-8", newline="\n")


if __name__ == "__main__":
    main()
