# Native agent engine

```text
mix ab.agent run --worktree PATH --task TEXT [--provider failover|openai_compatible|anthropic|mock] [--model ID]
mix ab.agent resume RUN_ID
mix ab.agent status RUN_ID
```

The CLI prints the run ID and progress as the model and tools advance. In an
interactive terminal, Ctrl+C requests cancellation and waits for the result.
On Windows, include `+Bc` in `ERL_AFLAGS` before launching Mix so OTP sends
Ctrl+C to the terminal reader.

The CLI defaults to `failover` for live runs. It tries Numes first and CrowLLM
second. Set `NUMES_API_KEY` and `NUMES_MODEL` for Numes and `CROWLLM_API_KEY`
and `CROWLLM_MODEL` for CrowLLM. At startup, a target with a missing setting is
skipped with a warning that names the variable. At least one target must be
configured. A resumed run keeps its selected models and reads the keys from
the current shell.
A known gateway rejection can advance the chain. An unknown outcome goes on
operator hold. Progress reports the gateway, HTTP status when available, and
error type for a rejection that allows failover. It also names the gateway for
each successful turn. Status shows the last successful gateway.

The first configured target can use up to 60 seconds. Each later target
defaults to 20 seconds. Every attempt is also capped by the time left in the
turn and the run. Set per-target limits in milliseconds in deployment
configuration, for example `config :ab_agent, target_timeouts: %{numes: 30_000, crowllm: 8_000}`.
The embedded API accepts the same map as `:target_timeouts` in `:provider_options`.

Use `--provider mock` for a one-turn local response. The `openai_compatible`
preset selects Numes alone. The `anthropic` preset uses `ANTHROPIC_API_KEY`
and `ANTHROPIC_MODEL`. Use `--model` to override the model for a single
provider. Failover takes the model for each gateway from its environment
variable. `NUMES_ENDPOINT` and `CROWLLM_ENDPOINT` accept complete chat URL
overrides. An empty override uses the preset URL.

## Live example in PowerShell

From the umbrella root, run a small file task against an existing worktree.
This example assumes your SecretManagement vault contains the two keys and
loads them only into the current PowerShell window for the run.

```powershell
$worktree = Read-Host 'Worktree path'
$previousErlFlags = $env:ERL_AFLAGS
try {
    $env:NUMES_API_KEY = Get-Secret NUMES_API_KEY -AsPlainText
    $env:CROWLLM_API_KEY = Get-Secret CROWLLM_API_KEY -AsPlainText
    $env:NUMES_MODEL = 'deepseek/deepseek-v4.1-flash:free'
    $env:CROWLLM_MODEL = 'deepseek-v4-flash-0731:free'
    if ($IsWindows) {
        $env:ERL_AFLAGS = ("$previousErlFlags +Bc").Trim()
    }

    mix ab.agent run --worktree $worktree --provider failover --task 'Create greeting.txt with the text Hello from the agent.'
    Get-Content -LiteralPath (Join-Path $worktree 'greeting.txt')
} finally {
    Remove-Item Env:NUMES_API_KEY, Env:NUMES_MODEL, Env:CROWLLM_API_KEY, Env:CROWLLM_MODEL -ErrorAction SilentlyContinue
    $env:ERL_AFLAGS = $previousErlFlags
}
```

## Run storage

Set `AB_AGENT_HOME` to an owner-controlled local directory outside the worktree.
It defaults to `~/.agent_builder/agent`. Use the same directory for all three
commands. One BEAM node should manage that journal directory at a time.
A crash of an individual agent restarts it automatically. After a node restart,
use `resume` to reopen a run. Unresolved effects go on operator hold through
the journal. Resuming an existing hold displays it without dispatching work.
The CLI follows up to three automatic agent process restarts. If a replacement
does not register within one second or the restart limit is reached, the CLI
exits with an error. Cancellation between effects returns `:cancelled`. If an in-flight
effect has an unknown outcome, cancellation preserves the hold and returns
`:unknown`.

## Embedding

`AB.Agent.start/1` accepts `:worktree`, `:task`, and optional `:root`, `:provider`
and `:model`. It returns the run ID and the initial process, which can change
during recovery. Use the run ID with `status/2`, `resume/2` and `cancel/1`.
The embedded API defaults to `:mock`.
Invalid options and unreadable repository context return a synchronous
`{:error, reason}` before a run log is created.
Pass `:notify` with a PID to receive `{:ab_agent_result, run_id, result}`.
The optional `:on_event` callback runs in the step task and receives classified
provider and tool progress. Keep it short so the provider can apply
back-pressure. After a model outcome is synced, the callback receives
`{:model_finished, target}`. The target is a gateway name string when the
provider identifies it. For in-process tests, `:adapter` and `:provider_options` select
a provider behaviour implementation and its options. Supply these runtime
options again on a fresh resume.

The engine loads optional `AGENTS.md` and the relative paths in
`:instruction_files` and `:skill_files` as untrusted context. Each configured
list accepts up to eight paths, and each file must be UTF-8 and at most
16 KiB. Tool calls can read, write, or list entries in the worktree. File reads
and writes are capped at 1500 bytes. Directory listing is non-recursive.
The filesystem checks reject link components and Git administrative paths.
Use a private worktree without external concurrent path changes.

Tune `:max_turns`, `:max_tokens`, `:max_cost_nano_usd`, `:wall_ms` and
`:context_tokens` at start. Provider calls, including compaction, count as
turns. Tokens and cost are charged from provider usage when available. The
engine estimates token usage from serialized size when a response omits
usage. A configured cost budget requires priced usage. Provider accounting
arrives after each call, so those caps stop further work once observed usage
reaches them. The agent and tool dispatcher share a monotonic deadline while
the agent is running. Recovery uses the persisted expiry.

The active agent keeps a checkpoint for each completed model call and tool
result. Older complete exchanges can be summarized in one journaled call
while retaining the most recent exchange and all outstanding tool calls.
Checkpoints live in the blob store. The journal holds their hashes and the
outcomes of external effects. Large transcripts and journal files stay in
the local run directory.
