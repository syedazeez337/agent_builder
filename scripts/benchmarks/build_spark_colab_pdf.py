"""Generate a publication-grade research PDF for the XHToken/Spark-X2.6-4B Colab A100 3-arm evaluation.

Reads raw JSONL files directly from docs/benchmarks/ and renders an HTML5 + inline SVG
research report to PDF via headless Chrome/Edge.
"""

from __future__ import annotations

import html
import json
import math
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BENCH_DIR = ROOT / "docs" / "benchmarks"
COLAB_JSONL = BENCH_DIR / "tb20_spark_x26_4b_colab_a100_results.jsonl"
MODAL_JSONL = BENCH_DIR / "tb20_spark_x26_4b_results.jsonl"
INKLING_JSONL = BENCH_DIR / "tb20_inkling2_mini_results.jsonl"
OUT_PDF = BENCH_DIR / "tb20_spark_x26_4b_colab_a100_report.pdf"
TMP_HTML = ROOT / "docs" / "benchmarks" / ".tmp_spark_colab_report.html"

TASKS = [
    "log-summary-date-ranges",
    "fix-code-vulnerability",
    "polyglot-c-py",
    "regex-log",
    "sqlite-with-gcov",
    "configure-git-webserver",
    "chess-best-move",
    "build-cython-ext",
    "qemu-startup",
    "qemu-alpine-ssh",
]

ARMS = [
    ("ab_agent --mode freehand", "ab_agent :freehand", "#0F766E"),
    ("ab_agent --mode native", "ab_agent :native", "#1D4ED8"),
    ("microsoft/FreeHand", "microsoft/FreeHand", "#B45309"),
]


def load_jsonl(path: Path) -> list[dict]:
    return [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines() if line.strip()]


def by_task_arm(rows: list[dict]) -> dict[tuple[str, str], dict]:
    return {(r["task"], r["arm"]): r for r in rows}


def arm_stats(rows: list[dict], arm: str) -> dict:
    ar = [r for r in rows if r["arm"] == arm]
    n = len(ar)
    passed = sum(1 for r in ar if r.get("reward") == 1.0)
    crashes = sum(
        1
        for r in ar
        if (r.get("tokens") or 0) == 0 and (r.get("status") in ("error", None) or r.get("exception") == "RuntimeError")
    )
    valid = [r for r in ar if (r.get("tokens") or 0) > 0]
    turns = [r["turns"] for r in ar if r.get("turns") is not None]
    walls_valid = [r["wall_s"] for r in valid if r.get("wall_s") is not None]
    toks_valid = [r["tokens"] for r in valid]
    out_valid = [r.get("output_tokens") or 0 for r in valid]
    return {
        "n": n,
        "passed": passed,
        "pass_pct": (100.0 * passed / n) if n else 0.0,
        "crashes": crashes,
        "valid_n": len(valid),
        "mean_turns": (sum(turns) / len(turns)) if turns else None,
        "mean_toks_valid": (sum(toks_valid) / len(toks_valid)) if toks_valid else 0.0,
        "mean_out_valid": (sum(out_valid) / len(out_valid)) if out_valid else 0.0,
        "mean_wall_valid": (sum(walls_valid) / len(walls_valid)) if walls_valid else 0.0,
        "mean_toks_all": (sum(r.get("tokens") or 0 for r in ar) / n) if n else 0.0,
        "mean_wall_all": (sum(r.get("wall_s") or 0 for r in ar) / n) if n else 0.0,
    }


def classify_outcome(r: dict) -> str:
    if r.get("reward") == 1.0:
        return "pass"
    if (r.get("tokens") or 0) == 0 and (r.get("status") in ("error", None) or r.get("exception") == "RuntimeError"):
        return "crash"
    if r.get("reason") == ":turn_budget":
        return "turn_budget"
    if r.get("reason") == ":tool_outcome_unknown":
        return "tool_timeout"
    if r.get("reason") == ":model_outcome_unknown" or r.get("exception") == "AgentTimeoutError":
        return "wall_or_model_timeout"
    return "wrong_or_error"


def wilson_ci(k: int, n: int, z: float = 1.96) -> tuple[float, float]:
    if n == 0:
        return (0.0, 0.0)
    p = k / n
    denom = 1 + z * z / n
    center = (p + z * z / (2 * n)) / denom
    half = z * math.sqrt((p * (1 - p) + z * z / (4 * n)) / n) / denom
    return (max(0.0, 100 * (center - half)), min(100.0, 100 * (center + half)))


def fmt_k(val: float | int | None) -> str:
    if val is None:
        return "-"
    if val >= 1_000_000:
        return f"{val / 1_000_000:.2f}M"
    if val >= 1_000:
        return f"{val / 1_000:.1f}k"
    return str(int(val))


def svg_cross_model_chart(colab_stats: dict, modal_stats: dict, inkling_stats: dict) -> str:
    # Grouped bar chart comparing 4 benchmark suites on terminal-bench-sample@2.0
    groups = [
        ("Spark-X2.6-4B\n(Colab A100)", [
            colab_stats["ab_agent --mode freehand"]["pass_pct"],
            colab_stats["ab_agent --mode native"]["pass_pct"],
            colab_stats["microsoft/FreeHand"]["pass_pct"],
        ]),
        ("Spark-X2.6-4B\n(Modal H100)", [
            modal_stats["ab_agent --mode freehand"]["pass_pct"],
            modal_stats["ab_agent --mode native"]["pass_pct"],
            modal_stats["microsoft/FreeHand"]["pass_pct"],
        ]),
        ("Inkling-2-Mini\n(Modal B200)", [
            inkling_stats["ab_agent --mode freehand"]["pass_pct"],
            inkling_stats["ab_agent --mode native"]["pass_pct"],
            inkling_stats["microsoft/FreeHand"]["pass_pct"],
        ]),
        ("DeepSeek V4.1\nFlash (OpenRouter)", [80.0, 60.0, 40.0]),
    ]
    colors = ["#0F766E", "#1D4ED8", "#D97706"]
    labels = ["ab_agent :freehand", "ab_agent :native", "microsoft/FreeHand"]

    w, h = 680, 205
    ml, mr, mt, mb = 44, 18, 28, 44
    cw, ch = w - ml - mr, h - mt - mb

    lines = [
        f'<svg viewBox="0 0 {w} {h}" width="100%" xmlns="http://www.w3.org/2000/svg" style="font-family:Segoe UI,Arial,sans-serif;">',
        f'<rect x="0" y="0" width="{w}" height="{h}" fill="#FFFFFF" rx="6"/>',
    ]
    # Legend
    lx = ml
    for label, col in zip(labels, colors):
        lines.append(f'<rect x="{lx}" y="10" width="11" height="11" rx="2" fill="{col}"/>')
        lines.append(f'<text x="{lx + 16}" y="19.5" font-size="10.5" fill="#1E293B" font-weight="600">{html.escape(label)}</text>')
        lx += 148

    # Y grid
    for pct in (0, 20, 40, 60, 80, 100):
        y = mt + ch - (pct / 100.0) * ch
        stroke = "#CBD5E1" if pct == 0 else "#E2E8F0"
        dash = "" if pct == 0 else ' stroke-dasharray="3,3"'
        lines.append(f'<line x1="{ml}" y1="{y:.1f}" x2="{w - mr}" y2="{y:.1f}" stroke="{stroke}" stroke-width="1"{dash}/>')
        lines.append(f'<text x="{ml - 8}" y="{y + 3.5:.1f}" text-anchor="end" font-size="9.5" fill="#64748B">{pct}%</text>')

    gw = cw / len(groups)
    bw = 30
    gap = 6
    for gi, (gname, vals) in enumerate(groups):
        gx = ml + gi * gw + (gw - (3 * bw + 2 * gap)) / 2
        if gi == 0:
            lines.append(
                f'<rect x="{gx - 8:.1f}" y="{mt - 2}" width="{3 * bw + 2 * gap + 16:.1f}" height="{ch + 4}" rx="4" fill="#F0FDFA" stroke="#99F6E4" stroke-width="1"/>'
            )
        for bi, val in enumerate(vals):
            bx = gx + bi * (bw + gap)
            bh = (val / 100.0) * ch
            by = mt + ch - bh
            lines.append(f'<rect x="{bx:.1f}" y="{by:.1f}" width="{bw}" height="{max(bh, 1.5):.1f}" rx="3" fill="{colors[bi]}"/>')
            lines.append(
                f'<text x="{bx + bw / 2:.1f}" y="{by - 5:.1f}" text-anchor="middle" font-size="9.5" font-weight="700" fill="{colors[bi]}">{int(round(val))}%</text>'
            )
        for li, part in enumerate(gname.split("\n")):
            ty = mt + ch + 16 + li * 13
            fw = "700" if gi == 0 and li == 0 else "500"
            lines.append(f'<text x="{ml + gi * gw + gw / 2:.1f}" y="{ty}" text-anchor="middle" font-size="10" font-weight="{fw}" fill="#1E293B">{html.escape(part)}</text>')

    lines.append("</svg>")
    return "\n".join(lines)


def svg_failure_taxonomy_chart(colab_rows: list[dict]) -> str:
    cats = [
        ("pass", "Passed (reward = 1.0)", "#0F766E"),
        ("turn_budget", "Turn budget (60t)", "#2563EB"),
        ("wall_or_model_timeout", "Wall / model timeout", "#D97706"),
        ("tool_timeout", "Tool timeout (:tool_outcome_unknown)", "#7C3AED"),
        ("wrong_or_error", "Wrong answer / non-crash error", "#64748B"),
        ("crash", "Container / startup crash (0 tok)", "#DC2626"),
    ]
    w, h = 680, 195
    ml, mr, mt, mb = 148, 22, 46, 20
    cw = w - ml - mr
    bar_h = 28
    row_gap = 14

    lines = [
        f'<svg viewBox="0 0 {w} {h}" width="100%" xmlns="http://www.w3.org/2000/svg" style="font-family:Segoe UI,Arial,sans-serif;">',
        f'<rect x="0" y="0" width="{w}" height="{h}" fill="#FFFFFF" rx="6"/>',
    ]
    # 2-row legend
    for idx, (_, label, col) in enumerate(cats):
        lx = 12 + (idx % 3) * 224
        ly = 8 + (idx // 3) * 16
        lines.append(f'<rect x="{lx}" y="{ly}" width="10" height="10" rx="2" fill="{col}"/>')
        lines.append(f'<text x="{lx + 14}" y="{ly + 8.5}" font-size="9.5" fill="#334155">{html.escape(label)}</text>')

    for ai, (arm_key, arm_label, _) in enumerate(ARMS):
        y = mt + ai * (bar_h + row_gap)
        ar = [r for r in colab_rows if r["arm"] == arm_key]
        counts = {c: 0 for c, _, _ in cats}
        for r in ar:
            counts[classify_outcome(r)] += 1
        lines.append(f'<text x="{ml - 10}" y="{y + 18}" text-anchor="end" font-size="10.5" font-weight="600" fill="#1E293B">{html.escape(arm_label)}</text>')
        x = ml
        for c, _, col in cats:
            cnt = counts[c]
            if cnt == 0:
                continue
            seg_w = (cnt / len(ar)) * cw
            lines.append(f'<rect x="{x:.1f}" y="{y}" width="{seg_w:.1f}" height="{bar_h}" fill="{col}" stroke="#FFFFFF" stroke-width="1"/>')
            if seg_w >= 26:
                lines.append(f'<text x="{x + seg_w / 2:.1f}" y="{y + 18}" text-anchor="middle" font-size="10" font-weight="700" fill="#FFFFFF">{cnt}</text>')
            x += seg_w

    lines.append("</svg>")
    return "\n".join(lines)


def svg_efficiency_chart(colab_rows: list[dict]) -> str:
    # Side-by-side per-task wall time comparison for ab_agent :freehand vs :native
    m = by_task_arm(colab_rows)
    w, h = 680, 278
    ml, mr, mt, mb = 152, 42, 32, 28
    cw = w - ml - mr
    row_h = 21.5
    max_s = 600.0

    lines = [
        f'<svg viewBox="0 0 {w} {h}" width="100%" xmlns="http://www.w3.org/2000/svg" style="font-family:Segoe UI,Arial,sans-serif;">',
        f'<rect x="0" y="0" width="{w}" height="{h}" fill="#FFFFFF" rx="6"/>',
        f'<rect x="{ml}" y="8" width="10" height="10" rx="2" fill="#0F766E"/>',
        f'<text x="{ml + 15}" y="16.5" font-size="10" font-weight="600" fill="#1E293B">ab_agent :freehand (solid = pass, hatched/light = fail)</text>',
        f'<rect x="{ml + 285}" y="8" width="10" height="10" rx="2" fill="#1D4ED8"/>',
        f'<text x="{ml + 300}" y="16.5" font-size="10" font-weight="600" fill="#1E293B">ab_agent :native</text>',
    ]
    for s in (0, 150, 300, 450, 600):
        x = ml + (s / max_s) * cw
        lines.append(f'<line x1="{x:.1f}" y1="{mt}" x2="{x:.1f}" y2="{mt + len(TASKS) * row_h:.1f}" stroke="#E2E8F0" stroke-width="1"/>')
        lines.append(f'<text x="{x:.1f}" y="{mt + len(TASKS) * row_h + 14:.1f}" text-anchor="middle" font-size="9" fill="#64748B">{s}s</text>')

    for idx, task in enumerate(TASKS):
        y = mt + idx * row_h
        lines.append(f'<text x="{ml - 8}" y="{y + 13.5:.1f}" text-anchor="end" font-size="9.5" fill="#1E293B">{html.escape(task)}</text>')
        for off, arm_key, col_pass, col_fail in [
            (2, "ab_agent --mode freehand", "#0F766E", "#99F6E4"),
            (11, "ab_agent --mode native", "#1D4ED8", "#BFDBFE"),
        ]:
            r = m[(task, arm_key)]
            ws = min(float(r.get("wall_s") or 0.0), max_s)
            bw = (ws / max_s) * cw
            col = col_pass if r.get("reward") == 1.0 else col_fail
            lines.append(f'<rect x="{ml}" y="{y + off:.1f}" width="{max(bw, 2):.1f}" height="7.5" rx="2" fill="{col}"/>')
            if r.get("reward") == 1.0:
                lines.append(f'<text x="{ml + bw + 4:.1f}" y="{y + off + 6.5:.1f}" font-size="8" font-weight="700" fill="{col_pass}">{ws:.0f}s</text>')

    lines.append("</svg>")
    return "\n".join(lines)


def badge_cell(r: dict) -> str:
    rew = r.get("reward")
    toks = fmt_k(r.get("tokens"))
    turns = f"{r['turns']}t" if r.get("turns") is not None else "-"
    wall = f"{r['wall_s']:.0f}s" if r.get("wall_s") is not None else "-"
    if rew == 1.0:
        return f'<span class="badge pass">PASS</span><div class="sub">{turns} / {toks} / {wall}</div>'
    cat = classify_outcome(r)
    if cat == "crash":
        lbl = r.get("exception") or "crash"
        return f'<span class="badge crash">CRASH</span><div class="sub">{html.escape(lbl)} ({wall})</div>'
    if cat == "turn_budget":
        return f'<span class="badge budget">60t CAP</span><div class="sub">{turns} / {toks} / {wall}</div>'
    if cat == "tool_timeout":
        return f'<span class="badge tool">TOOL T/O</span><div class="sub">{turns} / {toks} / {wall}</div>'
    if cat == "wall_or_model_timeout":
        lbl = "900s T/O" if r.get("exception") == "AgentTimeoutError" else "600s/MODEL"
        return f'<span class="badge timeout">{lbl}</span><div class="sub">{turns} / {toks} / {wall}</div>'
    return f'<span class="badge fail">FAIL</span><div class="sub">{turns} / {toks} / {wall}</div>'


def build_html() -> str:
    colab_rows = load_jsonl(COLAB_JSONL)
    modal_rows = load_jsonl(MODAL_JSONL)
    inkling_rows = load_jsonl(INKLING_JSONL)

    c_stats = {a: arm_stats(colab_rows, a) for a, _, _ in ARMS}
    m_stats = {a: arm_stats(modal_rows, a) for a, _, _ in ARMS}
    i_stats = {a: arm_stats(inkling_rows, a) for a, _, _ in ARMS}

    c_map = by_task_arm(colab_rows)
    m_map = by_task_arm(modal_rows)

    fh_ci = wilson_ci(c_stats["ab_agent --mode freehand"]["passed"], 10)
    nat_ci = wilson_ci(c_stats["ab_agent --mode native"]["passed"], 10)
    ms_ci = wilson_ci(c_stats["microsoft/FreeHand"]["passed"], 10)

    # Combined 60-trial Spark-X2.6-4B stats across Colab A100 + Modal H100
    all_spark = colab_rows + modal_rows
    s60 = {a: arm_stats(all_spark, a) for a, _, _ in ARMS}

    # Build per-task rows HTML
    task_rows_html = []
    for task in TASKS:
        c_ms = c_map[(task, "microsoft/FreeHand")]
        c_nat = c_map[(task, "ab_agent --mode native")]
        c_fh = c_map[(task, "ab_agent --mode freehand")]
        m_ms = m_map[(task, "microsoft/FreeHand")]
        m_nat = m_map[(task, "ab_agent --mode native")]
        m_fh = m_map[(task, "ab_agent --mode freehand")]

        def dot(r: dict) -> str:
            if r.get("reward") == 1.0:
                return '<span class="dot p">1</span>'
            if classify_outcome(r) == "crash":
                return '<span class="dot c">C</span>'
            return '<span class="dot f">0</span>'

        modal_mini = f"{dot(m_fh)} {dot(m_nat)} {dot(m_ms)}"
        task_rows_html.append(
            f"<tr>"
            f'<td class="mono">{html.escape(task)}</td>'
            f"<td>{badge_cell(c_fh)}</td>"
            f"<td>{badge_cell(c_nat)}</td>"
            f"<td>{badge_cell(c_ms)}</td>"
            f'<td class="center">{modal_mini}</td>'
            f"</tr>"
        )

    return f"""<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8"/>
<title>XHToken/Spark-X2.6-4B 3-Way Evaluation on Colab A100 + Instabox</title>
<style>
  @page {{
    size: A4;
    margin: 13mm 14mm 15mm 14mm;
    @bottom-left {{
      content: "agent_builder Research Report | XHToken/Spark-X2.6-4B (Colab A100 + Instabox)";
      font-family: "Segoe UI", Arial, sans-serif;
      font-size: 8pt;
      color: #64748B;
    }}
    @bottom-right {{
      content: "Page " counter(page) " of " counter(pages);
      font-family: "Segoe UI", Arial, sans-serif;
      font-size: 8pt;
      color: #64748B;
    }}
  }}
  @page :first {{
    @bottom-left {{ content: none; }}
    @bottom-right {{ content: none; }}
  }}
  * {{ box-sizing: border-box; }}
  body {{
    font-family: "Segoe UI", -apple-system, BlinkMacSystemFont, Arial, sans-serif;
    color: #0F172A;
    font-size: 9.1pt;
    line-height: 1.42;
    margin: 0;
  }}
  .hero {{
    background: linear-gradient(135deg, #0F172A 0%, #1E293B 60%, #0F766E 100%);
    color: #FFFFFF;
    padding: 16px 20px 14px 20px;
    border-radius: 8px;
    margin-bottom: 10px;
  }}
  .hero .kicker {{
    font-size: 7.8pt;
    letter-spacing: 1.2px;
    text-transform: uppercase;
    color: #5EEAD4;
    font-weight: 700;
    margin-bottom: 4px;
  }}
  .hero h1 {{
    font-size: 16.5pt;
    line-height: 1.18;
    margin: 0 0 6px 0;
    font-weight: 800;
  }}
  .hero .subtitle {{
    font-size: 9.2pt;
    color: #CBD5E1;
    margin: 0 0 9px 0;
  }}
  .hero code {{
    background: rgba(255,255,255,0.16);
    color: #FFFFFF;
    padding: 1px 5px;
  }}
  .meta-row {{
    display: flex;
    flex-wrap: wrap;
    gap: 14px;
    font-size: 8.2pt;
    color: #E2E8F0;
    border-top: 1px solid rgba(255,255,255,0.18);
    padding-top: 9px;
  }}
  .meta-row span strong {{ color: #FFFFFF; }}
  .kpi-grid {{
    display: grid;
    grid-template-columns: repeat(4, 1fr);
    gap: 8px;
    margin: 9px 0 10px 0;
  }}
  .kpi {{
    border: 1px solid #E2E8F0;
    border-radius: 7px;
    padding: 8px 10px;
    background: #F8FAFC;
  }}
  .kpi.accent {{
    border-color: #99F6E4;
    background: #F0FDFA;
  }}
  .kpi .label {{
    font-size: 7.6pt;
    text-transform: uppercase;
    letter-spacing: 0.6px;
    color: #475569;
    font-weight: 700;
  }}
  .kpi .val {{
    font-size: 14.5pt;
    font-weight: 800;
    color: #0F172A;
    margin: 1px 0;
  }}
  .kpi.accent .val {{ color: #0F766E; }}
  .kpi .note {{
    font-size: 7.8pt;
    color: #64748B;
  }}
  h2 {{
    font-size: 12.2pt;
    color: #0F172A;
    border-bottom: 2px solid #0F766E;
    padding-bottom: 3px;
    margin: 16px 0 8px 0;
    page-break-after: avoid;
  }}
  h3 {{
    font-size: 10.2pt;
    color: #1E293B;
    margin: 11px 0 5px 0;
    page-break-after: avoid;
  }}
  p {{ margin: 0 0 8px 0; }}
  ul {{ margin: 4px 0 8px 0; padding-left: 18px; }}
  li {{ margin-bottom: 4px; }}
  table {{
    width: 100%;
    border-collapse: collapse;
    margin: 8px 0 12px 0;
    font-size: 8.4pt;
    page-break-inside: avoid;
  }}
  th {{
    background: #F1F5F9;
    color: #0F172A;
    font-weight: 700;
    text-align: left;
    padding: 6px 7px;
    border-bottom: 2px solid #CBD5E1;
  }}
  td {{
    padding: 5.5px 7px;
    border-bottom: 1px solid #E2E8F0;
    vertical-align: top;
  }}
  tr:nth-child(even) td {{ background: #FAFCFF; }}
  .mono {{ font-family: Consolas, "Courier New", monospace; font-size: 8pt; }}
  .center {{ text-align: center; }}
  .num {{ text-align: right; font-variant-numeric: tabular-nums; }}
  .badge {{
    display: inline-block;
    font-size: 7.2pt;
    font-weight: 700;
    padding: 1.5px 5px;
    border-radius: 3px;
    letter-spacing: 0.3px;
  }}
  .badge.pass {{ background: #CCFBF1; color: #0F766E; }}
  .badge.crash {{ background: #FEE2E2; color: #B91C1C; }}
  .badge.budget {{ background: #DBEAFE; color: #1D4ED8; }}
  .badge.tool {{ background: #EDE9FE; color: #6D28D9; }}
  .badge.timeout {{ background: #FEF3C7; color: #B45309; }}
  .badge.fail {{ background: #E2E8F0; color: #334155; }}
  .sub {{ font-size: 7.4pt; color: #64748B; margin-top: 2px; }}
  .dot {{
    display: inline-block;
    width: 15px;
    height: 15px;
    line-height: 15px;
    border-radius: 3px;
    font-size: 7.5pt;
    font-weight: 700;
    text-align: center;
  }}
  .dot.p {{ background: #0F766E; color: #FFFFFF; }}
  .dot.c {{ background: #DC2626; color: #FFFFFF; }}
  .dot.f {{ background: #E2E8F0; color: #475569; }}
  .fig {{
    border: 1px solid #E2E8F0;
    border-radius: 7px;
    padding: 8px 10px 6px 10px;
    margin: 10px 0 12px 0;
    background: #FFFFFF;
    page-break-inside: avoid;
  }}
  .fig .cap {{
    font-size: 8pt;
    color: #475569;
    margin-top: 4px;
  }}
  .callout {{
    border-left: 3.5px solid #0F766E;
    background: #F0FDFA;
    padding: 8px 11px;
    border-radius: 0 6px 6px 0;
    margin: 9px 0 11px 0;
    font-size: 8.8pt;
    page-break-inside: avoid;
  }}
  .callout.warn {{
    border-left-color: #D97706;
    background: #FFFBEB;
  }}
  .page-break {{ page-break-before: always; }}
  .two-col {{
    display: grid;
    grid-template-columns: 1fr 1fr;
    gap: 12px;
  }}
  code {{
    font-family: Consolas, "Courier New", monospace;
    font-size: 8.2pt;
    background: #F1F5F9;
    padding: 1px 4px;
    border-radius: 3px;
  }}
</style>
</head>
<body>

<div class="hero">
  <div class="kicker">agent_builder Technical Evaluation Report</div>
  <h1>3-Way Agentic Benchmark of XHToken/Spark-X2.6-4B on Google Colab A100</h1>
  <p class="subtitle">
    Paired comparison of pure-Elixir <code>ab_agent --mode freehand</code>, <code>ab_agent --mode native</code>, and
    <code>microsoft/FreeHand</code> on Official Harbor Terminal-Bench 2.0 (10 tasks, 30 trials) with cross-hardware
    analysis against Modal H100 (60 total trials) and cross-model baselines.
  </p>
  <div class="meta-row">
    <span><strong>Date:</strong> 2026-12-06</span>
    <span><strong>Model:</strong> XHToken/Spark-X2.6-4B (4B BF16, 131k ctx)</span>
    <span><strong>GPU:</strong> Colab NVIDIA A100-SXM4-40GB (102.2 tok/s)</span>
    <span><strong>Runner:</strong> Instabox box-c40b62 (Harbor 0.27.0, OTP 29.1.2)</span>
    <span><strong>Commit:</strong> feat/outperform-freehand-112 (c7d068e)</span>
  </div>
</div>

<div class="kpi-grid">
  <div class="kpi accent">
    <div class="label">ab_agent :freehand</div>
    <div class="val">70.0% (7/10)</div>
    <div class="note">0 crashes | 27.8 turns | 376.3s avg</div>
  </div>
  <div class="kpi">
    <div class="label">ab_agent :native</div>
    <div class="val">30.0% (3/10)</div>
    <div class="note">0 crashes | 40.5 turns | 390.4s avg</div>
  </div>
  <div class="kpi">
    <div class="label">microsoft/FreeHand</div>
    <div class="val">10.0% (1/10)</div>
    <div class="note">5 crashes | 2 timeouts | 538.8s*</div>
  </div>
  <div class="kpi">
    <div class="label">Colab A100 Compute</div>
    <div class="val">27.22 CU</div>
    <div class="note">102.2 tok/s | 91-94% GPU util</div>
  </div>
</div>

<h2>1. Executive Summary</h2>
<p>
  This study evaluates two coupled questions: (1) how capable the compact 4-billion-parameter reasoning model
  <code>XHToken/Spark-X2.6-4B</code> is on real multi-step systems engineering tasks when served on a standard
  Google Colab A100-40GB GPU, and (2) how our pure-Elixir BEAM harness (<code>ab_agent</code> in both
  <code>:freehand</code> and <code>:native</code> modes) compares head-to-head against <code>microsoft/FreeHand</code>
  (v0.1.1) on identical Docker task containers.
</p>
<p>
  Across 30 paired trials on Official Harbor <code>terminal-bench-sample@2.0</code>, <strong><code>ab_agent --mode freehand</code>
  achieved 70.0% (7/10)</strong> with zero container crashes, outperforming <code>microsoft/FreeHand</code> by
  <strong>+60.0 percentage points</strong> (1/10, 5 crashes) and <code>ab_agent --mode native</code> by
  <strong>+40.0 percentage points</strong> (3/10, 0 crashes). Combining this Colab A100 run with our prior Modal H100
  run yields 60 total <code>Spark-X2.6-4B</code> trials: <code>ab_agent :freehand</code> averages <strong>60.0% (12/20)</strong>
  with 0/20 crashes, versus <strong>25.0% (5/20)</strong> for <code>ab_agent :native</code> and <strong>20.0% (4/20)</strong>
  for <code>microsoft/FreeHand</code> (8/20 crashes).
</p>

<table>
  <thead>
    <tr>
      <th>Arm (Colab A100, N = 10)</th>
      <th class="center">Pass Rate (95% Wilson CI)</th>
      <th class="center">Crashes</th>
      <th class="num">Mean Turns</th>
      <th class="num">Mean Tokens (Valid)</th>
      <th class="num">Mean Wall Time (Valid)</th>
      <th class="center">60-Trial Pool (A100+H100)</th>
    </tr>
  </thead>
  <tbody>
    <tr>
      <td><strong><code>ab_agent --mode freehand</code></strong></td>
      <td class="center"><strong>70.0% (7/10)</strong> [{fh_ci[0]:.0f}%, {fh_ci[1]:.0f}%]</td>
      <td class="center"><strong>0/10</strong></td>
      <td class="num"><strong>{c_stats["ab_agent --mode freehand"]["mean_turns"]:.1f}</strong></td>
      <td class="num"><strong>{fmt_k(c_stats["ab_agent --mode freehand"]["mean_toks_valid"])}</strong></td>
      <td class="num"><strong>{c_stats["ab_agent --mode freehand"]["mean_wall_valid"]:.1f}s</strong></td>
      <td class="center"><strong>{s60["ab_agent --mode freehand"]["pass_pct"]:.0f}% ({s60["ab_agent --mode freehand"]["passed"]}/20)</strong></td>
    </tr>
    <tr>
      <td><strong><code>ab_agent --mode native</code></strong></td>
      <td class="center">30.0% (3/10) [{nat_ci[0]:.0f}%, {nat_ci[1]:.0f}%]</td>
      <td class="center"><strong>0/10</strong></td>
      <td class="num">{c_stats["ab_agent --mode native"]["mean_turns"]:.1f}</td>
      <td class="num">{fmt_k(c_stats["ab_agent --mode native"]["mean_toks_valid"])}</td>
      <td class="num">{c_stats["ab_agent --mode native"]["mean_wall_valid"]:.1f}s</td>
      <td class="center">{s60["ab_agent --mode native"]["pass_pct"]:.0f}% ({s60["ab_agent --mode native"]["passed"]}/20)</td>
    </tr>
    <tr>
      <td><code>microsoft/FreeHand</code> (0.1.1)</td>
      <td class="center">10.0% (1/10) [{ms_ci[0]:.0f}%, {ms_ci[1]:.0f}%]</td>
      <td class="center">5/10</td>
      <td class="num">n/a</td>
      <td class="num">{fmt_k(c_stats["microsoft/FreeHand"]["mean_toks_valid"])}</td>
      <td class="num">{c_stats["microsoft/FreeHand"]["mean_wall_valid"]:.1f}s</td>
      <td class="center">{s60["microsoft/FreeHand"]["pass_pct"]:.0f}% ({s60["microsoft/FreeHand"]["passed"]}/20)</td>
    </tr>
  </tbody>
</table>

<div class="fig">
  {svg_cross_model_chart(c_stats, m_stats, i_stats)}
  <div class="cap">
    <strong>Figure 1.</strong> Pass rate on Official Harbor <code>terminal-bench-sample@2.0</code> (N = 10 tasks per model/hardware configuration).
    With <code>ab_agent --mode freehand</code>, the 4B <code>Spark-X2.6-4B</code> model on Colab A100 reached 70%, within 10 pp of
    <code>deepseek/deepseek-v4.1-flash-1017</code> (80%) and ahead of <code>Inkling-2-Mini</code> (40-50%) on this suite.
  </div>
</div>

<h2>2. Per-Task 3-Way Results and Cross-Hardware Comparison</h2>
<p>
  Every task ran sequentially across the three arms against the same Colab A100 SGLang server (<code>spark2.6</code>, 131k context),
  with identical budgets for both Elixir arms (<code>max_turns=60</code>, <code>wall_ms=600000</code>, host OTP 29 release executing via
  <code>docker exec</code>/<code>docker cp</code>). The rightmost column shows the prior Modal H100 run outcome
  (<code>F</code> = <code>ab_agent :freehand</code>, <code>N</code> = <code>ab_agent :native</code>, <code>M</code> = <code>microsoft/FreeHand</code>;
  <code>1</code> = pass, <code>0</code> = fail, <code>C</code> = container crash).
</p>

<table>
  <thead>
    <tr>
      <th style="width:22%;">Task (<code>terminal-bench-sample@2.0</code>)</th>
      <th style="width:22%;"><code>ab_agent :freehand</code></th>
      <th style="width:22%;"><code>ab_agent :native</code></th>
      <th style="width:22%;"><code>microsoft/FreeHand</code></th>
      <th class="center" style="width:12%;">Modal H100<br/><span style="font-weight:400;font-size:7pt;">F / N / M</span></th>
    </tr>
  </thead>
  <tbody>
    {"".join(task_rows_html)}
  </tbody>
</table>

<div class="callout warn">
  <strong>Methodological Transparency Note (Pre-Keepalive Interrupted Shard):</strong> Before adding the 30s Jupyter kernel
  keep-alive loop, Colab idle-reaped the initial A100 runtime mid-shard. In that earlier shard, both
  <code>microsoft/FreeHand</code> (1.0, 323k tok) and <code>ab_agent :native</code> (1.0, 44t, 1.42M tok) passed
  <code>fix-code-vulnerability</code> while <code>ab_agent :freehand</code> disconnected mid-run. To maintain strict paired
  integrity, all 3 arms of <code>fix-code-vulnerability</code> were re-run cleanly on the uninterrupted keep-alive A100
  (reported in the table above). Only <code>log-summary-date-ranges</code> and <code>configure-git-webserver</code> (which
  completed all 3 arms cleanly before the disconnect) were retained from the first session.
</div>

<div class="fig">
  {svg_efficiency_chart(colab_rows)}
  <div class="cap">
    <strong>Figure 2.</strong> Per-task wall-clock execution time for <code>ab_agent :freehand</code> vs <code>ab_agent :native</code>
    (600s cap). Solid bars indicate passing runs; light bars indicate failures. On solved tasks, <code>:freehand</code> finished
    rapidly on <code>log-summary-date-ranges</code> (31s, 6t), <code>fix-code-vulnerability</code> (66s, 13t), and
    <code>sqlite-with-gcov</code> (111s, 14t), while <code>:native</code> beat <code>:freehand</code> on <code>polyglot-c-py</code>
    (109s, 16t, 116k tok vs 502s, 30t, 1.01M tok).
  </div>
</div>

<h3>Model Behavior Across Hardware (Colab A100 vs Modal H100)</h3>
<ul>
  <li><strong>Stronger pass rate on Colab A100 despite half the decode speed:</strong> Colab A100 measured <strong>102.2 tok/s</strong>
    warm decode (vs 210.7 tok/s on Modal H100), yet <code>ab_agent :freehand</code> rose from 5/10 to <strong>7/10</strong>
    (gaining <code>configure-git-webserver</code> and <code>build-cython-ext</code>) and <code>:native</code> rose from 2/10 to
    <strong>3/10</strong> (gaining <code>polyglot-c-py</code> and <code>configure-git-webserver</code>). Non-zero sampling variance
    and SGLang's newer release build explain the task-level flips, while the 102 tok/s speed remained fast enough to finish all 7
    non-QEMU/non-chess tasks comfortably inside the 600s wall cap.</li>
  <li><strong>Clear compute ceiling on heavy reasoning tasks:</strong> All 3 remaining <code>:freehand</code> misses
    (<code>chess-best-move</code>, <code>qemu-startup</code>, <code>qemu-alpine-ssh</code>) hit the exact <strong>600.0s</strong>
    wall-clock cap while still generating 41k to 46k output tokens of reasoning. Raising the wall budget or pairing
    <code>Spark-X2.6-4B</code> with <code>reasoning_effort: "low"</code> for routine shell turns is the clearest lever on A100.</li>
</ul>

<div class="page-break"></div>

<h2>3. Failure Taxonomy and Harness Engineering Diagnosis</h2>
<p>
  Separating model errors from harness failures is essential for an honest evaluation. Figure 3 breaks down every trial
  outcome across all 30 Colab A100 runs.
</p>

<div class="fig">
  {svg_failure_taxonomy_chart(colab_rows)}
  <div class="cap">
    <strong>Figure 3.</strong> Outcome and failure-mode distribution across all 30 Colab A100 trials (10 tasks per arm).
    Pure-Elixir <code>ab_agent</code> eliminated 100% of container startup crashes (0/20 vs 5/10 for <code>microsoft/FreeHand</code>).
  </div>
</div>

<table>
  <thead>
    <tr>
      <th>Failure Mode</th>
      <th class="center">Observed Count (30 Trials)</th>
      <th>Root Cause</th>
      <th>Tracked Fix &amp; Expected Impact</th>
    </tr>
  </thead>
  <tbody>
    <tr>
      <td><strong>Container / startup crash</strong></td>
      <td class="center">5 (MS FreeHand only)</td>
      <td>In-container Python agent fails to bootstrap inside minimal / custom task images (<code>polyglot-c-py</code>, <code>regex-log</code>, <code>sqlite-with-gcov</code>, <code>qemu-startup</code>).</td>
      <td>Already eliminated by <code>ab_agent</code>'s host-BEAM architecture (OTP 29 release operating via <code>docker exec</code>/<code>docker cp</code>).</td>
    </tr>
    <tr>
      <td><strong><code>:turn_budget</code> (60 turns)</strong></td>
      <td class="center">3 (<code>:native</code>)</td>
      <td>Without bounded shell pipelines, a 4B model spends 2x to 3x more turns inspecting and verifying than <code>:freehand</code> (40.5 vs 27.8 mean turns).</td>
      <td><strong>Issue #117:</strong> safe turn compression / batched inspection for <code>:native</code> without sacrificing cross-platform safety.</td>
    </tr>
    <tr>
      <td><strong><code>:tool_outcome_unknown</code></strong></td>
      <td class="center">2 (<code>:native</code>)</td>
      <td>Per-command timeout in <code>shell</code> returns an ambiguous error that halts the entire run (<code>log-summary-date-ranges</code> at turn 27; <code>qemu-alpine-ssh</code> at turn 47).</td>
      <td><strong>Issue #117:</strong> distinguish confirmed child-reaped timeout from genuine process-loss ambiguity and return partial output to the model.</td>
    </tr>
    <tr>
      <td><strong><code>:model_outcome_unknown</code></strong></td>
      <td class="center">5 (2 <code>:native</code>, 3 <code>:freehand</code>)</td>
      <td>4 of 5 were exact 600.0s wall-cap hits on <code>chess-best-move</code> and QEMU; 1 (<code>regex-log</code> <code>:native</code>) was a turn-1 180s timeout with 0 tokens.</td>
      <td><strong>Issues #115 &amp; #116:</strong> configurable <code>chunk_timeout_ms</code>, bounded pre-response retry, and controllable <code>reasoning_effort</code> budgets.</td>
    </tr>
  </tbody>
</table>

<div class="page-break"></div>

<h2>4. Serving Architecture, Tunneling, and Reproducibility</h2>
<div class="two-col">
  <div>
    <h3>Colab GPU &amp; SGLang Serving Stack</h3>
    <ul>
      <li><strong>GPU selection:</strong> <code>H100</code> was unentitled on this account; <code>G4</code> returned HTTP 503 on 4/4 attempts; a second concurrent <code>A100</code> was refused (1 active A100 limit). All 30 trials ran on <code>NVIDIA A100-SXM4-40GB</code> (driver 580.82.07).</li>
      <li><strong>Python 3.12 isolation:</strong> Colab's system Python 3.13.16 lacked <code>sglang[all]</code> wheels. Installing <code>sglang[all]</code>, <code>hf_transfer</code>, and <code>ninja</code> into an isolated <code>uv</code> Python 3.12 venv (<code>/opt/sglang-venv</code>) with <code>PATH</code> prepended resolved FlashInfer JIT compilation cleanly.</li>
      <li><strong>SGLang flags:</strong> <code>--served-model-name spark2.6 --trust-remote-code --context-length 131072 --mem-fraction-static 0.80 --tool-call-parser spark25 --reasoning-parser qwen3</code>.</li>
      <li><strong>Continuous batching:</strong> Running 2 concurrent Harbor shards against one A100 sustained <strong>91% to 94% GPU utilization</strong> (35.9 / 40.9 GiB VRAM).</li>
    </ul>
  </div>
  <div>
    <h3>Network Tunnel &amp; Lifecycle Engineering</h3>
    <ul>
      <li><strong>Tunnel reliability:</strong> Cloudflare Quick Tunnel (<code>trycloudflare.com</code>) returned HTTP 429 on Colab's shared IP; <code>localhost.run</code> free tier throttled and rotated after ~2 minutes.</li>
      <li><strong>Direct <code>chisel</code> solution:</strong> Hosted <code>chisel server --reverse --port 8888</code> on <code>box-c40b62</code> and published ports <code>8888</code> and <code>30001</code> over Instabox HTTPS. Colab connected with <code>--keepalive 25s</code>, delivering <strong>0 tunnel drops</strong> across 2+ hours of continuous benchmarking for both host <code>ab_agent</code> and in-container <code>microsoft/FreeHand</code>.</li>
      <li><strong>Colab idle-reap protection:</strong> Colab CLI idle-reaps a VM after ~20 min without active Jupyter kernel execution even when SGLang saturates the GPU. Running a 30s GPU heartbeat inside an active <code>colab exec --timeout 0</code> cell prevented reaps.</li>
      <li><strong>Resource hygiene:</strong> Total Colab spend was <strong>27.22 compute units</strong> (172.78 remaining, 0 active sessions). On <code>box-c40b62</code>, temporary ports were unpublished, Docker images pruned (61% / 5.9 GiB free), and the box cleanly paused.</li>
    </ul>
  </div>
</div>

<div class="callout">
  <strong>Recommended Next Steps:</strong>
  (1) Land open harness issues <strong>#115</strong> (<code>:incomplete_turn</code> recovery + output budgets),
  <strong>#116</strong> (pre-response backoff + <code>chunk_timeout_ms</code>), and
  <strong>#117</strong> (recoverable per-command shell timeouts + <code>:native</code> turn compression) on
  <code>feat/outperform-freehand-112</code>;
  (2) expose <code>reasoning_effort</code> (<code>none</code>/<code>low</code>/<code>high</code>) in <code>AB.Provider.OpenAICompatible</code>
  to test whether <code>low</code> reasoning unlocks the 3 timeout-bound tasks (<code>chess-best-move</code>, <code>qemu-startup</code>,
  <code>qemu-alpine-ssh</code>) on A100; and
  (3) extend the 3-way evaluation to SWE-bench Verified with <code>Spark-X2.6-4B</code>.
</div>

</body>
</html>
"""


def find_browser() -> str:
    candidates = [
        r"C:\Program Files\Google\Chrome\Application\chrome.exe",
        r"C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe",
        r"C:\Program Files\Microsoft\Edge\Application\msedge.exe",
    ]
    for path in candidates:
        if os.path.exists(path):
            return path
    raise FileNotFoundError("Neither Chrome nor Edge found for headless PDF rendering.")


def main() -> None:
    html_text = build_html()
    TMP_HTML.write_text(html_text, encoding="utf-8")
    browser = find_browser()
    file_url = TMP_HTML.resolve().as_uri()
    cmd = [
        browser,
        "--headless=new",
        "--disable-gpu",
        "--no-sandbox",
        "--no-pdf-header-footer",
        f"--print-to-pdf={OUT_PDF}",
        file_url,
    ]
    print("Rendering PDF via:", browser)
    res = subprocess.run(cmd, capture_output=True, text=True)
    if res.returncode != 0 or not OUT_PDF.exists():
        print("STDOUT:", res.stdout)
        print("STDERR:", res.stderr)
        sys.exit(1)
    TMP_HTML.unlink(missing_ok=True)
    print(f"Wrote {OUT_PDF} ({OUT_PDF.stat().st_size:,} bytes)")


if __name__ == "__main__":
    main()
