#Requires -Version 7
# Integrator tool: create a worktree for a rung and start a builder in it.
#   ./scripts/build-rung.ps1 -Rung 3 -Name data -Engine neon
#   ./scripts/build-rung.ps1 -Rung 1 -Name platform -Engine codex
#   ./scripts/build-rung.ps1 -Rung 3 -Name data -Engine neon -Continue "<follow-up message>"
#   ./scripts/build-rung.ps1 -Rung 5 -Name observe -Engine codex -Task "<fix round for a fresh session>"
# Builders never commit, push or merge; the integrator reviews and commits.
param(
    [Parameter(Mandatory)][int]$Rung,
    [Parameter(Mandatory)][string]$Name,
    [Parameter(Mandatory)][ValidateSet('neon', 'codex')][string]$Engine,
    [string]$Continue,
    [string]$Task,
    [string]$AgyModel = 'gemini-4-neon-medium',
    [ValidateSet('low', 'medium', 'high', 'xhigh')][string]$Effort = 'medium',
    [string]$Slug,
    [string]$Branch
)
$ErrorActionPreference = 'Stop'

$root = Split-Path $PSScriptRoot -Parent
# -Slug and -Branch run a non-rung job (for example a CI fix) in its own worktree.
$slug = if ($Slug) { $Slug } else { '{0:D2}-{1}' -f $Rung, $Name }
$branch = if ($Branch) { $Branch } else { "rung/$slug" }
$tree = Join-Path $root ".worktrees/$slug"
$logs = Join-Path $root ".worktrees/_logs"
New-Item -ItemType Directory -Force $logs | Out-Null

if (-not (Test-Path $tree)) {
    git -C $root worktree add $tree -b $branch main
    if ($LASTEXITCODE) { throw "git worktree add failed for $branch" }
}

# Builders need the BEAM on PATH.
$env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User')

$canRun = if ($Engine -eq 'codex') {
    'You can run commands in this worktree. Run `mix check` from the worktree root and iterate until it passes. You have no network: if you need a new Hex dependency, add it to mix.exs, explain why in your report, and stop; the integrator will fetch it.'
} else {
    'You cannot run shell commands in this session. Do not attempt any (not git, mix, ls, echo or anything else, not even a probe to test permissions): one denied command ends your session with nothing done. Never call run_command, send_command_input, invoke_subagent, define_subagent or ask_permission. Use only view_file, list_dir, find_by_name, grep_search, replace_file_content, multi_replace_file_content and write_to_file. Use only file read, search and edit tools. Write code and tests carefully: follow `mix format` style exactly (98-column lines, standard Elixir formatting), compile mentally, and keep tests deterministic. The integrator runs `mix check` and will send you the output to fix.'
}

$step4 = if ($Task) { $Task } else { "Implement rung $Rung completely in its own umbrella app under apps/, as AGENTS.md describes. Include thorough tests, especially failure cases and cross-platform cases (Windows, macOS, Linux)." }

# Headless agy ends its turn when a shell command is denied, so every Neon message must say so.
if ($Continue -and $Engine -eq 'neon') { $Continue = "$Continue`n`n$canRun" }

$who = if ($Slug) { "the builder for the job '$slug' of agent_builder (it touches code from rung $Rung)" } else { "the builder for rung $Rung of agent_builder (GitHub issue #$($Rung + 1))" }
$prompt = @"
You are $who, working in the git worktree $tree on branch $branch.

1. Read AGENTS.md first and follow it strictly. It overrides your defaults.
2. Read docs/plan/ladder.md (rung ${Rung}: its Needs, scope and Done-when), docs/plan/parallel.md and docs/decisions/.
3. Read the existing code under apps/ to match conventions (look at apps/ab_policy).
4. $step4
5. $canRun
6. Do not commit, push, merge, or change git config. Leave your changes in the worktree.
7. This is a single non-interactive session: nobody will answer questions and nothing runs after your turn ends. Do all work yourself; do not invoke or wait for subagents. Do not end your turn until the full implementation and its tests are written.
8. Finish with the Report section that AGENTS.md requires.
"@

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$log = Join-Path $logs "$slug-$Engine-$stamp"

$code = 0
Push-Location $tree
try {
    if ($Engine -eq 'codex') {
        $threadFile = Join-Path $logs "$slug.codex-thread"
        if ($Continue) {
            $thread = (Get-Content $threadFile -Raw).Trim()
            '' | codex exec resume $thread -c 'model="gpt-6.2-sol"' -c "model_reasoning_effort=`"$Effort`"" -c 'sandbox_mode="workspace-write"' --json -o "$log.report.md" $Continue > "$log.jsonl" 2> "$log.err"
            $code = $LASTEXITCODE
        } else {
            $prompt | codex exec -m gpt-6.2-sol -c "model_reasoning_effort=`"$Effort`"" -s workspace-write -C $tree --json -o "$log.report.md" - > "$log.jsonl" 2> "$log.err"
            $code = $LASTEXITCODE
            $started = Get-Content "$log.jsonl" -TotalCount 5 | Select-String '"thread.started"' | Select-Object -First 1
            if ($started) { Set-Content $threadFile ($started.Line | ConvertFrom-Json).thread_id }
        }
    } else {
        $convFile = Join-Path $logs "$slug.neon-conversation"
        if ($Continue) {
            $conv = Get-Content $convFile -Raw
            agy -p $Continue --conversation $conv.Trim() --model $AgyModel --mode accept-edits --output-format stream-json > "$log.jsonl" 2> "$log.err"
            $code = $LASTEXITCODE
        } else {
            agy -p $prompt --model $AgyModel --mode accept-edits --output-format stream-json > "$log.jsonl" 2> "$log.err"
            $code = $LASTEXITCODE
        }
        $line = (Get-Content "$log.jsonl" | Select-String '"event":"result"' | Select-Object -Last 1).Line
        $result = if ($line) { $line | ConvertFrom-Json } else { $null }
        if ($result) {
            Set-Content $convFile $result.result.conversation_id
            Set-Content "$log.report.md" $result.result.response
        }
    }
} finally {
    Pop-Location
}
Write-Host "builder finished: $slug ($Engine), exit $code, report: $log.report.md"
exit $code
