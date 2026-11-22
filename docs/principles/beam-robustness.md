# BEAM-native and all-weather by design

Binding principles, 2026-11-22. Every rung, plan and review applies them. When a design choice is not obviously covered, choose the option that keeps failures small, visible and recoverable.

The goal: the system keeps doing useful work, or stops safely and explains why, whatever happens around it. Crashes, network loss, provider outages, full disks, sleeping laptops, slow antivirus scans, power cuts and overload are normal weather, not exceptions.

## Part 1. Use what the BEAM gives us

| # | Principle | In practice |
| --- | --- | --- |
| B1 | **Supervise everything long-lived** | No bare `spawn` or unsupervised `Task.start`. Every process lives in a supervision tree with a deliberate strategy (`one_for_one`, `rest_for_one`, `one_for_all`) and restart intensity. Fire-and-forget work goes under a `Task.Supervisor` |
| B2 | **Let it crash, at the right boundary** | Handle expected errors (`{:error, reason}`); crash on unexpected ones. Put the boundary where a crash loses the least: one process per agent, per run, per tool call, per MCP connection, per provider stream, per file being indexed |
| B3 | **State that matters survives the process** | A process's important state is rebuilt from the journal in `init/1`. Restart is a normal path, so `init/1` is idempotent and fast; slow recovery goes to `handle_continue/2` |
| B4 | **Lifecycles are state machines** | Anything with phases (run, issue, worker, connection, refresh) is a `:gen_statem` or an explicit state record with exhaustive transitions. Illegal transitions are impossible, not checked |
| B5 | **Name through registries, not atoms** | Dynamic processes are named with `Registry` (or `:pg` for groups). Never create atoms from external input (`String.to_atom/1`, `binary_to_term` without `:safe`): the atom table is never collected |
| B6 | **Share reads without bottlenecks** | Hot read paths use ETS (`read_concurrency`), `:persistent_term` for rarely changing config, `:counters`/`:atomics` for metrics. A single `GenServer` in front of shared data is a bottleneck; partition with `PartitionSupervisor` or ETS |
| B7 | **Never block a process that others wait on** | `GenServer` callbacks stay short. Slow or external work (model calls, git, disk scans) runs in supervised tasks and reports back by message |
| B8 | **Timeouts are explicit** | Every `call`, receive, port read, HTTP request and external command has a deliberate timeout. `:infinity` only with a written reason |
| B9 | **Monitor what you depend on** | Monitor processes and ports you depend on; link only when lifetimes are truly shared. Cleanup that must happen does not live only in `terminate/2` (it does not always run); use monitors, the guardian (rung 2) and boot reconciliation |
| B10 | **Back-pressure, not unbounded queues** | No unbounded `cast` streams into one process. Producers wait (calls with timeouts, demand, or bounded queues) or work is shed with a clear error. Watch mailbox length in telemetry |
| B11 | **Bound every process** | Agent, tool and parser processes set `max_heap_size` so one runaway process is killed instead of the node. Mailbox-heavy processes use `message_queue_data: :off_heap` |
| B12 | **Binaries and streams, not big copies** | Large data moves as binaries or iodata, files are streamed (`File.stream!/3`), payloads over a few KB go to the blob store and travel by reference |
| B13 | **Observable by default** | `:telemetry` events at every boundary, `Logger` metadata (run, agent, rung), process labels (`Process.set_label/1`) on every long-lived process so `:observer`, LiveDashboard and crash reports name them |
| B14 | **Ordered start, ordered stop** | Supervision order equals dependency order; shutdown is the reverse. Children set shutdown timeouts; long work drains or checkpoints on shutdown |
| B15 | **Distribution-ready, not distribution-dependent** | Nothing assumes a single node (no node-local singletons without a registry), but nothing requires a cluster either |
| B16 | **Time done right** | Durations use monotonic time (`System.monotonic_time/1`); timestamps use system time and tolerate clock jumps, suspend and resume |
| B17 | **Configuration at runtime** | Deployment settings in `config/runtime.exs` and read once at start; never read env vars deep inside code paths |

## Part 2. All-weather conditions

Every rung states which of these it is exposed to and how it behaves. Its tests simulate them.

| # | Weather | Required behaviour |
| --- | --- | --- |
| W1 | **Process crash** anywhere | Supervisor restarts it; state rebuilt from the journal; no duplicate external effects (effect intents, rung 4) |
| W2 | **Node crash or power loss** | On boot: journal repaired and replayed, orphaned children reaped (rung 2), in-flight effects reconciled or held for the operator |
| W3 | **Network loss or provider outage** | Circuit breaker opens; work queues or pauses with a visible reason; resumes on recovery; no tight retry loops; optional fallback provider |
| W4 | **Rate limits and slow providers** | Honour `Retry-After`; token-bucket limits per provider; streams time out per chunk, not only per request |
| W5 | **Disk full or unwritable** | Journal write failure stops new work, keeps the node up, reports clearly; no silent data loss |
| W6 | **Windows file locks and antivirus scans** | `eacces`/`ebusy` on Windows are retried with bounded backoff where safe; never assumed permanent on first failure |
| W7 | **Sleep, hibernate, clock jumps** | Timers based on monotonic time; connections and streams detect staleness and reconnect after resume |
| W8 | **Overload** (many agents, huge repos) | Bounded concurrency per resource; back-pressure; memory per process capped; the console stays responsive |
| W9 | **Bad input** (malformed JSON, huge files, binary files, odd paths, hostile tool output) | Validated at the boundary; size limits; untrusted text labeled as data; never crashes a supervisor tree upwards |
| W10 | **Partial upgrades and restarts** | Schema versions on journal and stored data; old records readable; a restart mid-run resumes |
| W11 | **Different OSes** | Same behaviour on Windows, macOS and Linux: paths, case, line endings, executables, signals vs `taskkill`, file locking |

## Part 3. How we prove it

- **Fault injection tests** (rung 5 hooks): kill processes at chosen points, fail writes, drop connections, and assert recovery.
- **Chaos test per app** once it has a supervision tree: repeatedly kill random children under load, assert the app converges to a healthy state with no lost or duplicated effects.
- **Property tests** with StreamData (pure Elixir) for parsers, validators, path handling, layout engines and state machines.
- **Concurrency tests**: many callers at once; assert no deadlock, bounded mailboxes, bounded memory.
- **Clock and time tests** with an injectable clock module instead of real sleeps.
- **Three OSes in CI** for all of the above.

## Part 4. Review checklist (every PR)

1. Every long-lived process is supervised, named through a registry, labeled, and has a chosen restart strategy.
2. Crash boundaries are where a failure loses least; important state survives restart.
3. Every external call, `GenServer.call` and receive has a deliberate timeout.
4. No unbounded queues or atom creation from input; memory per process bounded where it can grow.
5. Telemetry events and log metadata at the module's boundaries.
6. The weather conditions (W1 to W11) that apply are named in the PR and covered by tests.
7. Behaviour is identical on Windows, macOS and Linux.
