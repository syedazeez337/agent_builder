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
5.1, .NET process streams and the system `taskkill.exe`. Launch arguments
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
command line and creation time. Unix verifies the creation time,
command line and process group before signaling the group. PID-based
verification and signaling are separate OS operations.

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
| Worker or BEAM killed while target is running | The helper kills the target process group. The node guardian can also reap verified groups. | The helper calls `taskkill /T /F` on the live target. The node guardian can also reap a verified live helper and its tree. |
| Guardian dies first | Existing jobs close their helper control pipes. The replacement checks the old leases. | Same. Recovery can also use the live helpers' Windows identity witnesses. |
| Crash while the helper waits for registration | The target has received no launch specification. | Same. |
| Original target exits before its descendants | Group members remain eligible for cleanup while the group leader is alive. | A CIM query can identify direct surviving children for a best-effort sweep. Hosts that deny CIM rely on cleanup while the target tree is still live. |
| Detached descendant | A target that changes process group or session can leave the job's group. | A descendant whose ancestry is broken by exited intermediates or a separate launcher can leave the tracked tree. |
| Recorded PID cannot be verified | Recovery holds the lease when a group could still exist. | Recovery holds the lease for inspection. |

The runner is for process lifecycle management. Callers responsible for
untrusted executables need OS-level containment. Kernel job objects or
equivalent containment would require additional platform facilities.

## Bounds and observability

A job has a monotonic run deadline, a 14-second setup deadline, an
8-second cleanup window and a 15-second terminal event retention period.
Each guardian boot attempt has an 18-second deadline. Failed attempts
retry with backoff from 100 milliseconds to 4 seconds. The largest
launch frame is 256 KiB. Initial stdin uses the remaining run deadline.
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
