# Integrator tool: run a read-only cross-family review of a rung's worktree.
#   ./scripts/review-rung.ps1 -Rung 2 -Name process -Engine neon
#   ./scripts/review-rung.ps1 -Rung 3 -Name data -Engine codex -Context "<extra notes>"
# Reviewers never edit files. The review lands in .worktrees/_logs/<slug>-review-<engine>-<stamp>.md
param(
    [Parameter(Mandatory)][int]$Rung,
    [Parameter(Mandatory)][string]$Name,
    [Parameter(Mandatory)][ValidateSet('neon', 'codex')][string]$Engine,
    [string]$Context = ''
)
$ErrorActionPreference = 'Stop'

$root = Split-Path $PSScriptRoot -Parent
$slug = '{0:D2}-{1}' -f $Rung, $Name
$tree = Join-Path $root ".worktrees/$slug"
$logs = Join-Path $root ".worktrees/_logs"
if (-not (Test-Path $tree)) { throw "no worktree for $slug" }

$env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User')

# Reviewers may be unable to run shell commands, so hand them the changed files directly.
$changed = git -C $tree status --porcelain --untracked-files=all |
    ForEach-Object { $_.Substring(3).Trim('"') } |
    ForEach-Object { "- " + (Join-Path $tree $_) }
$tools = if ($Engine -eq 'neon') {
    'You cannot run shell commands in this session (they are denied). Use only file reading and search tools.'
} else {
    'You may run read-only commands (git, mix) but must not change anything.'
}

$prompt = @"
You are the cross-family reviewer for rung $Rung of agent_builder (GitHub issue #$($Rung + 1)). The work is in the git worktree $tree and is uncommitted. Review every one of these new or changed files:
$($changed -join "`n")

$tools

You are a reviewer only. Do not edit, create or delete any file. Do not commit.

Review against, in this order:
1. AGENTS.md (hard constraints, layout, quality bar).
2. docs/principles/beam-robustness.md (B1-B17, W1-W11 and its review checklist). It is binding.
3. docs/plan/ladder.md, rung ${Rung}: its scope and Done-when. Flag anything missing.
4. Correctness: bugs, races, resource leaks, unbounded growth, missing timeouts, unsafe input handling, cross-OS problems (Windows, macOS, Linux), tests that pass without testing the claim.

The integrator already ran ``mix check`` (format, compile with warnings as errors, native audit, all tests) on Windows and it passed. Do not report style nits that the formatter or compiler would catch.
$Context

Write your findings as a markdown list grouped under the headings Blocker, Should-fix and Nit. For each finding give file:line, what is wrong, and a concrete failure scenario (inputs or conditions and the wrong result). Only report findings you have verified by reading the code. If a heading has nothing, write "None". End with a one-line verdict: "Ready to merge" or "Not ready: N blockers".
"@

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$log = Join-Path $logs "$slug-review-$Engine-$stamp"

$code = 0
Push-Location $tree
try {
    if ($Engine -eq 'codex') {
        codex exec -m gpt-6.2-sol -c 'model_reasoning_effort="high"' -s read-only -C $tree --json -o "$log.md" $prompt > "$log.jsonl" 2> "$log.err"
        $code = $LASTEXITCODE
    } else {
        agy -p $prompt --model gemini-4-neon-xhigh --mode plan --output-format stream-json > "$log.jsonl" 2> "$log.err"
        $code = $LASTEXITCODE
        $line = (Get-Content "$log.jsonl" | Select-String '"event":"result"' | Select-Object -Last 1).Line
        if ($line) { Set-Content "$log.md" ($line | ConvertFrom-Json).result.response }
    }
} finally {
    Pop-Location
}
Write-Host "review finished: $slug ($Engine), exit $code, review: $log.md"
exit $code
