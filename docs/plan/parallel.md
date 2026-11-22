# Parallel work plan

Derived from the **Needs** lists in `docs/plan/ladder.md` (v3). Recompute this file whenever a Needs list changes.

## Waves

A rung can start when every rung it needs is merged. Rungs in the same wave can run at the same time.

| Wave | Rungs | Width |
| --- | --- | --- |
| W0 | 0 Skeleton, CI and policy | 1 |
| W1 | 1 Platform · 3 Data and contracts · 5 Observability · 14 HTTP server · 19 Explorer benchmark · 22 Graph layout engine | 6 |
| W2 | 2 Process runner · 4 Journal · 6 HTTP client · 15 UI shell · 21 Syntax highlighting | 5 |
| W3 | 7 Model provider · 8 Tools and security · 9 Workspace · 12 Forge adapter · 17 MCP · 20 Code index | 6 |
| W4 | 10 Native agent engine · 23 Explorer browser and components · 25 Summaries · 26 Language-server plugins | 4 |
| W5 | 11 Harness plugins · 24 Explorer visualizations · 27 Desktop shell | 3 |
| W6 | 13 Minimal factory | 1 |
| W7 | 16 Factory console · 18 Team runtime | 2 |
| W8 | 28 Releases | 1 |

**Critical path:** 0 → 3 → 6 → 7 → 10 → 11 → 13 → 16 → 28. Delays on these rungs delay everything; staff them first.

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

The explorer lane (F) needs nothing from the factory, so it can run beside milestone 1 from wave 1.

## How parallel work stays safe

1. **Rung 0 first, alone.** It fixes the umbrella layout, conventions, CI and the native-code audit that every lane relies on.
2. **Interface first.** Each rung opens a small interface PR (behaviours, typespecs, schemas) before its implementation. Dependent lanes build against it with mocks.
3. **One branch and one worktree per rung:** `rung/NN-short-name`. One PR per rung, linked to its GitHub issue and milestone.
4. **Ownership:** each rung owns its umbrella app or directory. Changes outside it go through the owning rung's interface.
5. **Gates for every PR:** CI green on Windows, macOS and Linux; native-code audit green; review by an agent of a different model family than the author.
6. **Merge order follows the waves.** A PR whose Needs are not merged stays in draft.

## Workers available

| Worker | How it runs | Use for |
| --- | --- | --- |
| Claude (this session as integrator, plus subagents in isolated worktrees) | Claude Code | Rung 0, interface reviews, integration, any lane |
| Codex `gpt-6.2-astra` | `codex exec` in the rung's worktree, workspace-write sandbox | Any lane; cross-family reviewer for Claude and agy |
| agy `gemini-4-hydrogen-xhigh` | `agy -p` in the rung's worktree | Any lane; cross-family reviewer for Claude and Codex |

The working model (who does which lane, how many lanes at once, who merges) is pending the owner's approval.
