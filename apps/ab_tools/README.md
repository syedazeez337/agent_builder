# ab_tools

Tools and security core (rung 8). Provides the tool behaviour, ETS-backed
registry, per-actor policy and role-scoped credentials, journaled dispatch
boundary, secret redaction, untrusted output envelopes, native tools, and
deterministic test doubles for downstream rungs.

## Public contract

* `AB.Tools.Tool` - behaviour for tools (`name/0`, `description/0`,
  `input_schema/0`, optional `output_shape/0`, `effect_class/0`, optional
  `path_fields/0`, optional `untrusted_output?/0`, `call/3`). Input schemas
  are JSON Schema Draft 2020-12 objects compiled through `AB.Data.Contracts`.
  Tools return `{:ok, output}`, `{:error, {:unknown_effect, reason}}` when an
  external effect may have occurred without confirmation, or `{:error, reason}`
  for a confirmed failure.
* `AB.Tools.Registry` - bounded ETS-backed registry for registering, looking
  up, and listing tools with their schemas for a model. Rejects duplicate names
  and invalid schemas at registration time, and handles ETS table disappearance
  cleanly on reads.
* `AB.Tools.Policy` - per-actor roles (`:worker`, `:reviewer`, `:explorer`, or
  custom roles via `new_role/1`) controlling allowed tool names, effect classes
  (`:read`, `:write`, `:shell`, `:network`), path scopes via
  `AB.Platform.Path`, and non-privileged credential kinds (`:model_api`,
  `:forge_read`, `:mcp_auth`).
  * The default `:worker` preset allows `[:read, :write]` only; `:shell` must
    be opted into explicitly.
  * Filesystem tools declaring `path_fields/0` must provide every declared path;
    dispatch resolves paths against `context.worktree`, verifies containment in
    `path_scopes`, and passes the resolved absolute path to `call/3`.
  * Privileged forge operations (`:forge_write`, `:forge_merge`) are performed
    by the dispatcher outside tool dispatch (rungs 12 and 13), never by a tool.
    Both `Policy.new_role/1` and `Context.new/1` refuse `:forge_write` and
    `:forge_merge` with a tagged error.
* `AB.Tools.Context` - execution context carrying `run_id`, `actor`, `worktree`,
  role-scoped non-privileged `credentials`, injectable `clock`, and `metadata`.
  `Context.new/1` refuses `:forge_write` and `:forge_merge` credentials, and
  `Inspect` redacts all credential values.
* `AB.Tools.dispatch/4` (and `dispatch/5`) - single entry point taking a bound
  `{journal, run}` pair (as returned by `AB.Journal.open/4` or verified via
  `AB.Tools.bind_journal/2`):
  * Refuses any context carrying `:forge_write` or `:forge_merge` credentials.
  * Verifies that the journal handle's own `AB.Journal.run_id/1` matches both
    `run.id` and `context.run_id`, even for an empty journal.
  * Emits the registered tool name in telemetry after a successful lookup and
    `:unknown_tool` on a miss, never the raw caller-supplied string.
  * Validates input and enforces policy before journaling or running.
  * Supports local `:task_supervisor` references only (PID, registered atom, or
    local `{:via, ...}`); `{:global, _}` and `{name, node}` references are
    rejected explicitly.
  * Reserves a supervised guard slot with a bounded admission call (the guard
    exits at the request deadline if `:go`/`:cancel` never arrives), and
    redacts and syncs an `AB.Journal.EffectIntent` before execution.
  * Holds the tool callback until dispatch has received and monitored the
    worker PID (keeping the deadline active through the handshake), then runs
    the tool with `max_heap_size`, caller-exit monitoring for the full run,
    in-worker redaction/wrapping and `max_output_bytes` enforcement (minimum
    `256` bytes via `AB.Tools.min_output_bytes/0` to cover fixed worker control
    messages) on the complete worker message (result plus journal copy on both
    success and confirmed error), and in-worker crash catching so raw
    exceptions and `:DOWN` reasons never leak secrets to logs, telemetry, or
    callers.
  * On timeout, sends an untrappable `:kill` directly to the worker process and
    waits for its `:DOWN` before returning.
  * Records and syncs `AB.Journal.EffectOutcome` with trust classification
    metadata (`"trust"`, `"source"`, `"nonce"`) and wraps untrusted results on
    both success and error branches.
  * Leaves crashes, heap kills, timeouts, supervisor loss, malformed returns,
    and `{:error, {:unknown_effect, _}}` unresolved for `AB.Journal.reconcile/3`.
* `AB.Tools.Untrusted` - delimited, labeled envelope with a per-envelope random
  boundary nonce marking external content as data, not instructions.
* `AB.Tools.Redact` - redacts context credential values, common token patterns,
  and sensitive map keys. `journal_safe/3` keeps only UTF-8 JSON string keys
  (dropping non-string keys without inspecting them), preserves redacted keys,
  and bounds oversized values and lists.
* `AB.Tools.Testing.Script`, `AB.Tools.Testing.ScriptedTool`, and
  `AB.Tools.Testing.MemoryJournal` - deterministic mocks for tests and rung 10.

## Operational notes and known limits

* **Privileged forge operations**: `:forge_write` and `:forge_merge`
  credentials are never accepted by `ab_tools`. The dispatcher performs
  privileged forge operations directly outside tool dispatch (rungs 12 and 13).
* **Reconciliation timing**: boot reconciliation (`AB.Journal.reconcile/3`)
  must not run while the original tool task can still act. Wait for the task
  process to exit (or confirm the old node/process is gone) before reconciling.
* **Journal write serialization and resume**: callers must serialize journal
  writes per run or handle `{:error, {:journal_error, :overloaded, intent_id}}`
  after an effect, because the production disk journal admits one operation at
  a time. When resuming a known effect, pass the persisted `:intent_id` option;
  a fresh `dispatch/4` generates a new ID.
* **Registry restart**: `AB.Tools.Registry` owns its ETS table, so a registry
  restart clears registrations until the hosting application (or rung 10/13
  startup) re-registers its tool set.
* **Filesystem trust model and known limits**:
  * `AB.Tools.Policy` enforces lexical path containment using the host
    platform's default case convention, and `AB.Tools.Native.PathGuard`
    canonicalizes symlinks and Windows junctions against the authorized scopes
    and worktree before any read, edit, create, or search operation.
  * **Trusted worktree trees**: native file tools assume the worktree directory
    tree is not concurrently mutated by hostile code outside the BEAM. If an
    external process replaces a verified directory with a symlink or junction
    between `PathGuard` verification and the subsequent open or publication,
    the OS follows the new link.
  * **Case convention**: path scope containment follows the host platform's
    default case convention (`AB.Platform.Path`). Case-sensitive APFS or NTFS
    volumes with case-distinguishing sibling scopes are not supported.
  * **External concurrent edits and lock lifetime**: `AB.Tools.Native.PathLock`
    serializes BEAM-local `edit_file` calls per canonical path and re-checks the
    snapshot immediately before publication. Serialization is scoped to the
    lifetime of the `PathLock` server process (a lock server crash between
    re-check and `Files.write/2` resets active owners), and an external editor
    outside the BEAM writing in the exact same instant between re-check and
    rename remains an inherent filesystem race.
  * **Search backend limits**:
    * `git grep` records are delimited by LF before parsing NUL-separated fields,
      so tracked filenames containing a literal newline (`\n`) are not supported.
    * `git grep` whole-file redaction matches each returned line against the
      same line in the current file and fails closed to `[REDACTED]` if the
      file cannot be read or changed after `git grep` ran.
    * The pure-Elixir walker relies on OTP's `:file.list_dir/1` before applying
      its entry budget.
* **Test double scale**: `AB.Tools.Testing.Script` retains all queued steps and
  recorded calls in memory; use it for unit and integration tests, not
  prolonged soak runs.

## Native tools

Register all built-in native tools with `AB.Tools.Native.register_all/1`
(list available modules via `AB.Tools.Native.modules/0`):

* `AB.Tools.Native.ReadFile` (`"read_file"`, `:read`, untrusted) - bounded
  UTF-8 file reads inside the worktree with optional 1-based inclusive
  `start_line`/`end_line` range. Redacts the full file content before slicing
  so multiline secrets never leak across ranged reads, and returns content in
  `AB.Tools.Untrusted` plus a `"sha256:<hex>"` raw-byte snapshot tag.
* `AB.Tools.Native.Search` (`"search"`, `:read`, untrusted) - lists files via
  `git -c core.quotepath=false ls-files -z` and searches content via
  `git -c core.quotepath=false grep -n -z -E` as supervised `AB.Process` jobs
  with fixed argv, NUL-delimited parsing, scrubbed git/proxy/credential
  environment overrides, bounded output, and deadline; falls back to a bounded
  pure-Elixir walker outside git repositories. Both `git grep -E` and the
  walker accept POSIX Extended Regular Expressions (`|`, `+`, `?`, grouping);
  PCRE-only extensions are walker-specific.
* `AB.Tools.Native.EditFile` (`"edit_file"`, `:write`) - exact string or
  1-based line range edits serialized per canonical path via
  `AB.Tools.Native.PathLock`, gated on the caller's snapshot tag with a
  pre-publish re-check (rejecting stale edits with `{:error, :stale_snapshot}`
  without modifying the file), delimiter-aware CRLF/LF preservation, bounded
  output size checks before allocation, and atomic publication via
  `AB.Platform.Files.write/2`.
* `AB.Tools.Native.CreateFile` (`"create_file"`, `:write`) - creates a new file
  strictly via `AB.Platform.Files.write_new/2` (temp file, flush, exclusive
  link), refusing if the path already exists and never exposing a partial file.
* `AB.Tools.Native.Shell` (`"shell"`, `:shell`, untrusted) - executes an
  executable directly via `AB.Platform.Executable` and `AB.Process` (no shell
  wrapper) inside a symlink-verified `cwd` with `env_mode: :clean`, pre-launch
  credential rejection across `command`, `args`, `stdin`, and `env`, bounded
  output with secret redaction, confirmed exit status reporting, and
  `{:error, {:unknown_effect, reason}}` on interruption or hard output overflow.
