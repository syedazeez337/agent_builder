# 0001. Browser UI: Bandit and Plug, then Phoenix LiveView with no build step

- **Status:** accepted, 2026-11-22
- **Rungs:** 14 (HTTP server), 15 (UI shell and component kit), 16, 23, 24

## Context

The console and the code explorer need a fast, live, keyboard-driven browser UI. Constraints: pure Erlang/Elixir dependencies, no native code, no Go or Rust tools, so no esbuild, no Tailwind v4, no `file_system`. The two reviews differed: Codex suggested Plug and Bandit with static assets first; agy suggested Bandit and LiveView with prebuilt JavaScript.

## Decision

Take both, in order:

1. **Rung 14:** Bandit and Plug only. Loopback bind, Host-header check, per-session token. Useful on its own for MCP over HTTP (rung 17) and health endpoints.
2. **Rung 15:** Phoenix and Phoenix LiveView on top, with **no JavaScript build step**:
   - Serve the prebuilt `phoenix.min.js` and `phoenix_live_view.min.js` straight from the dependencies' `priv/static` with `Plug.Static` (`from: {:phoenix, "priv/static"}`, `from: {:phoenix_live_view, "priv/static"}`). Checked: both files ship in Phoenix 1.8.17 and LiveView 1.2.15, and the LiveView bundle defines a global `LiveView` with `LiveSocket`.
   - Our own JavaScript is plain ES modules served as files (browsers load them natively). LiveView hooks are passed to `LiveSocket` from those modules.
   - **No colocated hooks** (`Phoenix.LiveView.ColocatedHook`): they require a bundler.
   - Plain CSS with design tokens as CSS custom properties; one stylesheet per concern; light and dark themes.
   - No `phoenix_live_reload` (it depends on `file_system`, which ships native watchers).

## Consequences

- Live updates, server-rendered components and LiveView testing without any non-BEAM build tool.
- We write our own CSS and small JS hooks (D6 exception), kept in `apps/ab_web/priv/static/`.
- Upgrading Phoenix or LiveView only needs the prebuilt files to keep shipping; rung 0's audit and rung 15's tests catch a change.
