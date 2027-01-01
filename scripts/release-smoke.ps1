# Release smoke test: build a fresh OTP release, start it, verify apps + task + drain over RPC, stop and uninstall cleanly.
# Works on Windows, macOS and Linux with PowerShell 7.
#   ./scripts/release-smoke.ps1 [-Release ab_agent|ab_factory|ab_console] [-Path <new dir>] [-TimeoutSeconds 60]
# -Path must not exist yet: the script creates it and removes only what it created.
param(
    [ValidateSet('ab_agent', 'ab_factory', 'ab_console')]
    [string]$Release = 'ab_agent',
    [string]$Path = (Join-Path ([IO.Path]::GetTempPath()) "ab-$Release-$([guid]::NewGuid().ToString('N'))"),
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

$prevMixEnv = $env:MIX_ENV
$env:MIX_ENV = 'prod'
# A unique node name and cookie per run, so parallel runs never meet.
$env:RELEASE_NODE = "ab_smoke_${Release}_$([guid]::NewGuid().ToString('N').Substring(0, 10))"
$env:RELEASE_COOKIE = [guid]::NewGuid().ToString('N')

$created = $false
$proc = $null
try {
    mix release $Release --overwrite --path $Path
    if ($LASTEXITCODE -ne 0) { throw "mix release $Release failed with exit code $LASTEXITCODE" }
    $created = $true

    $bin = Join-Path $Path ($IsWindows ? "bin/$Release.bat" : "bin/$Release")
    if (-not (Test-Path $bin)) { throw "release launcher not found: $bin" }

    if ($IsWindows) {
        $proc = Start-Process -FilePath $bin -ArgumentList 'start' -PassThru -WindowStyle Hidden
    } else {
        $r = Invoke-Bounded $bin @('daemon') 30
        if ($r.Code -ne 0) { throw "release daemon failed: $($r.Output)" }
    }

    $budget = [TimeSpan]::FromSeconds($TimeoutSeconds)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $line = $null
    $ready = $false
    while ($sw.Elapsed -lt $budget) {
        $remaining = [Math]::Max(1, [int][Math]::Ceiling(($budget - $sw.Elapsed).TotalSeconds))
        $r = Invoke-Bounded $bin @('rpc', "AB.Release.Smoke.verify(:$Release)") ([Math]::Min(15, $remaining))
        if ($r.Code -eq 0 -and $r.Output -match 'ab_release ok[^\r\n]*') {
            $line = $Matches[0]
            if ($line -match 'started=true') {
                $ready = $true
                break
            }
        }
        if ($proc -and $proc.HasExited) { throw "release exited early with code $($proc.ExitCode)" }
        Start-Sleep -Milliseconds 500
    }
    if (-not $line) { throw "release $Release did not answer within $TimeoutSeconds s" }
    Write-Host $line
    if (-not $ready) { throw "release $Release is running but core verification failed: $line" }
} finally {
    if ($created) {
        $bin = Join-Path $Path ($IsWindows ? "bin/$Release.bat" : "bin/$Release")
        Invoke-Bounded $bin @('stop') 20 | Out-Null
        # Confirm the node is gone: RPC must stop answering.
        $stopBudget = [TimeSpan]::FromSeconds(20)
        $stopSw = [System.Diagnostics.Stopwatch]::StartNew()
        $stopped = $false
        while ($stopSw.Elapsed -lt $stopBudget) {
            $stopRemaining = [Math]::Max(1, [int][Math]::Ceiling(($stopBudget - $stopSw.Elapsed).TotalSeconds))
            if ((Invoke-Bounded $bin @('rpc', ':ok') ([Math]::Min(5, $stopRemaining))).Code -ne 0) { $stopped = $true; break }
            Start-Sleep -Milliseconds 500
        }
        if ($proc -and -not $proc.HasExited -and -not $proc.WaitForExit(10000)) { Stop-Process -Id $proc.Id -Force }
        Remove-Item -Recurse -Force $Path -ErrorAction SilentlyContinue
        if (-not $stopped) { throw "release $Release did not stop within 20 s" }
    }
    if ($null -eq $prevMixEnv) { Remove-Item Env:MIX_ENV -ErrorAction SilentlyContinue } else { $env:MIX_ENV = $prevMixEnv }
}
Write-Host "release smoke test passed ($Release)"
