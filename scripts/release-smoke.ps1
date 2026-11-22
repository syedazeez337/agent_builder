# Release smoke test: build a fresh release, start it, confirm the app is running, stop it.
# Works on Windows, macOS and Linux with PowerShell 7.
#   ./scripts/release-smoke.ps1 [-Path <dir>] [-TimeoutSeconds 60]
param(
    [string]$Path = (Join-Path ([IO.Path]::GetTempPath()) "agent_builder-release-$PID"),
    [int]$TimeoutSeconds = 60
)
$ErrorActionPreference = 'Stop'

function Invoke-Checked([string]$what, [scriptblock]$block) {
    $output = & $block 2>&1
    if ($LASTEXITCODE -ne 0) { $output | Write-Host; throw "$what failed with exit code $LASTEXITCODE" }
    $output
}

$env:MIX_ENV = 'prod'
# A unique node name and cookie per run, so parallel runs never meet.
$env:RELEASE_NODE = "ab_smoke_$PID"
$env:RELEASE_COOKIE = [guid]::NewGuid().ToString('N')

if (Test-Path $Path) { Remove-Item -Recurse -Force $Path }
Invoke-Checked 'mix release' { mix release --overwrite --path $Path } | Out-Null

$bin = Join-Path $Path ($IsWindows ? 'bin/agent_builder.bat' : 'bin/agent_builder')
if (-not (Test-Path $bin)) { throw "release launcher not found: $bin" }

$proc = $null
try {
    if ($IsWindows) {
        $proc = Start-Process -FilePath $bin -ArgumentList 'start' -PassThru -WindowStyle Hidden
    } else {
        Invoke-Checked 'release daemon' { & $bin daemon } | Out-Null
    }

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $line = $null
    while ((Get-Date) -lt $deadline) {
        $out = & $bin rpc 'AB.Policy.smoke()' 2>&1
        if ($LASTEXITCODE -eq 0 -and ($out -match 'agent_builder ok')) { $line = ($out | Select-String 'agent_builder ok').Line; break }
        if ($proc -and $proc.HasExited) { throw "release exited early with code $($proc.ExitCode)" }
        Start-Sleep -Milliseconds 500
    }
    if (-not $line) { throw "release did not answer within $TimeoutSeconds s" }
    Write-Host $line
    if ($line -notmatch 'started=true') { throw 'release is running but ab_policy is not started' }
} finally {
    & $bin stop 2>&1 | Out-Null
    if ($proc -and -not $proc.HasExited) {
        if (-not $proc.WaitForExit(20000)) { Stop-Process -Id $proc.Id -Force }
    }
    Remove-Item -Recurse -Force $Path -ErrorAction SilentlyContinue
}
Write-Host 'release smoke test passed'
