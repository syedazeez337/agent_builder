# Release smoke test: build a fresh release, start it, confirm the app is running, stop it.
# Works on Windows, macOS and Linux with PowerShell 7.
#   ./scripts/release-smoke.ps1 [-Path <new dir>] [-TimeoutSeconds 60]
# -Path must not exist yet: the script creates it and removes only what it created.
param(
    [string]$Path = (Join-Path ([IO.Path]::GetTempPath()) "agent_builder-release-$([guid]::NewGuid().ToString('N'))"),
    [int]$TimeoutSeconds = 60
)
$ErrorActionPreference = 'Stop'

if (Test-Path $Path) { throw "refusing to use existing path: $Path (pass a path that does not exist)" }

# Runs a native command with a hard timeout. Returns @{ Code; Output }.
function Invoke-Bounded([string]$file, [string[]]$arguments, [int]$seconds) {
    $psi = [System.Diagnostics.ProcessStartInfo]::new($file)
    foreach ($a in $arguments) { $psi.ArgumentList.Add($a) }
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $p = [System.Diagnostics.Process]::Start($psi)
    $out = $p.StandardOutput.ReadToEndAsync()
    $err = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit($seconds * 1000)) {
        $p.Kill($true)
        return @{ Code = -1; Output = "timed out after $seconds s" }
    }
    $p.WaitForExit()
    @{ Code = $p.ExitCode; Output = ($out.Result + $err.Result) }
}

$env:MIX_ENV = 'prod'
# A unique node name and cookie per run, so parallel runs never meet.
$env:RELEASE_NODE = "ab_smoke_$([guid]::NewGuid().ToString('N').Substring(0, 12))"
$env:RELEASE_COOKIE = [guid]::NewGuid().ToString('N')

$created = $false
$proc = $null
try {
    mix release --overwrite --path $Path
    if ($LASTEXITCODE -ne 0) { throw "mix release failed with exit code $LASTEXITCODE" }
    $created = $true

    $bin = Join-Path $Path ($IsWindows ? 'bin/agent_builder.bat' : 'bin/agent_builder')
    if (-not (Test-Path $bin)) { throw "release launcher not found: $bin" }

    if ($IsWindows) {
        $proc = Start-Process -FilePath $bin -ArgumentList 'start' -PassThru -WindowStyle Hidden
    } else {
        $r = Invoke-Bounded $bin @('daemon') 30
        if ($r.Code -ne 0) { throw "release daemon failed: $($r.Output)" }
    }

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $line = $null
    while (-not $line -and (Get-Date) -lt $deadline) {
        $remaining = [Math]::Max(1, [int]($deadline - (Get-Date)).TotalSeconds)
        $r = Invoke-Bounded $bin @('rpc', 'AB.Policy.smoke()') ([Math]::Min(15, $remaining))
        if ($r.Code -eq 0 -and $r.Output -match 'agent_builder ok[^\r\n]*') { $line = $Matches[0]; break }
        if ($proc -and $proc.HasExited) { throw "release exited early with code $($proc.ExitCode)" }
        Start-Sleep -Milliseconds 500
    }
    if (-not $line) { throw "release did not answer within $TimeoutSeconds s" }
    Write-Host $line
    if ($line -notmatch 'started=true') { throw 'release is running but ab_policy is not started' }
} finally {
    if ($created) {
        $bin = Join-Path $Path ($IsWindows ? 'bin/agent_builder.bat' : 'bin/agent_builder')
        Invoke-Bounded $bin @('stop') 20 | Out-Null
        # Confirm the node is gone: RPC must stop answering.
        $stopDeadline = (Get-Date).AddSeconds(20)
        $stopped = $false
        while ((Get-Date) -lt $stopDeadline) {
            if ((Invoke-Bounded $bin @('rpc', ':ok') 5).Code -ne 0) { $stopped = $true; break }
            Start-Sleep -Milliseconds 500
        }
        if ($proc -and -not $proc.HasExited -and -not $proc.WaitForExit(10000)) { Stop-Process -Id $proc.Id -Force }
        Remove-Item -Recurse -Force $Path -ErrorAction SilentlyContinue
        if (-not $stopped) { throw 'release did not stop within 20 s' }
    }
}
Write-Host 'release smoke test passed'
