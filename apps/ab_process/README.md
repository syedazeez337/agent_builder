# Process runner

Prepare a launch with `AB.Platform.Executable`. Start it with
`AB.Process.start/2` and pull events with `AB.Process.next/2`. The caller
that starts the job owns the stream. A nonzero exit code is delivered as
`{:ok, {:exit, code}}`. Read timeouts leave the job running. Other stream
errors are terminal.

```elixir
{:ok, executable} = AB.Platform.Executable.resolve("git")
{:ok, launch} = AB.Platform.Executable.prepare(executable, ["--version"], "")
{:ok, job} = AB.Process.start(launch, timeout: 5_000)
{:ok, {:line, version}} = AB.Process.next(job)
{:ok, {:exit, 0}} = AB.Process.next(job)
```

Output modes are `:lines`, `:json_lines` and `:bytes`. Both output channels
share the stream. Ordering within each channel is preserved. Concurrent
writes to the two channels may interleave. Use a quiet stderr with a
machine-readable stdout protocol. In line modes, LF and CRLF delimit
records, and EOF delivers any final nonempty fragment. Some Windows programs
write a UTF-8 byte-order mark before their output. Line and JSON Lines modes
remove one such mark at the start of the merged stream. Byte mode preserves
every byte, with chunk boundaries determined by the transport.

Stdin bytes are forwarded verbatim. Launch stdin closes by default. With
`stdin: :open`, call `AB.Process.write/2` and `AB.Process.close_stdin/1` to
manage input. Retry a write that returns `:stdin_busy` after startup finishes.
Reads pull data from the OS. A job whose caller stops reading can block its
target on output until the job deadline or cancellation.

## Lifecycle and recovery

The app supervises a node guardian and up to 32 temporary job state
machines. Each job owns a monitored Port for the native helper, separate
authenticated loopback sockets for input and output, and a monitor on the
calling BEAM process. It never
restarts a target. If the node guardian dies, the supervisor stops the
current jobs before accepting work through a replacement. Dead or
cancelled callers release their resources without needing a read. When an
owner dies, the worker waits for bounded native cleanup and reconciles
its lease before releasing the slot.

The native helpers are the OS-script exception in the plan. Linux and
macOS use Bash with noninteractive job control and require `bash`,
`ps` and the standard file utilities. Windows uses Windows PowerShell
5.1, .NET process streams, in-memory `Reflection.Emit` P/Invoke bindings
to `kernel32.dll` Job Object APIs (no native binary, NIF, or build
dependency ships), and the system `taskkill.exe`. Launch arguments
and environment overrides travel through an authenticated per-job
loopback connection and are passed to the target directly. Windows must
serialize argv for CreateProcess using Windows argument quoting. The
rung 1 adapter handles batch files with its restricted argv contract.

The target can start only after the worker publishes the helper PID,
creation time and command line with a flushed immutable lease. The
command line contains the helper and job ID. Target arguments,
environment overrides, input and output stay out of the ledger.
The helper has a separate stdin control pipe. EOF or a cancellation
byte on that pipe triggers cleanup independently of the worker.
The node guardian scans the leases on its own stdin EOF. It also scans
stale sessions before announcing readiness. Windows verifies helper
creation time and the kernel event that the helper named from its own
command line and creation time. Unix verifies the worker group leader's
creation time, command line and process group, freezes the leader with
`SIGSTOP`, re-verifies its identity, walks `/bin/ps` in bounded rounds to
freeze every descendant and group member, sends `SIGKILL` to the whole set
and verifies none remain. Stopping parents before killing prevents live
children from being reparented to PID 1 mid-walk. PID-based verification
and signaling are separate OS operations. Unix controller cleanup also
re-checks controller parent, start time and non-zombie state immediately
before `SIGKILL`; because pure Bash lacks an atomic `pidfd` signal, a narrow
kernel PID-reuse window remains if `SIGCHLD` reaps the controller right
before `SIGKILL`.

Set `:ab_process, :state_dir` or `AB_PROCESS_STATE_DIR` before starting
the app to select an owner-controlled local directory. The default is a
per-user directory under the OS temporary directory. Use the same
directory across retries and restarts. Windows deployments that run
under multiple logon sessions should use a different directory for each
session. Leases with ambiguous identity stay on disk for inspection.
A confirmed helper outcome permits automatic removal of its lease.
Downstream workflow effects still need the durable journal from rung 4.

| Case | macOS and Linux | Windows |
| --- | --- | --- |
| Worker or BEAM killed while target is running | The outer helper runs a freeze-then-kill tree walk over the worker group leader's descendants and process group, reaching children that called `setsid` or `setpgid` (including OTP `Port.open` grandchildren). The node guardian reaps verified live leases the same way. | The helper calls `taskkill /T /F` on the live target. The node guardian can also reap a verified live helper and its tree. |
| Guardian dies first | Existing jobs close their helper control pipes. The replacement checks the old leases and freeze-kills any verified live worker trees. | Same. Recovery can also use the live helpers' Windows identity witnesses. |
| Crash while the helper waits for registration | The target has received no launch specification. | Same. |
| Original target exits before its descendants | Surviving process-group members and their live descendants (including `setsid` children of those survivors) are frozen and killed before the helper exits. A descendant that both left the process group (`setsid` or `setpgid`, such as an OTP `Port.open` child) and lost its parent before cleanup started has already been reparented to PID 1 outside the group and is unsupported for automatic cleanup. | A CIM query can identify direct surviving children for a best-effort sweep. Hosts that deny CIM rely on cleanup while the target tree is still live. |
| Detached descendant | A process that double-forks and daemonises (exiting its intermediate parent and leaving the process group before cleanup starts) cannot be found by the tree walk and is unsupported. A single-fork descendant that calls `setsid` or `setpgid` while its parent stays alive is still reached and killed. | A descendant whose ancestry is broken by exited intermediates or a separate launcher can leave the tracked tree. |
| Recorded PID cannot be verified | Boot recovery only reaps a verified live worker group leader; if the leader vanished without a confirmed cleanup receipt, recovery holds the lease because descendants outside its group cannot be proven gone. | Recovery holds the lease for inspection. |

The runner is for process lifecycle management, not sandboxing of
untrusted executables. On Windows, each worker helper assigns itself and
its target tree to a `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE` Job Object
before spawning the target and keeps it armed until cleanup finishes and
the `.done` receipt is written. Clean completion clears the kill-on-close
limit before closing the handle so detached descendants follow the
documented contract, while helper crashes or interrupted cleanups let
the kernel terminate every remaining process in the job. The `.child`
sidecar stores the target PID, creation ticks, SHA-256 digest of the
expected command line, and job marker so recovery never kills an
unverified process and never stores target arguments on disk. This
requires Windows 8 / Server 2012 or newer without an enclosing Job
Object that forbids nested jobs (for example via UI restrictions). The
guardian probes nested Job Object assignment before announcing readiness
and enters `:configuration_error` with `{:error, :job_object_unavailable}`
(and telemetry `outcome: :job_object_unavailable`) if Windows rejects
nesting; worker-level assignment failures return `{:error, :job_object_failed}`.

### Warm Windows backend

`:per_job` remains the default. To opt in, set
`config :ab_process, :windows_backend, :warm` before the app starts.
The controller waits for the guardian's recovery and probes the actual
process-creation path before `AB.Process.start/2` admits work. When nested
jobs work and Windows lacks the required process creation attributes, the
controller selects the per-job backend for that session.

The controller and the helper use private inherited pipes for versioned
control frames with a generation and an increasing request sequence. The
helper shares the emitted bindings across up to 32 PowerShell runspaces.
Each runspace opens two mutually authenticated loopback data channels
and creates a Job Object before using `CreateProcessW` with an explicit
job list and stdio handle list. Each target inherits its own stdio handles.
Closing an armed job handle reaps its contained tree.

The guardian verifies a helper's PID, creation time and kernel witness
while holding its process handle. A stale or wedged generation is fenced
before new work is admitted. The helper exits on control EOF, six seconds
without control traffic, or loss of its native guardian. The guardian
watches helper progress and terminates a pinned helper after eight seconds
without progress. A controller failure or native helper loss can end all
jobs in that generation. During normal cancellation, the controller sends
a job-specific signal independently of the data sockets. If the runspace
stalls during cancellation, the helper can terminate that job after six
seconds.

Warm leases record the format, generation, job ID and helper identity.
The helper checks the intent before creating the target. It records
`.child` and flushes `.done` before disarming containment. Reaping a
single lease asks the live controller to cancel the named job. If the
native receipt is missing, recovery retains the intent while its helper
is live. Once the generation is fenced, recovery uses its archived helper
identity to reconcile outstanding leases. Ambiguous records remain on
disk for inspection. The guardian still reads the original lease format.

Windows timings under `[:ab, :process]` include `:launcher` for warm
readiness and dispatch queue depth, `:intent`, `:handshake`,
`:target_created`, `:native_cleanup` and `:cleanup` for ledger cleanup.
The target creation event includes the Windows process creation time in
Unix-epoch nanoseconds. Duration measurements use monotonic time.

Run the native checks in a regular Windows shell. From the repository
root, run `mix check`. From `apps/ab_process`, run the warm fault suite
and the benchmark.

```powershell
mix test test/warm_launcher_test.exs
$env:AB_PROCESS_TEST_BACKEND = 'warm'
mix test test/runner_test.exs
Remove-Item Env:AB_PROCESS_TEST_BACKEND
mix test test/warm_bench_test.exs --include bench --trace
```

The benchmark reports cold readiness separately and measures 100
sequential and 100 concurrent launches per backend with concurrency
eight. It prints p50 and p95 for target creation, terminal delivery
and the measured stages. Also record the `ab_workspace` suite wall
time in both modes on the same host. From `apps/ab_workspace`, run:

```powershell
Measure-Command { mix test }
$env:MIX_ENV = 'test'
Measure-Command {
    mix run --no-start -e 'Application.put_env(:ab_process, :windows_backend, :warm); Mix.Task.run("test")'
}
Remove-Item Env:MIX_ENV
```

Run `mix check` on macOS and Linux to cover the Unix path.

## Supported limits

- **Unix PID-reuse races.** Pure-shell helpers cannot use `pidfd` for atomic
  identity verification and signaling, so a narrow check-to-signal PID-reuse
  window remains on Unix.
- **Escaped or reparented descendants.** Descendants that leave the tracked
  process group or job tree and lose their parent before cleanup starts are out
  of scope for automatic cleanup.
- **Windows nested Job Objects.** If the host already runs inside a Job Object
  that forbids nested jobs, helper startup fails with `JOB_FAILED` (reported as
  `:job_object_unavailable` at guardian boot or `:job_object_failed` per worker)
  with no fallback.
- **Oversized lease shards during recovery (issue #50).** The guardian recovery
  scan reads a whole shard directory before applying its cursor. A shard with an
  extreme number of retained leases can exceed the scan heap cap and stall
  recovery of later shards.
- **Stalled task supervisor during admission (issue #50).** While
  `AB.Process.Tasks` is stalled, `AB.Process.Admissions` cannot act on existing
  starter deadlines until the task supervisor resumes. Callers still time out on
  their own deadlines, and unacknowledged workers expire without launching.
- **Caller killed before sending an admission request.** A kill between the
  slot increment and the request send can strand one slot until Admissions
  restarts. Once the request is sent, Admissions releases its slot on dequeue
  even if the caller timed out or died.

## Bounds and observability

A job has a monotonic run deadline, a 5-second admission deadline, a 14-second
setup deadline, an 8-second cleanup window and a 15-second terminal event
retention period. Admissions caps queued start requests at 64. Each guardian
boot attempt has an 18-second deadline. Failed attempts retry with backoff from
100 milliseconds to 4 seconds. Post-boot
guardian `REAP` and `SWEEP` commands have a 10-second inactivity
deadline; a stalled native guardian emits `outcome: :command_timeout`
and stops so the supervisor starts a replacement. Concurrent in-flight
reaps are capped at 32, duplicate reap waiters at 8 per lease (32 total)
with expired callers pruned, and pending current-session reap retries at
128; queue overflow returns `{:error, :reap_queue_full}` and emits
`outcome: :reap_queue_overflow` rather than dropping retries silently.
Periodic guardian sweeps also run a bounded, cursor-based scan of the
current session directory for leases whose owning worker is no longer
alive under the guardian's direct process monitor, so rejected or
hard-killed leases still recover through the same verified reap path
once transient faults clear (even if a `Registry` partition restarts).
The largest launch frame is 256 KiB. Initial stdin uses the remaining run deadline.
Incremental writes are capped at 1 MiB and share a 2-second deadline for
sending bytes and receiving confirmation from the helper. For nonempty
writes, `:ok` confirms the target's stdin pipe accepted every byte. If the
pipe closes, writes return `:stdin_closed` and callers can still read
output and the exit status. Output is pulled one TCP packet at a time and
bounded by the cumulative byte cap, the line cap and the worker heap limit.

Telemetry events under `[:ab, :process]` include `:start`, `:register`,
`:stop`, `:guardian`, `:receipt` and `:cleanup_pending`. Stop events report
duration, bytes, mailbox length and an exit status or a stable error tag.
Guardian and job logs
carry rung and component metadata.

Tests cover worker and guardian crashes (W1), abrupt node death and
boot reaping (W2), ledger write failures (W5), deadlines (W7), admission
and worker churn (W8), input validation and stream floods (W9), and
Windows, macOS and Linux process and path behavior (W11). Network
providers and upgrade migration live in later rungs.
