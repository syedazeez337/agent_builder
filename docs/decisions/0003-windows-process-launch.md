# 0003. Amortize Windows process launch with a warm PowerShell helper

- **Status:** proposed
- **Rungs:** 2 (process runner), 8 (tools and shell), 9 (workspace), 11 (harness plugins), 12 (forge)
- **Issue:** [#53](https://github.com/syedazeez337/agent_builder/issues/53)

## Context

Each Windows job admitted by `AB.Process.start/2` starts a fresh Windows PowerShell 5.1
worker. It loads .NET, authenticates two loopback connections and emits Job Object
bindings with `Reflection.Emit`. BEAM flushes the immutable lease before sending the
launch specification. The worker writes `.child` after spawning the target, before
signalling input readiness, and writes `.done` after cleanup. All of this adds cost to
a short command. Tools, git, harness plugins and forge integrations launch many of them.
The reported `ab_workspace` test times are about 225 s on Windows and 56 s on Linux.
Those are suite totals and include work beyond launching processes.

On this Windows worktree, `Measure-Command { & powershell.exe -NoProfile -Command exit }`
took **534 ms** in one run (exit 0). This measures process startup through exit. A probe
using a locally built `AB.Process` returned `:guardian_unavailable` before launching a
target. A direct BEAM `Port.open/2` for PowerShell returned `:einval` in this session.
`start/2` returns after admission, so its return time alone would only measure admission.

## Guarantees to keep

- A target starts only after a durable intent and with kernel tree containment already
  armed. Hard-killing BEAM, the helper or the guardian must reap supported trees,
  including children and grandchildren, even across the spawn-to-registration gap.
  Owner or worker loss, cancellation and deadlines must clean up the affected job.
- Ordinary target exit preserves its status and drains output within the existing
  bounds. Clean up surviving tracked descendants after early parent exit. Preserve the
  documented behavior for escaped and reparented descendants. On the current Windows
  backend the late sweep is best effort where CIM is restricted.
- Use owned handles or verified live identities for cleanup. Pin the process handle
  while checking identity and acting. Hold ambiguous leases for inspection. Preserve
  the helper witness, creation time and command-line identity checks for legacy
  records, including the child command digest. Never store raw target argv, environment,
  stdin or output in the ledger or log them. Treat uncertain launches as unresolved.
- Keep the [Supported limits](../../apps/ab_process/README.md#supported-limits) explicit.
  Windows 8 / Server 2012 remains the minimum for the existing backend. Hosts that forbid
  nested jobs still fail closed with the existing tagged errors. Unix cleanup and its
  PID-reuse limit are unaffected. Preserve the documented admission and recovery bounds
  and the known limits in issue #50.

## Options

| Option | Trade-off |
| --- | --- |
| One warm PowerShell helper per node | Amortizes PowerShell, .NET, binding emission and the control handshake. Keep a Job Object per launch so cancellation stays local. Helper loss affects all jobs it owns. |
| Cache emitted bindings on disk | Keeps the current per-child containment, identity and stream protocol. Saves emission only. Adds an executable cache with integrity, CLR and architecture compatibility, invalidation and file-lock concerns. |
| Smaller one-shot PowerShell launcher | Keep the isolated helper and ledger, trim setup and measure whether fewer handshake round trips help. It still loads PowerShell and .NET per job. A compiled native launcher is outside the project constraints. |
| Keep the runner and batch git calls | Retains all cleanup and recovery guarantees. Removes some launches where git supports batching with equivalent results. Tools, plugins and forge callers still pay for each launch. |

## Decision

Prototype the warm helper with Erlang/Elixir and Windows PowerShell only. Keep the
existing backend as the default until the tests and timings below pass.

1. Keep the guardian independent. Put a monitored, labelled launcher controller
   after it under the existing `:rest_for_one` supervisor and before the job supervisor
   and admissions. Retain a temporary, registered state machine per job. The helper
   opens a versioned, private control session. BEAM start and stop work uses bounded
   supervised tasks. In PowerShell 5.1, a non-blocking control loop dispatches work
   and signals cancellation. A bounded `RunspacePool` shares the `Reflection.Emit`
   bindings in the helper's AppDomain. Reserve a runspace per active job for blocking
   connects, file flushes, stream pumps, CIM cleanup and `taskkill`. Keep the separate
   authenticated data channels so stalled I/O and cleanup stay local to that job.
   A warm control session removes repeated helper startup and identity exchange. Measure
   the remaining handshakes separately before changing the stream transport.
2. Prepare a fresh, non-inheritable `KILL_ON_JOB_CLOSE` handle for each launch. Keep
   the helper outside those jobs. Bind the launch to its Job Object at process creation,
   using `CreateProcessW` with `STARTUPINFOEX`, `PROC_THREAD_ATTRIBUTE_JOB_LIST` and
   `PROC_THREAD_ATTRIBUTE_HANDLE_LIST`.
   Pass only that job's stdio handles to the target. Assigning a running or suspended
   process after creation leaves a crash window. Start the creation-path boot probe
   from the controller's `handle_continue/2` (B3). `AB.Process.start/2` waits for the
   probe to settle within a bounded deadline before admission, as it does for
   `Guardian.session/0`. Use the existing backend on hosts that support nested jobs
   but lack the required creation attributes.
3. Use `AB.Platform.Files` to flush a versioned intent with the helper generation, job
   ID and job identity before dispatch. Keep `.child` and `.done` evidence. Give each
   request a generation and an ordered sequence on the control channel. Reject stale
   or duplicate requests and reconcile a lost reply without relaunching. Keep the job
   armed until its cleanup outcome is durable. Use owned Job Object handles for live
   cleanup and preserve the documented ordinary-exit behavior. Read both lease formats.
   Live-session single-lease reaping acts only on the named job and leaves the shared
   helper running. Once the old session owner is confirmed dead, the dead-session sweep
   terminates the verified, pinned old warm helper so `KILL_ON_JOB_CLOSE` reaps its jobs.
   Withhold `READY` while any dead-session sweep is pending. Retry with bounded backoff
   and retain ambiguous leases for inspection.
4. When a worker or owner dies, cancel that job through control independently of stdin
   half-close or output demand. On BEAM control EOF or loss of the native guardian,
   close all armed handles. The independent guardian watches helper progress and can
   terminate a verified, pinned helper on a bounded control timeout. If the controller
   loses the guardian, it likewise fences the old helper before a new generation admits
   work. A hard helper kill closes the handles in the kernel. Keep uncertain leases and
   reconcile on boot. Cleanup cannot depend on a BEAM `terminate/2` callback.
5. Retain the current 32 active jobs, 64 pending admissions, frame and output limits,
   heap caps and monotonic admission, setup, run and cleanup deadlines. Bound the helper's
   buffers and control queue. Use exhaustive job and session phases. Preserve existing
   `[:ab, :process]` telemetry and record durations for helper readiness, handshakes,
   lease publication, target creation and cleanup, plus queue depth and stable outcomes.
   Job and generation identifiers suffice for correlation.

## Acceptance tests

- **W1, W2:** Kill the caller, worker, launcher controller, native helper, guardian and
  a separate BEAM at deterministic checkpoints. Cover before intent publication, after
  intent before creation, immediately after creation before `.child`, and before `.done`.
  Assert no uncontained target, no duplicate execution and no surviving supported tree.
  Verify one job's loss leaves a sibling running, shared helper loss reaps all its jobs,
  and a replacement admits work after reconciliation. Drop or delay replies and prove
  recovery rejects a previous generation. Use fake or mismatched PID, creation time,
  witness and digest records with a live bystander and verify it stays alive. Leave an
  old helper wedged after session-owner death. Verify the sweep kills it and its trees
  before `READY`, and that admission also waits for the controller probe to settle.
- **W5, W6, W7:** Inject full disk and denied writes at intent, sidecar and receipt. A
  missing intent prevents launch. Later write failures trigger safe cleanup and leave
  recoverable evidence. Hold Windows files without delete sharing and verify bounded
  retry and isolation. Stall control or streams and simulate stale deadlines on resume.
- **W8, W9:** Saturate 32 jobs and 64 admissions with concurrent traffic. Flood output,
  stop reading and block stdin. Assert bounded buffers, bounded cleanup, and prompt control
  and sibling progress. At pool capacity, stall one job in CIM or `taskkill` cleanup.
  Verify sibling stdin writes get acknowledgements within 2 seconds and sibling
  cancellations complete within the cleanup deadline while the first job is stalled.
  Property-test malformed, oversized, unauthenticated, duplicate
  and stale frames. Test stdin EOF and write acknowledgements, raw bytes, LF and CRLF,
  JSON lines, exit status and argument/environment isolation across jobs.
- **W10, W11:** Reap old leases with the new version and hold unknown records. Run rung 2
  tests on native Windows, macOS and Linux. Exercise both Windows backends, nested-job
  rejection, early parent exit, detached descendants and restricted CIM. Check Unicode,
  spaces, quotes and metacharacters through the rung 1 executable adapter. Run `mix check`.
- **Performance:** On the same native Windows host, compare both backends with a quiet,
  short `.exe` and the same environment and run limits. Report cold readiness separately.
  After readiness, run at least 100 sequential launches and repeat under bounded concurrent
  load. Record p50/p95 from `start/2` to target creation and to terminal event, stage timings,
  and the `ab_workspace` suite wall time. Require at least a 2x improvement in warm median
  time to target creation, with no regression in warm p95 time to terminal event.

## Consequences

The proposed default adds a shared launcher failure boundary and a versioned recovery
format. It keeps `AB.Process` callers and the Unix path unchanged. Dedicated per-job
containment and the compatibility backend retain the rung 2 lifecycle contract while
PowerShell initialization moves out of the steady-state launch path.
