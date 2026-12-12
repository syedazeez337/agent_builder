# 3-Way Honest Benchmark: `ab_core` vs Microsoft FreeHand vs OpenCode

- **Date:** 2026-12-12
- **Environment:** Linux `box-c40b62` (`abtest` container, Ubuntu 24.04), `ab_core` commit `df61294` (`fix/unhobble-hard-limits`), `freehand 0.1.4`, `opencode 1.19.5`
- **Model:** `deepseek/deepseek-v4.1-flash-1017` via OpenRouter (same model for all 3 harnesses)
- **Issues (3 real open `microsoft/markitdown` issues):**
  - `#3028`: Indicate when an XLSX pivot table has no saved results in its output range
  - `#3021`: Add an option to include Excel cell notes in XLSX-to-Markdown output
  - `#2966`: DOCX math: KeyError when optional OMML property elements (`*Pr`) are omitted
- **Evaluation integrity:** Zero check-script path leakage in agent prompts; independent post-run `check_markitdown.py` verification; fixed cache-hit accounting (no double subtraction of `cache_read_tokens`).

## Overall Scoreboard (Primary Metric: Verified Resolutions per Dollar & Wall-Clock Hour)

| Competitor | Verified Resolved | Total Wall Time | Total Cost (USD) | Cost / Verified Solve | Total Turns | Tool Calls (Errors) | Avg Truthful Cache Hit | Uncached Input Tokens | Output Tokens |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| **`ab_core` (Elixir + `elish`)** | **2/3** | **565.1 s** | **$0.0211** | **$0.0105** | 59 | 85 (**0**) | **87.3%** | **136,866** | 21,751 |
| **`ms_freehand` (`freehand 0.1.4`)** | **2/3** | 773.8 s | $0.0276 | $0.0138 | **55** | n/a* | 79.4% | 266,795 | 19,016 |
| **`opencode` (`1.19.5`)** | **2/3** | 643.0 s | $0.0469 | $0.0235 | 56 | 77 (**0**) | 84.5% | 225,853 | **7,448** |

*\*`ms_freehand` JSONL output does not report per-tool counts/errors into `AB.Observe.Recorder`.*

## Per-Issue Breakdown

| Issue | Competitor | Resolved | Wall (Agent + Check) | Turns | Tool Calls (Errors) | Diff (`files`, `+ins/-del`) | Truthful Cache Hit | Cost (USD) |
|---|---|---|---:|---:|---:|---|---:|---:|
| `#3028` | **`ab_core`** | **true** | **141.6 s** (118.4 + 21.2) | 25 | 37 (**0**) | 5 (`+283/-7`) | **92.84%** | **$0.0067** |
| `#3028` | `ms_freehand` | **true** | 212.3 s (187.8 + 22.4) | **14** | n/a | 5 (`+283/-7`) | 78.39% | $0.0087 |
| `#3028` | `opencode` | **true** | 282.4 s (242.6 + 36.6) | 17 | 26 (0) | 5 (`+283/-7`) | 79.21% | $0.0194 |
| `#3021` | `ab_core` | false | **233.0 s** (207.9 + 23.1) | 22 | 31 (**0**) | 7 (`+365/-4`) | 91.21% | **$0.0093** |
| `#3021` | `ms_freehand` | false | 342.4 s (316.6 + 23.6) | **21** | n/a | 7 (`+365/-4`) | 70.17% | $0.0139 |
| `#3021` | `opencode` | false | 282.4 s (240.3 + 39.2) | 22 | 30 (0) | 7 (`+365/-4`) | **92.91%** | $0.0129 |
| `#2966` | `ab_core` | **true** | 190.5 s (169.3 + 19.3) | **12** | 17 (**0**) | 2 (`+70/-8`) | 77.70% | $0.0051 |
| `#2966` | `ms_freehand` | **true** | 219.1 s (192.2 + 24.6) | 20 | n/a | 2 (`+68/-7`) | **89.52%** | **$0.0049** |
| `#2966` | `opencode` | **true** | **78.2 s** (48.5 + 26.9) | 17 | 21 (0) | 2 (`+49/-14`) | 81.31% | $0.0147 |

## Key Findings

1. **`ab_core` won overall on wall time, total cost, cost per verified solve, and cache hit ratio:**
   - **2.23x cheaper** than OpenCode (`$0.0105` vs `$0.0235` per verified solve) and **1.31x cheaper** than Microsoft FreeHand (`$0.0138`).
   - **1.37x faster** than Microsoft FreeHand (565.1 s vs 773.8 s) and **1.14x faster** than OpenCode (643.0 s).
2. **Zero harness tool errors (`0 / 85`):** Fixing `Elish` Tier-3 stdout loss, `Elish` read/write separation, `Files.effect` parallel Registry collision, and readable spillovers dropped `ab_core` tool errors from 6 across 2 issues to **0 across 3 issues**.
3. **2x turn reduction:** Fixing `Elish` Tier-3 stdout + Turn-0 `<environment>` cut `ab_core` turns on `#3028` from 50 to **25** and `#3021` from 45 to **22**, achieving virtual 1:1 turn parity with OpenCode (56) and Microsoft FreeHand (55) while finishing `#2966` in just **12 turns**.
4. **Honest caveat on `#3021`:** All 3 harnesses produced identical 7-file diffs (`+365/-4`) and all 3 failed the independent `check_markitdown.py` suite (due to the subprocess `PYTHONPATH` / CLI test environment difference that was previously only visible when `check_markitdown.py` leaked into the prompt).
