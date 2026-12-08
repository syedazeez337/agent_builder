#!/usr/bin/env python3
"""Render high-DPI benchmark comparison cards from verified docs/benchmarks/ reports.

Produces clean 2x-retina PNGs in docs/images/ using headless Chrome/Edge so
numbers, typography, and shared-scale bars are 100% exact.
"""

from __future__ import annotations

import html
import os
import shutil
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
OUT_DIR = ROOT / "docs" / "images"

GITHUB_SVG = """<svg class="gh-icon" viewBox="0 0 16 16" aria-hidden="true"><path fill="currentColor" d="M8 0C3.58 0 0 3.58 0 8c0 3.54 2.29 6.53 5.47 7.59.4.07.55-.17.55-.38 0-.19-.01-.82-.01-1.49-2.01.37-2.53-.49-2.69-.94-.09-.23-.48-.94-.82-1.13-.28-.15-.68-.52-.01-.53.63-.01 1.08.58 1.23.82.72 1.21 1.87.87 2.33.66.07-.52.28-.87.51-1.07-1.78-.2-3.64-.89-3.64-3.95 0-.87.31-1.59.82-2.15-.08-.2-.36-1.02.08-2.12 0 0 .67-.21 2.2.82.64-.18 1.32-.27 2-.27.68 0 1.36.09 2 .27 1.53-1.04 2.2-.82 2.2-.82.44 1.1.16 1.92.08 2.12.51.56.82 1.27.82 2.15 0 3.07-1.87 3.75-3.65 3.95.29.25.54.73.54 1.48 0 1.07-.01 1.93-.01 2.2 0 .21.15.46.55.38A8.013 8.013 0 0 0 16 8c0-4.42-3.58-8-8-8Z"/></svg>"""

CARDS = [
    {
        "filename": "comparison_01_deepseek_v41_27tasks.png",
        "title": "DeepSeek V4.1 Flash in three harnesses",
        "subtitle": "Same model via OpenRouter, same 27 paired tasks across SWE-bench Verified (15), Terminal-Bench 2.0 (10), and agentplay (2). 81 trials.",
        "height": 1060,
        "harnesses": [
            {
                "name": "ab_agent",
                "tag": ":freehand",
                "repo": "syedazeez337/agent_builder",
                "primary_label": "Tasks passed",
                "primary_val": "25",
                "primary_suffix": "of 27",
                "primary_pct": 25 / 27,
                "primary_sub": "92.6% · SWE 15/15, TB2 8/10, repo 2/2",
                "m2_label": "Terminal-Bench 2.0",
                "m2_val": "80.0%",
                "m2_note": "8 of 10",
                "m2_pct": 8 / 10,
                "m3_label": "Container crashes",
                "m3_val": "0",
                "m3_note": "of 27 trials",
                "m3_pct": 0.03,
                "footer": "0 losses across all 27 paired tasks (+18.5 pp overall)",
            },
            {
                "name": "FreeHand",
                "tag": "0.1.1",
                "repo": "microsoft/FreeHand",
                "primary_label": "Tasks passed",
                "primary_val": "20",
                "primary_suffix": "of 27",
                "primary_pct": 20 / 27,
                "primary_sub": "74.1% · SWE 15/15, TB2 4/10, repo 1/2",
                "m2_label": "Terminal-Bench 2.0",
                "m2_val": "40.0%",
                "m2_note": "4 of 10",
                "m2_pct": 4 / 10,
                "m3_label": "Container crashes",
                "m3_val": "3",
                "m3_note": "of 27 trials",
                "m3_pct": 1.0,
                "footer": "3 TB2.0 startup crashes + 1 worktree escape timeout",
            },
            {
                "name": "ab_agent",
                "tag": ":native (pre-#114)",
                "repo": "syedazeez337/agent_builder",
                "primary_label": "Tasks passed",
                "primary_val": "18",
                "primary_suffix": "of 27",
                "primary_pct": 18 / 27,
                "primary_sub": "66.7% · SWE 10/15, TB2 6/10, repo 2/2",
                "m2_label": "Terminal-Bench 2.0",
                "m2_val": "60.0%",
                "m2_note": "6 of 10",
                "m2_pct": 6 / 10,
                "m3_label": "Container crashes",
                "m3_val": "0",
                "m3_note": "of 27 trials",
                "m3_pct": 0.03,
                "footer": "0 crashes; post-#114 fixed both SWE-bench failure types",
            },
        ],
        "footnotes": [
            "Agent Builder Benchmark, 3 Dec 2026. Model: OpenRouter deepseek/deepseek-v4.1-flash-1017. Bars in each row share one scale.",
            "Harbor 0.27.0 on Freestyle VM (Ubuntu 24.04) and Instabox (OTP 29.1.2, Elixir 1.20.5). Source: docs/benchmarks/ab_agent_vs_freehand_report.md",
        ],
    },
    {
        "filename": "comparison_02_deepseek_v41_swebench15.png",
        "title": "DeepSeek V4.1 Flash on SWE-bench Verified",
        "subtitle": "Same model via OpenRouter, same 15 stratified real-repo tasks across 12 repositories. 3-arm lockstep (45 trials).",
        "height": 1060,
        "harnesses": [
            {
                "name": "ab_agent",
                "tag": ":freehand",
                "repo": "syedazeez337/agent_builder",
                "primary_label": "Tasks resolved",
                "primary_val": "15",
                "primary_suffix": "of 15",
                "primary_pct": 1.0,
                "primary_sub": "100.0% · 279.7k mean tokens",
                "m2_label": "Mean turns",
                "m2_val": "17.5",
                "m2_note": "-25.6% (p=0.0045)",
                "m2_pct": 17.5 / 24.7,
                "m3_label": "Mean time",
                "m3_val": "76.1 s",
                "m3_note": "-11.2% vs FreeHand",
                "m3_pct": 76.1 / 110.3,
                "footer": "Total OpenRouter cost: $0.1244 across 15 tasks",
            },
            {
                "name": "FreeHand",
                "tag": "0.1.1",
                "repo": "microsoft/FreeHand",
                "primary_label": "Tasks resolved",
                "primary_val": "15",
                "primary_suffix": "of 15",
                "primary_pct": 1.0,
                "primary_sub": "100.0% · 349.2k mean tokens",
                "m2_label": "Mean turns",
                "m2_val": "23.5",
                "m2_note": "baseline",
                "m2_pct": 23.5 / 24.7,
                "m3_label": "Mean time",
                "m3_val": "85.7 s",
                "m3_note": "baseline",
                "m3_pct": 85.7 / 110.3,
                "footer": "0 crashes; higher turns on 11/15 paired tasks",
            },
            {
                "name": "ab_agent",
                "tag": ":native (pre-#114)",
                "repo": "syedazeez337/agent_builder",
                "primary_label": "Tasks resolved",
                "primary_val": "10",
                "primary_suffix": "of 15",
                "primary_pct": 10 / 15,
                "primary_sub": "66.7% · 516.1k mean tokens",
                "m2_label": "Mean turns",
                "m2_val": "24.7",
                "m2_note": "3 tool-halt misses",
                "m2_pct": 24.7 / 24.7,
                "m3_label": "Mean time",
                "m3_val": "110.3 s",
                "m3_note": "",
                "m3_pct": 110.3 / 110.3,
                "footer": "Total OpenRouter cost: $0.1173; #114 fixed 2/2 retested",
            },
        ],
        "footnotes": [
            "SWE-bench Verified (15 stratified tasks, 12 repos), 3 Dec 2026. Bars in each row share one scale.",
            "Paired significance for ab_agent :freehand vs FreeHand: -6.0 turns (-25.6%, p = 0.00448), -69.4k tokens (-19.9%). Source: docs/benchmarks/ab_agent_vs_freehand_report.md",
        ],
    },
    {
        "filename": "comparison_03_spark_x26_4b_h100_tb20.png",
        "title": "Spark-X2.6-4B (Modal H100) in three harnesses",
        "subtitle": "Same 4B BF16 reasoning model on SGLang (210.7 tok/s), same 10 Terminal-Bench 2.0 tasks. 30 trials on Instabox.",
        "height": 1060,
        "harnesses": [
            {
                "name": "ab_agent",
                "tag": ":freehand (#114)",
                "repo": "syedazeez337/agent_builder",
                "primary_label": "Tasks passed",
                "primary_val": "5",
                "primary_suffix": "of 10",
                "primary_pct": 5 / 10,
                "primary_sub": "50.0% · 0/10 crashes · 602.1k tok",
                "m2_label": "Mean turns",
                "m2_val": "26.0",
                "m2_note": "-33.2% vs FreeHand",
                "m2_pct": 26.0 / 39.6,
                "m3_label": "Mean time",
                "m3_val": "199.3 s",
                "m3_note": "2.2x faster than FH",
                "m3_pct": 199.3 / 431.6,
                "footer": "Best overall (+20 pp vs MS FreeHand, +30 pp vs :native)",
            },
            {
                "name": "FreeHand",
                "tag": "0.1.1",
                "repo": "microsoft/FreeHand",
                "primary_label": "Tasks passed",
                "primary_val": "3",
                "primary_suffix": "of 10",
                "primary_pct": 3 / 10,
                "primary_sub": "30.0% · 3/10 crashes · 682.5k* tok",
                "m2_label": "Mean turns",
                "m2_val": "38.9*",
                "m2_note": "7 non-crash runs",
                "m2_pct": 38.9 / 39.6,
                "m3_label": "Mean time",
                "m3_val": "431.6 s*",
                "m3_note": "3 timeouts",
                "m3_pct": 431.6 / 431.6,
                "footer": "3 in-container startup crashes + 3 AgentTimeoutErrors",
            },
            {
                "name": "ab_agent",
                "tag": ":native (#114)",
                "repo": "syedazeez337/agent_builder",
                "primary_label": "Tasks passed",
                "primary_val": "2",
                "primary_suffix": "of 10",
                "primary_pct": 2 / 10,
                "primary_sub": "20.0% · 0/10 crashes · 1,045.7k tok",
                "m2_label": "Mean turns",
                "m2_val": "39.6",
                "m2_note": "4/10 hit 60t cap",
                "m2_pct": 39.6 / 39.6,
                "m3_label": "Mean time",
                "m3_val": "180.7 s",
                "m3_note": "fastest mean",
                "m3_pct": 180.7 / 431.6,
                "footer": "0 crashes; exposed #115/#117 turn & timeout gaps",
            },
        ],
        "footnotes": [
            "Terminal-Bench 2.0 (terminal-bench-sample@2.0), 4 Dec 2026. Model: XHToken/Spark-X2.6-4B on Modal H100. Bars in each row share one scale.",
            "*microsoft/FreeHand means are over 7 non-crash runs. Modal credits used: $11.77 ($0.00 billed). Source: docs/benchmarks/tb20_spark_x26_4b_report.md",
        ],
    },
    {
        "filename": "comparison_04_inkling2_mini_b200_tb20.png",
        "title": "Inkling-2-Mini (Modal B200) in three harnesses",
        "subtitle": "Same 26.4B MoE reasoning model on vLLM + DSpark (0 server errors), same 10 Terminal-Bench 2.0 tasks. 30 trials.",
        "height": 1060,
        "harnesses": [
            {
                "name": "ab_agent",
                "tag": ":native (#114)",
                "repo": "syedazeez337/agent_builder",
                "primary_label": "Tasks passed",
                "primary_val": "5",
                "primary_suffix": "of 10",
                "primary_pct": 5 / 10,
                "primary_sub": "50.0% · 0/10 crashes · 24.2 turns",
                "m2_label": "Mean tokens",
                "m2_val": "489.9k",
                "m2_note": "-43.5% vs FreeHand",
                "m2_pct": 489.9 / 867.0,
                "m3_label": "Mean time",
                "m3_val": "111.3 s",
                "m3_note": "2.2x faster than FH",
                "m3_pct": 111.3 / 244.1,
                "footer": "Best overall (+10 pp vs both arms, lowest tokens)",
            },
            {
                "name": "ab_agent",
                "tag": ":freehand (#114)",
                "repo": "syedazeez337/agent_builder",
                "primary_label": "Tasks passed",
                "primary_val": "4",
                "primary_suffix": "of 10",
                "primary_pct": 4 / 10,
                "primary_sub": "40.0% · 0/10 crashes · 24.3 turns",
                "m2_label": "Mean tokens",
                "m2_val": "624.9k",
                "m2_note": "-27.9% vs FreeHand",
                "m2_pct": 624.9 / 867.0,
                "m3_label": "Mean time",
                "m3_val": "106.4 s",
                "m3_note": "fastest mean",
                "m3_pct": 106.4 / 244.1,
                "footer": "0 crashes; 3 :incomplete_turn aborts (fixed in #115)",
            },
            {
                "name": "FreeHand",
                "tag": "0.1.1",
                "repo": "microsoft/FreeHand",
                "primary_label": "Tasks passed",
                "primary_val": "4",
                "primary_suffix": "of 10",
                "primary_pct": 4 / 10,
                "primary_sub": "40.0% · 3/10 crashes · 44.1* turns",
                "m2_label": "Mean tokens",
                "m2_val": "867.0k*",
                "m2_note": "7 non-crash runs",
                "m2_pct": 867.0 / 867.0,
                "m3_label": "Mean time",
                "m3_val": "244.1 s*",
                "m3_note": "1 timeout (900s)",
                "m3_pct": 244.1 / 244.1,
                "footer": "3 startup crashes (0 tokens) + 1 AgentTimeoutError",
            },
        ],
        "footnotes": [
            "Terminal-Bench 2.0 (terminal-bench-sample@2.0), 5 Dec 2026. Model: thinkingmachines/Inkling-2-Mini on Modal B200. Bars in each row share one scale.",
            "*microsoft/FreeHand means are over 7 non-crash runs. Modal B200 cost: ~$9.67 (~$10.17 total, $0.00 billed). Source: docs/benchmarks/tb20_inkling2_mini_report.md",
        ],
    },
    {
        "filename": "comparison_05_spark_x26_4b_colab_a100_tb20.png",
        "title": "Spark-X2.6-4B (Colab A100) in three harnesses",
        "subtitle": "Same 4B BF16 model on Google Colab A100-40GB (102.2 tok/s via chisel tunnel), same 10 Terminal-Bench 2.0 tasks. 30 trials.",
        "height": 1060,
        "harnesses": [
            {
                "name": "ab_agent",
                "tag": ":freehand (#114)",
                "repo": "syedazeez337/agent_builder",
                "primary_label": "Tasks passed",
                "primary_val": "7",
                "primary_suffix": "of 10",
                "primary_pct": 7 / 10,
                "primary_sub": "70.0% · 0/10 crashes · 27.8 turns",
                "m2_label": "Mean tokens",
                "m2_val": "787.1k",
                "m2_note": "lowest of 3 arms",
                "m2_pct": 787.1 / 1158.7,
                "m3_label": "Mean time",
                "m3_val": "376.3 s",
                "m3_note": "fastest mean",
                "m3_pct": 376.3 / 538.8,
                "footer": "+60 pp vs MS FreeHand, +40 pp vs :native, +20 pp vs H100",
            },
            {
                "name": "ab_agent",
                "tag": ":native (#114)",
                "repo": "syedazeez337/agent_builder",
                "primary_label": "Tasks passed",
                "primary_val": "3",
                "primary_suffix": "of 10",
                "primary_pct": 3 / 10,
                "primary_sub": "30.0% · 0/10 crashes · 40.5 turns",
                "m2_label": "Mean tokens",
                "m2_val": "1,158.7k",
                "m2_note": "3 hit 60t cap",
                "m2_pct": 1158.7 / 1158.7,
                "m3_label": "Mean time",
                "m3_val": "390.4 s",
                "m3_note": "",
                "m3_pct": 390.4 / 538.8,
                "footer": "0 crashes; beat :freehand on polyglot-c-py (16t vs 30t)",
            },
            {
                "name": "FreeHand",
                "tag": "0.1.1",
                "repo": "microsoft/FreeHand",
                "primary_label": "Tasks passed",
                "primary_val": "1",
                "primary_suffix": "of 10",
                "primary_pct": 1 / 10,
                "primary_sub": "10.0% · 5/10 crashes · turns n/a",
                "m2_label": "Mean tokens",
                "m2_val": "845.6k*",
                "m2_note": "5 non-crash runs",
                "m2_pct": 845.6 / 1158.7,
                "m3_label": "Mean time",
                "m3_val": "538.8 s*",
                "m3_note": "2 timeouts (900s)",
                "m3_pct": 538.8 / 538.8,
                "footer": "5 startup/error crashes (0 tok) + 2 AgentTimeoutErrors",
            },
        ],
        "footnotes": [
            "Terminal-Bench 2.0 (terminal-bench-sample@2.0), 6 Dec 2026. Model: XHToken/Spark-X2.6-4B on Colab A100-SXM4-40GB. Bars in each row share one scale.",
            "*microsoft/FreeHand means are over 5 non-crash runs. Colab compute used: 27.22 CUs. Source: docs/benchmarks/tb20_spark_x26_4b_colab_a100_report.md",
        ],
    },
    {
        "filename": "comparison_06_tb20_combined_4campaigns.png",
        "title": "Terminal-Bench 2.0 across four model runs",
        "subtitle": "Combined 40 paired tasks (120 trials) across DeepSeek V4.1 Flash, Spark-X2.6-4B (H100 & Colab A100), and Inkling-2-Mini (B200).",
        "height": 1060,
        "harnesses": [
            {
                "name": "ab_agent",
                "tag": ":freehand",
                "repo": "syedazeez337/agent_builder",
                "primary_label": "Tasks passed",
                "primary_val": "24",
                "primary_suffix": "of 40",
                "primary_pct": 24 / 40,
                "primary_sub": "Runs: 8, 5, 4, 7  (60.0% overall)",
                "m2_label": "Container crashes",
                "m2_val": "0",
                "m2_note": "of 40 trials (0.0%)",
                "m2_pct": 0.03,
                "m3_label": "Campaign wins",
                "m3_val": "3 of 4",
                "m3_note": "2x MS FreeHand score",
                "m3_pct": 3 / 4,
                "footer": "Host OTP 29 release over docker exec/cp (zero container crashes)",
            },
            {
                "name": "ab_agent",
                "tag": ":native",
                "repo": "syedazeez337/agent_builder",
                "primary_label": "Tasks passed",
                "primary_val": "16",
                "primary_suffix": "of 40",
                "primary_pct": 16 / 40,
                "primary_sub": "Runs: 6, 2, 5, 3  (40.0% overall)",
                "m2_label": "Container crashes",
                "m2_val": "0",
                "m2_note": "of 40 trials (0.0%)",
                "m2_pct": 0.03,
                "m3_label": "Campaign wins",
                "m3_val": "1 of 4",
                "m3_note": "won Inkling-2-Mini",
                "m3_pct": 1 / 4,
                "footer": "Structured tools; +10 pp vs MS FreeHand before #115-#117 fixes",
            },
            {
                "name": "FreeHand",
                "tag": "0.1.1",
                "repo": "microsoft/FreeHand",
                "primary_label": "Tasks passed",
                "primary_val": "12",
                "primary_suffix": "of 40",
                "primary_pct": 12 / 40,
                "primary_sub": "Runs: 4, 3, 4, 1  (30.0% overall)",
                "m2_label": "Container crashes",
                "m2_val": "14",
                "m2_note": "of 40 trials (35.0%)",
                "m2_pct": 1.0,
                "m3_label": "Campaign wins",
                "m3_val": "0 of 4",
                "m3_note": "baseline",
                "m3_pct": 0.03,
                "footer": "In-container Python crashes: 3, 3, 3, 5 across the 4 runs",
            },
        ],
        "footnotes": [
            "Combined Terminal-Bench 2.0 summary (Dec 3-6, 2026): DeepSeek V4.1 Flash (8/6/4), Spark H100 (5/2/3), Inkling B200 (4/5/4), Spark A100 (7/3/1).",
            "Bars in each row share one scale. Zero-value bars show a minimal hairline marker. Sources: docs/benchmarks/*.md",
        ],
    },
    {
        "filename": "comparison_07_agentplay_issue31_native_vs_freehand.png",
        "title": "ab_agent :native vs :freehand on agentplay #31",
        "subtitle": "Post-#114 real-repo head-to-head on Entelligence-AI/agentplay Issue #31 (DeepSeek V4.1 Flash, verified with tsc + 357 vitest tests).",
        "height": 1040,
        "columns": 2,
        "harnesses": [
            {
                "name": "ab_agent",
                "tag": ":native (c7d068e)",
                "repo": "syedazeez337/agent_builder",
                "primary_label": "Tests passing",
                "primary_val": "357",
                "primary_suffix": "of 357",
                "primary_pct": 1.0,
                "primary_sub": "PASS · 25 turns · 28 tool calls (-26.3%)",
                "m2_label": "OpenRouter cost",
                "m2_val": "$0.0102",
                "m2_note": "-66.7% cheaper",
                "m2_pct": 0.0102 / 0.0307,
                "m3_label": "Total tokens",
                "m3_val": "546.8k",
                "m3_note": "93.4% cache hit",
                "m3_pct": 546.8 / 613.8,
                "footer": "Tighter diff: 2 files (+115 / -8); 36.3s local tool time",
            },
            {
                "name": "ab_agent",
                "tag": ":freehand (c7d068e)",
                "repo": "syedazeez337/agent_builder",
                "primary_label": "Tests passing",
                "primary_val": "357",
                "primary_suffix": "of 357",
                "primary_pct": 1.0,
                "primary_sub": "PASS · 25 turns · 38 tool calls",
                "m2_label": "OpenRouter cost",
                "m2_val": "$0.0307",
                "m2_note": "3.0x cost of :native",
                "m2_pct": 1.0,
                "m3_label": "Total tokens",
                "m3_val": "613.8k",
                "m3_note": "93.1% cache hit",
                "m3_pct": 1.0,
                "footer": "Diff: 2 files (+124 / -17); 37.0s local tool time (82.2s wall)",
            },
        ],
        "footnotes": [
            "Issue #114 Verification, 4 Dec 2026. Clean identical worktrees on Instabox box-c40b62 (Linux, OTP 29.1.2, Elixir 1.20.5). Bars in each row share one scale.",
            "Wall-clock was 141.8s (:native) vs 82.2s (:freehand) due to OpenRouter upstream routing variance (4.22s vs 1.81s/turn). Source: docs/benchmarks/issue_114_native_verification.md",
        ],
    },
]


def render_html(card: dict) -> str:
    cols = card.get("columns", 3)
    cards_html = []
    for h in card["harnesses"]:
        p_w = max(min(h["primary_pct"] * 100.0, 100.0), 3.0)
        m2_w = max(min(h["m2_pct"] * 100.0, 100.0), 3.0)
        m3_w = max(min(h["m3_pct"] * 100.0, 100.0), 3.0)
        m2_note = f'<span class="metric-note">{html.escape(h["m2_note"])}</span>' if h.get("m2_note") else ""
        m3_note = f'<span class="metric-note">{html.escape(h["m3_note"])}</span>' if h.get("m3_note") else ""
        cards_html.append(
            f"""
        <div class="card">
          <div class="card-head">
            <div class="harness-title">
              <span class="harness-name">{html.escape(h["name"])}</span>
              <span class="harness-tag">{html.escape(h["tag"])}</span>
            </div>
            <div class="repo-line">{GITHUB_SVG}<span>{html.escape(h["repo"])}</span></div>
          </div>

          <div class="metric primary">
            <div class="label">{html.escape(h["primary_label"])}</div>
            <div class="primary-num-row">
              <span class="primary-num">{html.escape(h["primary_val"])}</span>
              <span class="primary-suffix">{html.escape(h["primary_suffix"])}</span>
            </div>
            <div class="bar-track"><div class="bar-fill green" style="width: {p_w:.1f}%"></div></div>
            <div class="sub-line">{html.escape(h["primary_sub"])}</div>
          </div>

          <div class="metric">
            <div class="label">{html.escape(h["m2_label"])}</div>
            <div class="num-row">
              <span class="metric-num">{html.escape(h["m2_val"])}</span>
              {m2_note}
            </div>
            <div class="bar-track small"><div class="bar-fill gray" style="width: {m2_w:.1f}%"></div></div>
          </div>

          <div class="metric">
            <div class="label">{html.escape(h["m3_label"])}</div>
            <div class="num-row">
              <span class="metric-num">{html.escape(h["m3_val"])}</span>
              {m3_note}
            </div>
            <div class="bar-track small"><div class="bar-fill gray" style="width: {m3_w:.1f}%"></div></div>
          </div>

          <div class="card-footer">{html.escape(h["footer"])}</div>
        </div>
        """
        )

    footnotes_html = "\n".join(f"<p>{html.escape(f)}</p>" for f in card["footnotes"])

    return f"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8" />
<style>
  * {{ box-sizing: border-box; margin: 0; padding: 0; }}
  html, body {{
    width: 1600px;
    height: {card["height"]}px;
    background: #eff1f4;
    color: #16181d;
    font-family: "Segoe UI", -apple-system, BlinkMacSystemFont, "Helvetica Neue", Arial, sans-serif;
    -webkit-font-smoothing: antialiased;
    overflow: hidden;
  }}
  .canvas {{
    width: 100%;
    height: 100%;
    padding: 64px 72px 48px 72px;
    display: flex;
    flex-direction: column;
  }}
  h1 {{
    font-family: Georgia, "Times New Roman", serif;
    font-size: 56px;
    font-weight: 600;
    letter-spacing: -0.02em;
    line-height: 1.1;
    color: #15171c;
  }}
  .subtitle {{
    margin-top: 16px;
    margin-bottom: 36px;
    font-size: 21px;
    line-height: 1.4;
    color: #464c56;
    font-weight: 400;
  }}
  .grid {{
    display: grid;
    grid-template-columns: repeat({cols}, 1fr);
    gap: 26px;
    flex: 1;
  }}
  .card {{
    background: #ffffff;
    border-radius: 18px;
    padding: 34px 34px 30px 34px;
    display: flex;
    flex-direction: column;
    box-shadow: 0 1px 2px rgba(16, 24, 40, 0.04), 0 6px 20px rgba(16, 24, 40, 0.03);
    border: 1px solid rgba(15, 23, 42, 0.04);
  }}
  .card-head {{
    margin-bottom: 30px;
  }}
  .harness-title {{
    display: flex;
    align-items: baseline;
    gap: 10px;
    flex-wrap: wrap;
  }}
  .harness-name {{
    font-size: 31px;
    font-weight: 700;
    letter-spacing: -0.015em;
    color: #15171c;
  }}
  .harness-tag {{
    font-size: 22px;
    font-weight: 400;
    color: #6b7280;
  }}
  .repo-line {{
    margin-top: 8px;
    display: flex;
    align-items: center;
    gap: 8px;
    font-size: 16.5px;
    color: #6b7280;
    font-family: "Cascadia Mono", "Consolas", "Segoe UI", monospace;
  }}
  .gh-icon {{
    width: 17px;
    height: 17px;
    flex-shrink: 0;
    color: #6b7280;
  }}
  .metric {{
    margin-bottom: 26px;
  }}
  .metric.primary {{
    margin-bottom: 30px;
  }}
  .label {{
    font-size: 17px;
    color: #6b7280;
    margin-bottom: 4px;
    font-weight: 400;
  }}
  .primary-num-row {{
    display: flex;
    align-items: baseline;
    gap: 10px;
    margin-bottom: 12px;
  }}
  .primary-num {{
    font-size: 70px;
    font-weight: 700;
    line-height: 1.0;
    letter-spacing: -0.025em;
    font-variant-numeric: tabular-nums;
    color: #15171c;
  }}
  .primary-suffix {{
    font-size: 22px;
    color: #6b7280;
    font-weight: 400;
  }}
  .num-row {{
    display: flex;
    align-items: baseline;
    gap: 10px;
    margin-bottom: 10px;
    flex-wrap: wrap;
  }}
  .metric-num {{
    font-size: 38px;
    font-weight: 700;
    line-height: 1.08;
    letter-spacing: -0.02em;
    font-variant-numeric: tabular-nums;
    color: #15171c;
  }}
  .metric-note {{
    font-size: 17px;
    color: #6b7280;
    font-weight: 400;
  }}
  .bar-track {{
    width: 100%;
    height: 16px;
    background: transparent;
  }}
  .bar-track.small {{
    height: 12px;
  }}
  .bar-fill {{
    height: 100%;
    border-radius: 5px;
  }}
  .bar-fill.green {{
    background: #229a62;
  }}
  .bar-fill.gray {{
    background: #87909d;
    border-radius: 4px;
  }}
  .sub-line {{
    margin-top: 10px;
    font-size: 16.5px;
    color: #5b6370;
    font-variant-numeric: tabular-nums;
  }}
  .card-footer {{
    margin-top: auto;
    padding-top: 12px;
    font-size: 17px;
    line-height: 1.35;
    color: #2d333b;
  }}
  .footnotes {{
    margin-top: 26px;
    font-size: 15.5px;
    line-height: 1.5;
    color: #5b6370;
  }}
  .footnotes p + p {{
    margin-top: 4px;
  }}
</style>
</head>
<body>
  <div class="canvas">
    <h1>{html.escape(card["title"])}</h1>
    <div class="subtitle">{html.escape(card["subtitle"])}</div>
    <div class="grid">
      {"".join(cards_html)}
    </div>
    <div class="footnotes">
      {footnotes_html}
    </div>
  </div>
</body>
</html>
"""


def find_browser() -> str:
    candidates = [
        r"C:\Program Files\Google\Chrome\Application\chrome.exe",
        r"C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe",
        shutil.which("google-chrome"),
        shutil.which("chromium"),
        shutil.which("msedge"),
    ]
    for path in candidates:
        if path and os.path.exists(path):
            return path
    raise RuntimeError("No Chromium/Chrome/Edge executable found for headless rendering.")


def main() -> None:
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    browser = find_browser()
    print(f"Using browser: {browser}")

    with tempfile.TemporaryDirectory(prefix="ab_cards_") as tmpdir:
        tmp = Path(tmpdir)
        for card in CARDS:
            html_path = tmp / (Path(card["filename"]).stem + ".html")
            out_path = OUT_DIR / card["filename"]
            html_path.write_text(render_html(card), encoding="utf-8")

            cmd = [
                browser,
                "--headless=new",
                "--disable-gpu",
                "--hide-scrollbars",
                "--force-device-scale-factor=2",
                f"--window-size=1600,{card['height']}",
                f"--screenshot={out_path}",
                html_path.as_uri(),
            ]
            subprocess.run(cmd, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            size_kb = out_path.stat().st_size / 1024
            print(f"Rendered {out_path.relative_to(ROOT)} ({size_kb:.1f} KiB)")


if __name__ == "__main__":
    main()
