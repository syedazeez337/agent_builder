# Parallel work plan

Derived from the **Needs** lists in `docs/plan/ladder.md` (v3). Recompute this file whenever a Needs list changes.

## Waves

A rung can start when every rung it needs is merged. Rungs in the same wave can run at the same time.

| Wave | Rungs | Width |
| --- | --- | --- |
| W0 | 0 Skeleton, CI and policy | 1 |
| W1 | 1 Platform · 22 Graph layout engine | 2 |
| W2 | 2 Process runner · 3 Data and contracts · 5 Observability · 19 Explorer benchmark | 4 |
| W3 | 4 Journal · 6 HTTP client · 14 HTTP server · 20 Code index · 21 Syntax highlighting | 5 |
| W4 | 7 Model provider · 8 Tools and security · 9 Workspace · 12 Forge adapter · 15 UI shell · 17 MCP · 26 Language-server plugins | 7 |
| W5 | 10 Native agent engine · 23 Explorer browser and components · 25 Summaries | 3 |
| W6 | 11 Harness plugins · 24 Explorer visualizations · 27 Desktop shell | 3 |
| W7 | 13 Minimal factory | 1 |
| W8 | 16 Factory console · 18 Team runtime | 2 |
| W9 | 28 Releases | 1 |
**Milestone 1 critical paths:** three chains of the same length (8 rungs, waves W0 to W7): 0 → 1 → 3 → 6 → 7 → 10 → 11 → 13, 0 → 1 → 5 → 6 → 7 → 10 → 11 → 13, and 0 → 1 → 3 → 4 → 8 → 10 → 11 → 13. Rung 2 (needed by 8, 9 and 12) is one wave short of critical. Rungs 2 and 4 each block three or more M1 rungs, so staff them as early as rung 6.

**After milestone 1:** 13 → 16 → 28 (rung 16 also needs 15, which needs 14).

**Focus (owner, 2026-11-28):** milestone 1 only. Lanes E and F are frozen until rung 13 merges; rung 14 is parked on its branch. Proposed, not yet decided: take rung 11 out of rung 13's Needs, so milestone 1 runs on the native engine and the harness plugins move to milestone 2.

## Lanes

A lane is a sequence of related rungs that one worker can carry, so context stays with the worker.

| Lane | Rungs | Milestones |
| --- | --- | --- |
| A Platform and workspace | 1 → 2 → 9 | M1 |
| B Data and state | 3 → 4, 5 | M1 |
| C Network and models | 6 → 7, 12, 17 | M1, M2 |
| D Agents and factory | 8 → 10 → 11 → 13 → 18 | M1, M3 |
| E UI | 14 → 15 → 16, 27 | M2, M4 |
| F Code explorer | 19, 22, 21 → 20 → 23 → 24, 25, 26 | M4 |
| Integration | 0, 28 | M1, M6 |

The explorer lane (F) needs nothing from the factory, but it competes for the same builders, so it waits for milestone 1.

## How parallel work stays safe

1. **Rung 0 first, alone.** It fixes the umbrella layout, conventions, CI and the native-code audit that every lane relies on.
2. **Interface first.** Each rung opens a small interface PR (behaviours, typespecs, schemas) before its implementation. Dependent lanes build against it with mocks.
3. **One branch and one worktree per rung:** `rung/NN-short-name`. One PR per rung, linked to its GitHub issue and milestone.
4. **Ownership:** each rung owns its umbrella app or directory. Changes outside it go through the owning rung's interface.
5. **Gates for every PR:** CI green on Windows, macOS and Linux; native-code audit green; review by an agent of a different model family than the author.
6. **Merge order follows the waves.** A PR whose Needs are not merged stays in draft.

## Working model (approved by the owner, updated 2026-11-28)

| Role | Who | Work |
| --- | --- | --- |
| Integrator, final reviewer, only merger | Claude (Claude Code) | Runs the native checks on Windows and Linux, routes failures back to the builder, writes task briefs, pushes and merges; edits scripts and docs, no product code |
| Builder and reviewer | agy, Gemini 4 Neon (`gemini-4-neon-medium`) | Builds its lane; reviews Codex's work |
| Builder and reviewer | Codex, `gpt-6.2-sol` at medium effort | Builds its lane; reviews Neon's work |

- Two build lanes run in parallel, one per engine. Every change is reviewed by the other engine.
- Up to three rungs in flight at once.
- Builders work in their own worktree under `.worktrees/` (gitignored) and never push or merge; the integrator pushes branches, opens PRs and merges.
- Headless agy cannot run shell commands: a denied command ends its turn. Neon writes code and tests without running them; the integrator runs `mix check` and sends the output back. Neon cannot read files outside its worktree, so review files are copied into the gitignored `apps/<app>/tmp/` or `tmp/`.
- Codex can run `mix check` in its sandbox but cannot open native ports; the integrator runs those tests natively.
- Every builder follows `AGENTS.md`.

### Reviews

- `scripts/review-rung.ps1` carries the severity rubric. A Blocker is a hard-constraint breach, a missing Done-when item, a realistic single-fault bug (crash, data loss, leak, security hole, wrong result on one OS), or a test that does not prove its claim. Multi-fault rare cases, third-party or shell limits and missing hardening are Should-fix: they become follow-up issues or documented limits and never block a merge.
- At most two review rounds per change. Round 1 is a full review. Round 2 (`-Round 2 -PriorReview <file>`) confirms the previous findings and checks only the changed code. If Blockers remain after round 2, the owner decides: cut scope, defer to an issue, or redesign.
- Prefer fixes that remove code. A fix that adds a coordinator, lock protocol or recovery state is a sign to narrow the design or document the limit.

### Merge gate

CI green on Windows, macOS and Linux; native-code audit green; cross-family review with no open Blockers under the rubric; integrator review passed. A red `main` stops all merges until it is fixed.