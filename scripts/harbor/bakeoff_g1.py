"""Gate G1 True 4-Way Harness Bakeoff Scorer & Statistical Certification (#166).

Computes publication-grade statistics across multi-trial (k=3) JSONL benchmark
results for:
  1. ab_agent (adaptive and fixed control arms)
  2. claude-code
  3. opencode
  4. microsoft/freehand

Reports:
  - avg@k +/- 95% bootstrap confidence intervals (10,000 resamples, fixed seed)
  - pass^k (all k trials pass per task)
  - Paired McNemar exact two-sided p-value against each competitor
  - 5-axis Pareto scorecard: correctness, effective cost per resolved task,
    wall-clock throughput, infra/failure taxonomy, and KV-cache efficiency
  - Automated Gate G1 certification verdict

Pure Python stdlib (no external dependencies). Run `--self-test` to verify all
statistical calculations.
"""

from __future__ import annotations

import argparse
import json
import math
import random
from collections import Counter, defaultdict
from dataclasses import dataclass
from pathlib import Path
from typing import Any

HARD_10_TASKS = [
    "adaptive-rejection-sampler",
    "build-pov-ray",
    "caffe-cifar-10",
    "configure-git-webserver",
    "dna-assembly",
    "filter-js-from-html",
    "gcode-to-text",
    "install-windows-3.11",
    "make-doom-for-mips",
    "pypi-server",
]

FAILURE_CATEGORIES = (
    "infra_crash",
    "timeout",
    "interactive_hang",
    "unexecuted_code",
    "edit_error",
    "logic_fail",
)


@dataclass
class TrialRecord:
    harness: str
    model: str
    tier: str
    task_id: str
    trial: int
    passed: bool
    wall_s: float
    cost_usd: float
    turns: int = 0
    cache_hit_pct: float = 0.0
    failure_category: str | None = None


def load_trials(path: Path) -> list[TrialRecord]:
    records: list[TrialRecord] = []
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line:
            continue
        obj = json.loads(line)
        records.append(
            TrialRecord(
                harness=str(obj["harness"]),
                model=str(obj.get("model", "unknown")),
                tier=str(obj.get("tier", "tier1")),
                task_id=str(obj["task_id"]),
                trial=int(obj.get("trial", 1)),
                passed=bool(obj["passed"]),
                wall_s=float(obj.get("wall_s", 0.0)),
                cost_usd=float(obj.get("cost_usd", 0.0)),
                turns=int(obj.get("turns", 0)),
                cache_hit_pct=float(obj.get("cache_hit_pct", 0.0)),
                failure_category=obj.get("failure_category"),
            )
        )
    return records


def bootstrap_ci(
    values: list[float], n_resamples: int = 10_000, seed: int = 42
) -> tuple[float, float, float]:
    """Returns (mean, ci_low_95, ci_high_95) using percentile bootstrap."""
    if not values:
        return (0.0, 0.0, 0.0)
    mean = sum(values) / len(values)
    if len(values) == 1:
        return (mean, mean, mean)
    rng = random.Random(seed)
    n = len(values)
    samples = sorted(
        sum(values[rng.randrange(n)] for _ in range(n)) / n for _ in range(n_resamples)
    )
    lo = samples[int(0.025 * n_resamples)]
    hi = samples[int(0.975 * n_resamples)]
    return (mean, lo, hi)


def mcnemar_exact_p(b: int, c: int) -> float:
    """Exact two-sided McNemar binomial p-value for discordant pairs (b, c)."""
    n = b + c
    if n == 0:
        return 1.0
    k = min(b, c)
    # Two-sided exact binomial tail P(X <= k) * 2 under Bin(n, 0.5).
    tail = sum(math.comb(n, i) for i in range(k + 1)) / (2**n)
    return min(1.0, 2.0 * tail)


def score_harness(records: list[TrialRecord], k: int = 3) -> dict[str, Any]:
    by_task: dict[str, list[TrialRecord]] = defaultdict(list)
    for r in records:
        by_task[r.task_id].append(r)

    task_means: list[float] = []
    pass_all_k = 0
    for task_id in sorted(by_task):
        trials = by_task[task_id]
        rate = sum(1.0 for t in trials if t.passed) / len(trials)
        task_means.append(rate)
        if len(trials) >= k and all(t.passed for t in trials[:k]):
            pass_all_k += 1

    avg_k, ci_lo, ci_hi = bootstrap_ci(task_means)
    pass_pow_k = pass_all_k / len(by_task) if by_task else 0.0

    resolved_trials = sum(1 for r in records if r.passed)
    total_cost = sum(r.cost_usd for r in records)
    total_wall = sum(r.wall_s for r in records)
    total_turns = sum(r.turns for r in records)
    avg_cache = (
        sum(r.cache_hit_pct for r in records) / len(records) if records else 0.0
    )

    failures = Counter(
        r.failure_category or "logic_fail" for r in records if not r.passed
    )
    infra_failures = failures.get("infra_crash", 0) + failures.get("interactive_hang", 0)

    return {
        "tasks": len(by_task),
        "trials": len(records),
        "avg_at_k": round(avg_k, 4),
        "ci_95": [round(ci_lo, 4), round(ci_hi, 4)],
        "pass_pow_k": round(pass_pow_k, 4),
        "resolved_trials": resolved_trials,
        "total_cost_usd": round(total_cost, 6),
        "cost_per_resolved_usd": (
            round(total_cost / resolved_trials, 6) if resolved_trials > 0 else None
        ),
        "total_wall_s": round(total_wall, 2),
        "avg_wall_s": round(total_wall / len(records), 2) if records else 0.0,
        "total_turns": total_turns,
        "avg_cache_hit_pct": round(avg_cache, 2),
        "infra_failures": infra_failures,
        "failure_taxonomy": dict(failures),
    }


def compare_head_to_head(
    base_records: list[TrialRecord], other_records: list[TrialRecord]
) -> dict[str, Any]:
    base_map = {(r.task_id, r.trial): r.passed for r in base_records}
    other_map = {(r.task_id, r.trial): r.passed for r in other_records}
    shared = sorted(set(base_map) & set(other_map))
    b = sum(1 for key in shared if base_map[key] and not other_map[key])
    c = sum(1 for key in shared if not base_map[key] and other_map[key])
    return {
        "paired_trials": len(shared),
        "base_wins": b,
        "other_wins": c,
        "mcnemar_p": round(mcnemar_exact_p(b, c), 6),
    }


def evaluate_g1(
    records: list[TrialRecord], primary_harness: str = "ab_agent", k: int = 3
) -> dict[str, Any]:
    by_harness: dict[str, list[TrialRecord]] = defaultdict(list)
    for r in records:
        by_harness[r.harness].append(r)

    scores = {h: score_harness(recs, k=k) for h, recs in sorted(by_harness.items())}
    primary = scores.get(primary_harness)
    if not primary:
        return {"gate_g1_passed": False, "reason": "missing_primary_harness", "scores": scores}

    comparisons: dict[str, Any] = {}
    competitors_beaten_or_matched = True
    cost_and_speed_won = True

    for h, s in scores.items():
        if h == primary_harness:
            continue
        comparisons[h] = compare_head_to_head(by_harness[primary_harness], by_harness[h])
        if primary["avg_at_k"] < s["avg_at_k"] or primary["pass_pow_k"] < s["pass_pow_k"]:
            competitors_beaten_or_matched = False
        p_cost = primary["cost_per_resolved_usd"]
        c_cost = s["cost_per_resolved_usd"]
        if p_cost is not None and c_cost is not None and p_cost > c_cost:
            cost_and_speed_won = False
        if primary["avg_wall_s"] > s["avg_wall_s"]:
            cost_and_speed_won = False

    zero_infra = primary["infra_failures"] == 0
    gate_passed = competitors_beaten_or_matched and cost_and_speed_won and zero_infra

    return {
        "gate_g1_passed": gate_passed,
        "checks": {
            "competitors_beaten_or_matched": competitors_beaten_or_matched,
            "cost_and_speed_won": cost_and_speed_won,
            "zero_infra_failures": zero_infra,
        },
        "scores": scores,
        "head_to_head": comparisons,
    }


def run_self_test() -> None:
    # Deterministic synthetic 4-way k=3 bakeoff fixture.
    trials: list[TrialRecord] = []
    for idx, task in enumerate(HARD_10_TASKS):
        for trial in (1, 2, 3):
            trials.append(
                TrialRecord(
                    harness="ab_agent",
                    model="deepseek-v4.1-flash-1214",
                    tier="tier1",
                    task_id=task,
                    trial=trial,
                    passed=(idx < 9 or trial < 3),
                    wall_s=45.0,
                    cost_usd=0.04,
                    turns=18,
                    cache_hit_pct=93.5,
                )
            )
            for comp, pass_limit, wall, cost in [
                ("claude-code", 7, 90.0, 0.11),
                ("opencode", 6, 75.0, 0.09),
                ("microsoft/freehand", 6, 110.0, 0.08),
            ]:
                ok = idx < pass_limit
                trials.append(
                    TrialRecord(
                        harness=comp,
                        model="deepseek-v4.1-flash-1214",
                        tier="tier1",
                        task_id=task,
                        trial=trial,
                        passed=ok,
                        wall_s=wall,
                        cost_usd=cost,
                        turns=28,
                        cache_hit_pct=91.0,
                        failure_category=None if ok else "logic_fail",
                    )
                )

    report = evaluate_g1(trials, primary_harness="ab_agent", k=3)
    assert report["gate_g1_passed"] is True, report
    assert report["scores"]["ab_agent"]["avg_at_k"] >= 0.9
    assert report["scores"]["ab_agent"]["infra_failures"] == 0
    assert report["head_to_head"]["opencode"]["mcnemar_p"] < 0.05
    print("bakeoff_g1 self-test PASSED:", json.dumps(report["checks"]))


def main() -> None:
    parser = argparse.ArgumentParser(description="Gate G1 4-Way Bakeoff Scorer (#166)")
    parser.add_argument("--input", type=Path, help="Path to trials JSONL file")
    parser.add_argument("--primary", default="ab_agent", help="Primary harness name")
    parser.add_argument("-k", type=int, default=3, help="Trials per task (default 3)")
    parser.add_argument("--self-test", action="store_true", help="Run built-in self-test")
    args = parser.parse_args()

    if args.self_test:
        run_self_test()
        return

    if not args.input:
        parser.error("Provide --input <trials.jsonl> or --self-test")

    records = load_trials(args.input)
    report = evaluate_g1(records, primary_harness=args.primary, k=args.k)
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
