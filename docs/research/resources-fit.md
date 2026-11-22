# How ratio, andon and codekb fit together

Research notes, 2026-11-22. Commits are pinned in `resources.lock`.

## One line each

| Project | Layer | What it is | Stack |
| --- | --- | --- | --- |
| andon | Outer loop (the factory) | A one-person software factory. A Chief of Staff agent turns a file-based issue ledger (`kanban`) into one worker per issue, each in its own git worktree. A reviewer from a different model family reviews the PR. A rule-based gate decides what merges without a person. | Go CLIs (`andon`, `kanban`), Docker "cell" per trust boundary, Claude Code + Codex, herdr/hc terminals |
| ratio | Inner loop (one task, many agents) | Runs a team of agents on one request: lead reviewer plans, workers agree on write ownership, a task DAG runs in parallel, verification commands run on a staged candidate, a typed verdict gates publication. Everything goes to a SQLite journal. | Rust (`ra`), any OpenAI-compatible endpoint, web dashboard and TUI, stdio MCP |
| codekb | Context layer (understanding) | Cross-repository code understanding. Tree-sitter symbols plus call graph, LLM business-behavior descriptions per function, vector search, impact analysis. Exposed over MCP. | Python backend, TS frontend, AWS Bedrock + S3 Vectors + KMS |

## The fit

```text
             Owner (called only for the five decision kinds)
                               |
  +----------------------------v-----------------------------+
  | ANDON  (what to do, when, and whether it may merge)      |
  |  ledger -> Chief of Staff -> issue brief -> worker slot  |
  |                                   |          ^           |
  |                                   |   report, PR, gate   |
  +-----------------------------------|----------|-----------+
                                      v          |
  +-----------------------------------------------------------+
  | WORKER ENGINE (how one issue gets done)                   |
  |  today: one Claude Code or Codex session                  |
  |  option: RATIO team (plan, DAG, staged verify, verdict)   |
  +---------------------------|-------------------------------+
                              | MCP tools
  +---------------------------v-------------------------------+
  | CODEKB (which repos and code are involved, what breaks)   |
  +-----------------------------------------------------------+
```

- **CodeKB feeds both other layers.** Its README explicitly targets "autonomous software factories". For Andon it answers the step Andon still does by hand: which client repos an issue touches (Andon clones them into `.ghq/` manually). For workers it supplies semantic search and `show_dependencies(raw_output=true)` impact analysis.
- **Ratio could be an Andon worker profile.** Andon profiles (`package/templates/*.md`, overridable via the cell's `templates.local/`) are just launch commands. A `ratio` profile would run `ra --headless` in the issue worktree for issues too big for one agent.
- **The control philosophies overlap, so pick one owner per concern.** Both have a planner, a reviewer, verification and a merge/publish gate. Andon's gate and cross-family review should stay the final authority. Ratio's verdict becomes evidence inside the worker step, not a replacement for Andon's gate.

## Integration gaps found in the code

1. **Transport mismatch.** Ratio's `McpServer` config only has `command`/`args` (stdio). CodeKB serves Streamable HTTP at `/mcp/mcp`. A stdio-to-HTTP bridge (for example `mcp-remote`) is needed between them. Claude Code and Codex inside Andon can connect to HTTP MCP directly.
2. **Worker contract.** Andon workers must call `andon issue report` / `ready` / `ask` / `review-request` and are policed by Claude Code hooks (Stop, stop-check). Ratio knows none of this. A wrapper must run `ra`, map its exit code (0 approved, 2 rejected, 3 exhausted) and its assessment into `andon issue report --data`, and open the PR.
3. **Gate tier.** Adding a profile under `templates.local/**` or a `**/.mcp.json` is tier C in `package/gate.json`, so the owner must merge those changes.
4. **Platforms.** Andon needs Linux or WSL with Docker. CodeKB local mode needs Linux/macOS, Docker and an AWS account with Bedrock (Claude + Titan embeddings), so it has a real AWS cost. Ratio is cross-platform Rust 1.85+.
5. **Model endpoints.** Ratio needs an OpenAI-compatible endpoint with tool calling (OpenRouter, vLLM, Ollama and so on). Andon uses Claude Code and Codex subscriptions. CodeKB uses Bedrock. Three separate credentials.
