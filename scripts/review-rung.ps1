#Requires -Version 7
# Integrator tool: run a read-only cross-family review of a rung's worktree.
#   ./scripts/review-rung.ps1 -Rung 2 -Name process -Engine neon
#   ./scripts/review-rung.ps1 -Rung 3 -Name data -Engine codex -Context "<extra notes>"
# Reviewers never edit files. The review lands in .worktrees/_logs/<slug>-review-<engine>-<stamp>.md
param(
    [Parameter(Mandatory)][int]$Rung,
    [Parameter(Mandatory)][string]$Name,
    [Parameter(Mandatory)][ValidateSet('neon', 'codex')][string]$Engine,
    [string]$Context = '',
    [string]$AgyModel = 'gemini-4-neon-medium',
    [ValidateSet('low', 'medium', 'high', 'xhigh')][string]$Effort = 'medium',
    [string]$Slug,
    [ValidateSet(1, 2)][int]$Round = 1,
    [string]$PriorReview,
    [string]$Checks = 'The integrator has not yet run the native checks on this candidate; it will run them before merging.'
)
$ErrorActionPreference = 'Stop'

$root = Split-Path $PSScriptRoot -Parent
$slug = if ($Slug) { $Slug } else { '{0:D2}-{1}' -f $Rung, $Name }
$tree = Join-Path $root ".worktrees/$slug"
$logs = Join-Path $root ".worktrees/_logs"
if (-not (Test-Path $tree)) { throw "no worktree for $slug" }
New-Item -ItemType Directory -Force $logs | Out-Null

$env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User')

# Reviewers may be unable to run shell commands, so hand them the changed files directly.
$changed = git -C $tree status --porcelain --untracked-files=all |
    ForEach-Object { ($_.Substring(3) -split ' -> ')[-1].Trim('"') } |
    ForEach-Object { "- " + (Join-Path $tree $_) }
$tools = if ($Engine -eq 'neon') {
    'You cannot run shell commands in this session (they are denied). Use only file reading and search tools.'
} else {
    'You may run read-only commands (git, mix) but must not change anything.'
}

# Round 2 confirms the previous findings and checks only the changed code for regressions.
# Neon cannot read outside the worktree, so the prior review is copied into it (tmp/ is gitignored).
$priorNote = ''
if ($Round -eq 2) {
    if (-not $PriorReview -or -not (Test-Path $PriorReview)) { throw "-Round 2 needs -PriorReview <file>" }
    $priorCopy = Join-Path $tree 'tmp/prior-review.md'
    New-Item -ItemType Directory -Force (Split-Path $priorCopy) | Out-Null
    Copy-Item $PriorReview $priorCopy -Force
    $priorNote = @"
This is a confirming review (round 2 of at most 2). The previous review is $priorCopy. Do not start a fresh audit. For each previous Blocker and Should-fix, say Fixed, Not fixed or Partly fixed, with file:line evidence. Then check only the code changed since that review for new defects that the fixes introduced. Do not report new findings in code that was not changed unless they are Blockers under the rubric below.
"@
}

$subject = if ($Slug) { "the job '$slug' of agent_builder (code from rung $Rung)" } else { "rung $Rung of agent_builder (GitHub issue #$($Rung + 1))" }
$prompt = @"
You are the cross-family reviewer for $subject. The work is in the git worktree $tree and is uncommitted. Review every one of these new or changed files:
$($changed -join "`n")

$tools

You are a reviewer only. Do not edit, create or delete any file. Do not commit.
$priorNote
Review against, in this order:
1. AGENTS.md (hard constraints, layout, quality bar).
2. docs/principles/beam-robustness.md (B1-B17, W1-W11 and its review checklist). It is binding.
3. docs/plan/ladder.md, rung ${Rung}: its scope and Done-when. Flag anything missing.
4. Correctness: bugs, races, resource leaks, unbounded growth, missing timeouts, unsafe input handling, cross-OS problems (Windows, macOS, Linux), tests that pass without testing the claim.

Severity rubric. Use it strictly.
- Blocker: a breach of an AGENTS.md hard constraint; a missing Done-when item; a realistic bug from a single fault or ordinary use (crash, data loss, leaked process or file, security hole, wrong result on one of the three OSes); or a test that does not prove what it claims.
- Should-fix: a real defect that needs two or more independent rare faults at once, a limit of a third-party library or of pure shell scripts, missing hardening, or a robustness gap with a safe failure mode. These never block a merge; they go to a follow-up issue or a documented limit.
- Nit: anything else worth saying.
Prefer fixes that remove code or narrow scope. If a fix would need a new coordinator, lock protocol or recovery state, say so and suggest documenting the limit instead.

$Checks Do not report style nits that the formatter or compiler would catch.
$Context

Write your findings as a markdown list grouped under the headings Blocker, Should-fix and Nit. For each finding give file:line, what is wrong, and a concrete failure scenario (inputs or conditions and the wrong result). Only report findings you have verified by reading the code. If a heading has nothing, write "None". End with a one-line verdict: "Ready to merge" or "Not ready: N blockers".
"@

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$log = Join-Path $logs "$slug-review-$Engine-$stamp"

$code = 0
Push-Location $tree
try {
    if ($Engine -eq 'codex') {
        $prompt | codex exec -m gpt-6.2-sol -c "model_reasoning_effort=`"$Effort`"" -s read-only -C $tree --json -o "$log.md" - > "$log.jsonl" 2> "$log.err"
        $code = $LASTEXITCODE
    } else {
        agy -p $prompt --model $AgyModel --mode plan --output-format stream-json > "$log.jsonl" 2> "$log.err"
        $code = $LASTEXITCODE
        $line = (Get-Content "$log.jsonl" | Select-String '"event":"result"' | Select-Object -Last 1).Line
        if ($line) { Set-Content "$log.md" ($line | ConvertFrom-Json).result.response }
    }
} finally {
    Pop-Location
}
Write-Host "review finished: $slug ($Engine), exit $code, review: $log.md"
exit $code
