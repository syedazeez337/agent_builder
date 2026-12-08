# Philosophical Audit: Simon Willison's Agentic Engineering Patterns vs agent_builder

Audit date: 2026-12-08.
Source studied: all 16 chapters across 6 parts of `https://simonwillison.net/guides/agentic-engineering-patterns/`.

## Core philosophical theses

1. **Economic inversion.** Typing code has dropped near zero cost, while producing good code (correct, minimal, tested, error-handling, documented, accessible, secure) remains expensive. The craft shifts to problem selection, empirical prototyping, and zero tolerance for technical debt.
2. **Execution as epistemology.** Never assume LLM-generated code works until executed. Proof has three layers: run existing tests first, apply red/green TDD (watch the test fail before fixing), and run agentic manual tests (live servers, `curl`, browser automation, vision inspection, and Showboat-style mechanical proof-of-work logs).
3. **Cognitive debt.** Generating code faster than humans understand it turns the core system into a black box. Unreviewed PRs and unreviewed PR descriptions inflict cognitive load on collaborators. Linear walkthroughs with mechanically sliced code and interactive explanations pay down cognitive debt.
4. **Hoarding, recombination, and compound engineering.** Only figure out a useful trick once. Maintain a searchable hoard of working examples so agents recombine proven solutions. Because model weights do not learn across sessions, every project ends with a compound step that feeds lessons back into instructions, skills, and tools.
5. **Context economics and git as authored narrative.** LLMs are stateless and replay full history every turn. Prefix-cache immutability and lightweight read-only subagents protect the root context window. Git history is an authored story (`git log` to seed sessions, `git bisect` for regressions, surgical commit curation).
6. **Zero-build minimalism and human accountability.** Prefer plain HTML, vanilla ES modules, and plain CSS with no build step. Keep human authorship and accountability clear.

## Where agent_builder is ahead

- **All-weather BEAM fault tolerance (W1 to W11):** Durable intent/outcome journaling (`ab_journal`), orphan process tree reaping (`ab_process`), bounded memory and explicit timeouts everywhere, and holding ambiguous effects for the owner instead of blind retries.
- **Verification beyond unit tests:** StreamData property suites, cross-family review, commit-bound verification receipts (`ab_workspace`), pure policy gates (`ab_factory`), and Lean 4 formal proofs via Lynx (`AB.Factory.Gate`).
- **Permanent structural comprehension (Milestone 4):** Compiler-accurate Elixir/Erlang indexing (`ab_index`), lossless pure-Elixir syntax highlighting (`ab_source`), deterministic SVG layouts (`ab_graph`), interactive Explorer and Visualizations (`ab_web`), and shared MCP explorer tools (`AB.Index.MCP`).
- **Shared alignment:** Zero-build LiveView UI (`docs/decisions/0001-browser-ui.md`), small reviewed PRs, and simplicity bias ("prefer fixes that remove code").

## Tracked gaps and GitHub issues

| Issue | Milestone | Gap addressed | Source chapters |
| --- | --- | --- | --- |
| #121 | Hardening, speed and simplification | Lightweight read-only `Explore` and `TestRunner` subagent primitive in `ab_agent` (implemented in M3 pass) | Subagents |
| #122 | Hardening, speed and simplification | Prefix-cache immutability invariant and `cached_input_tokens` accounting in `ab_agent` and `ab_provider` (implemented in M3 pass) | How coding agents work |
| #123 | M5 Grow the factory | Showboat-style mechanically captured proof-of-work reports (`note`, `exec`, `image`) | Anti-patterns, Agentic manual testing, Linear walkthroughs |
| #124 | M5 Grow the factory | Multimodal vision input in `ab_provider` and live UI/browser manual testing in `ab_factory` | Agentic manual testing, Annotated prompts |
| #125 | M5 Grow the factory | Automated compound engineering retrospective loop in `ab_factory` | AI should help us produce better code |
| #126 | M4 Native code explorer | Searchable working-example hoard and recombination index in `ab_index` and `ab_mcp` (merged in PR #129) | Hoard things you know how to do, Adding a new content type |
| #127 | M4 Native code explorer | Linear walkthrough generator and interactive explanations in `/explorer` (merged in PR #129; UI revamp in #130) | Linear walkthroughs, Interactive explanations |
| #128 | Hardening, speed and simplification | Red/green TDD and test-first worker briefs, `git bisect` workflows, and self-teaching `--help` across `mix ab.*` CLIs (implemented in M3 pass) | First run the tests, Red/green TDD, Using Git, Agentic manual testing |
| #130 | Hardening, speed and simplification | Production IDE-grade Explorer & Visualizations UI revamp with mandatory real-browser screenshot verification | Agentic manual testing, Artifacts |
