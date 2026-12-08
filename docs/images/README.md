# Benchmark Comparison Images

High-DPI (2x) comparison cards generated directly from the verified benchmark reports in `docs/benchmarks/`.

Regenerate all cards with:

```powershell
python scripts/benchmarks/render_comparison_cards.py
```

## Cards

| Image | Scope | Source Report |
| :--- | :--- | :--- |
| `comparison_01_deepseek_v41_27tasks.png` | DeepSeek V4.1 Flash across all 27 paired tasks (81 trials) | `docs/benchmarks/ab_agent_vs_freehand_report.md` |
| `comparison_02_deepseek_v41_swebench15.png` | DeepSeek V4.1 Flash on 15 stratified SWE-bench Verified tasks | `docs/benchmarks/ab_agent_vs_freehand_report.md` |
| `comparison_03_spark_x26_4b_h100_tb20.png` | Spark-X2.6-4B (Modal H100) on Terminal-Bench 2.0 (10 tasks) | `docs/benchmarks/tb20_spark_x26_4b_report.md` |
| `comparison_04_inkling2_mini_b200_tb20.png` | Inkling-2-Mini (Modal B200) on Terminal-Bench 2.0 (10 tasks) | `docs/benchmarks/tb20_inkling2_mini_report.md` |
| `comparison_05_spark_x26_4b_colab_a100_tb20.png` | Spark-X2.6-4B (Colab A100) on Terminal-Bench 2.0 (10 tasks) | `docs/benchmarks/tb20_spark_x26_4b_colab_a100_report.md` |
| `comparison_06_tb20_combined_4campaigns.png` | Combined Terminal-Bench 2.0 across all 4 model campaigns (40 tasks / 120 trials) | `docs/benchmarks/*.md` |
| `comparison_07_agentplay_issue31_native_vs_freehand.png` | Post-#114 `:native` vs `:freehand` head-to-head on `agentplay` #31 | `docs/benchmarks/issue_114_native_verification.md` |
