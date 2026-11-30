param([string]$Helper)

. $Helper

function Assert-Check($condition, [string]$description) {
    if (!$condition) { throw $description }
}

try {
function Get-Process {
    param([int]$Id, $ErrorAction)
    $script:lookups++
    throw [ComponentModel.Win32Exception]::new(5)
}

$script:lookups = 0
$record = @('2345', '12345', 'unrelated process')
Assert-Check ((Test-Identity @('4294967295', '123', 'exited')) -eq $false) 'PID overflow'
Assert-Check ((Test-Identity $record) -eq $false) 'an old record without a witness is stale'
Assert-Check ($script:lookups -eq 0) 'a stale owner must not inspect a reused PID'

$witness = [Threading.EventWaitHandle]::new($true, [Threading.EventResetMode]::ManualReset, (Get-WitnessName $record))
try {
    Assert-Check ($null -eq (Test-Identity $record)) 'an inaccessible live identity stays unresolved'
} finally {
    $witness.Dispose()
}

function Get-Process {
    param([int]$Id, $ErrorAction)
    $proc = [pscustomobject]@{ Id = $Id; checks = 0; Disposed = $false; Exited = $false; HandleOpened = $false }
    $proc | Add-Member ScriptProperty Handle {
        $this.HandleOpened = $true
        return [IntPtr](40 + $this.Id)
    }
    $proc | Add-Member ScriptProperty HasExited {
        if ($script:childMode) { return $this.Exited }
        $this.checks++
        return $this.checks -gt 1
    }
    $proc | Add-Member ScriptProperty StartTime {
        if ($script:childMode) {
            if ($script:mockStartTimes.ContainsKey($this.Id)) {
                return $script:mockStartTimes[$this.Id]
            }
            if ($null -ne $script:mockChildStartTime) {
                return $script:mockChildStartTime
            }
            return [DateTime]::UtcNow.AddSeconds(-1)
        }
        throw [InvalidOperationException]::new()
    }
    $proc | Add-Member ScriptMethod Kill {
        $script:handleKills++
        if ($script:childExitsAfterHandleKill) {
            $this.Exited = $true
        }
    }
    $proc | Add-Member ScriptMethod WaitForExit {
        param($Timeout)
        if ($this.Exited) { return $true }
        if ($script:childExitsAfterKill) {
            $this.Exited = $true
            return $true
        }
        return $false
    }
    $proc | Add-Member ScriptMethod Dispose { $this.Disposed = $true }
    $script:lastChildProc = $proc
    $script:childProcs[$Id] = $proc
    return $proc
}

$script:childMode = $false
$script:mockChildStartTime = $null
$script:mockStartTimes = @{}
$script:childProcs = @{}
$script:childrenByParent = @{}
$script:identityByPid = @{}
$script:missingPids = [Collections.Generic.HashSet[int]]::new()
$script:killedPids = @()
$script:handleKills = 0
$script:childExitsAfterHandleKill = $false
Assert-Check ((Get-ProcessState 2345 '12345') -eq 'gone') 'process exited while reading start time'

$script:childMode = $true
function Get-ProcessState { return 'gone' }
function Stop-Tree {
    param([int]$ProcessId, [int]$timeoutMs = 3000)
    $script:attempts++
    $script:killedPids += $ProcessId
    $proc = $script:childProcs[$ProcessId]
    $script:handleHeldDuringKill = ($null -ne $proc -and $proc.HandleOpened -and !$proc.Disposed)
    $script:lastKillTimeout = $timeoutMs
    return $false
}
function Get-CimInstance {
    param($ClassName, $Filter, $OperationTimeoutSec)
    if ($Filter -match '^ParentProcessId = (\d+)$') {
        $ppid = [int]$Matches[1]
        if ($script:childrenByParent.ContainsKey($ppid)) {
            return @($script:childrenByParent[$ppid])
        }
        return @()
    }
    if ($Filter -match '^ProcessId = (\d+)$') {
        $pidNum = [int]$Matches[1]
        if ($script:missingPids.Contains($pidNum)) {
            return $null
        }
        if ($script:identityByPid.ContainsKey($pidNum)) {
            return $script:identityByPid[$pidNum]
        }
        return $null
    }
    if ($script:failLookup) { throw [ComponentModel.Win32Exception]::new(5) }
    return $null
}

$tParent = [DateTime]::UtcNow.AddSeconds(-2)
$tChild = [DateTime]::UtcNow.AddSeconds(-1)
$tGrandchild = $tChild.AddMilliseconds(100)
$parent = [pscustomobject]@{ Id = 11; StartTime = $tParent; Handle = [IntPtr]11 }
$childRow = [pscustomobject]@{ ProcessId = 12; ParentProcessId = 11; CreationDate = $tChild; CommandLine = 'child' }
$grandchildRow = [pscustomobject]@{ ProcessId = 13; ParentProcessId = 12; CreationDate = $tGrandchild; CommandLine = 'grandchild' }

$script:childrenByParent = @{ 11 = @($childRow) }
$script:identityByPid = @{ 12 = $childRow }
$script:mockStartTimes = @{ 12 = $tChild }
$script:attempts = 0
$script:killedPids = @()
$script:failLookup = $false
$script:childExitsAfterKill = $true
$script:handleHeldDuringKill = $false
Assert-Check (Stop-RemainingChildren $parent) 'vanished child after failed taskkill'
Assert-Check ($script:attempts -eq 1) 'the simulated race must attempt taskkill'
Assert-Check ($script:handleHeldDuringKill -and $script:childProcs[12].Disposed) 'process handle stays pinned across taskkill and is disposed after'
Assert-Check ($script:lastKillTimeout -gt 0 -and $script:lastKillTimeout -le 3000) 'taskkill timeout stays within sweep budget'
$script:attempts = 0
$script:killedPids = @()
$script:childExitsAfterKill = $false
Assert-Check (!(Stop-RemainingChildren $parent)) 'surviving child must keep cleanup pending'

# Blocker 3: a missing follow-up CIM row must never kill a replacement PID born 500 ms
# later and must return false instead of certifying clean.
$script:missingPids.Clear()
[void]$script:missingPids.Add(12)
$script:mockStartTimes = @{ 12 = $tChild.AddMilliseconds(500) }
$script:attempts = 0
$script:killedPids = @()
$script:handleKills = 0
$script:childExitsAfterHandleKill = $true
Assert-Check (!(Stop-RemainingChildren $parent)) 'missing follow-up CIM row keeps cleanup pending'
Assert-Check ($script:handleKills -eq 0 -and $script:attempts -eq 0) 'missing follow-up CIM row must never kill an unverified 500ms replacement PID'

# Blocker 3b: follow-up CIM row must verify ParentProcessId ancestry, not only timestamp and command.
$script:missingPids.Clear()
$script:identityByPid = @{
    12 = [pscustomobject]@{ ProcessId = 12; ParentProcessId = 999; CreationDate = $tChild; CommandLine = 'child' }
}
$script:attempts = 0
$script:handleKills = 0
Assert-Check (Stop-RemainingChildren $parent) 'mismatched ParentProcessId skips unrelated replacement'
Assert-Check ($script:attempts -eq 0 -and $script:handleKills -eq 0) 'mismatched ParentProcessId must not be killed'

# Blocker 2: verified child cleanup recursively walks and kills deeper descendants
# while the child handle stays pinned, and fails closed if a deeper descendant cannot be verified.
$script:childrenByParent = @{ 11 = @($childRow); 12 = @($grandchildRow) }
$script:identityByPid = @{ 12 = $childRow; 13 = $grandchildRow }
$script:mockStartTimes = @{ 12 = $tChild; 13 = $tGrandchild }
$script:attempts = 0
$script:killedPids = @()
$script:handleKills = 0
$script:childExitsAfterKill = $true
Assert-Check (Stop-RemainingChildren $parent) 'verified child and grandchild are both walked and killed'
Assert-Check ($script:attempts -eq 2 -and ($script:killedPids -join ',') -eq '12,13') 'Stop-RemainingChildren kills child then recurses to grandchild'

[void]$script:missingPids.Add(13)
$script:attempts = 0
$script:killedPids = @()
$script:handleKills = 0
Assert-Check (!(Stop-RemainingChildren $parent)) 'unverified live grandchild keeps cleanup pending'
Assert-Check ($script:attempts -eq 1 -and $script:handleKills -eq 0) 'unverified live grandchild is not killed via handle fallback'
$script:missingPids.Clear()
$script:childrenByParent = @{}
$script:identityByPid = @{}

$script:attempts = 0
$unpinned = [pscustomobject]@{ Id = 11; StartTime = [DateTime]::UtcNow.AddSeconds(-2) }
Assert-Check (!(Stop-RemainingChildren $unpinned)) 'unpinned parent must refuse child sweep'
Assert-Check ($script:attempts -eq 0) 'unpinned parent must not invoke taskkill'

$zeroHandle = [pscustomobject]@{ Id = 11; StartTime = [DateTime]::UtcNow.AddSeconds(-2); Handle = [IntPtr]::Zero }
Assert-Check (!(Stop-RemainingChildren $zeroHandle)) 'zero-handle parent must refuse child sweep'
Assert-Check ($script:attempts -eq 0) 'zero-handle parent must not invoke taskkill'

$owned = [pscustomobject]@{ Id = 13; StartTime = [DateTime]::UtcNow.AddSeconds(-2); HasExited = $false; Handle = [IntPtr]13 }
$owned | Add-Member ScriptMethod WaitForExit {
    param($Timeout)
    $this.HasExited = $true
    return $true
}
$script:attempts = 0
$script:child = $null
$script:failLookup = $false
Assert-Check (Stop-OwnedChild $owned) 'wait for owned process exit after a failed taskkill'
Assert-Check ($script:attempts -eq 1 -and $owned.HasExited) 'verify the original process after taskkill'

$control = [Threading.Tasks.TaskCompletionSource[int]]::new()
$input = [Threading.Tasks.TaskCompletionSource[int]]::new()
$pending = [Threading.Tasks.TaskCompletionSource[int]]::new()
$done = [Threading.Tasks.TaskCompletionSource[int]]::new()
$done.SetResult(1)
Assert-Check ((Wait-Pump $control.Task $input.Task $done.Task @($pending.Task)) -eq 2) 'a ready write wakes the pump'
Assert-Check ((Wait-Pump $control.Task $null $pending.Task @($done.Task)) -eq -1) 'a queued read cannot spin while a write owns the buffer'
Assert-Check ((Wait-Pump $control.Task $null $null @($done.Task)) -eq 1) 'a ready read wakes the pump'

Assert-Check (!(Test-PendingAck $null)) 'null pump has no pending ack'
Assert-Check (!(Test-PendingAck @{ Phase = 'header'; Remaining = 0 })) 'idle header read has no pending ack'
Assert-Check (!(Test-PendingAck @{ Phase = 'payload'; Remaining = 0 })) 'payload read has no pending ack'
Assert-Check (!(Test-PendingAck @{ Phase = 'write'; Remaining = 4 })) 'partial frame write has no pending ack'
Assert-Check (Test-PendingAck @{ Phase = 'write'; Remaining = 0 }) 'final chunk write has a pending ack'
Assert-Check (Test-PendingAck @{ Phase = 'ack'; Remaining = 0 }) 'in-flight WRITTEN ack must be awaited'

$listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
$listener.Start()
$sender = [Net.Sockets.TcpClient]::new()
$receiver = $null
try {
    $accept = $listener.AcceptTcpClientAsync()
    Assert-Check ($sender.ConnectAsync('127.0.0.1', $listener.LocalEndpoint.Port).Wait(2000)) 'test frame sender'
    Assert-Check ($accept.Wait(2000)) 'test frame receiver'
    $receiver = $accept.Result
    $receiver.ReceiveTimeout = 40
    $sender.GetStream().WriteByte(120)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $errorMessage = ''
    try { [void](Read-Field ($receiver.GetStream()) $control.Task $clock 150) }
    catch { $errorMessage = $_.Exception.Message }
    Assert-Check ($errorMessage -eq 'Launch frame deadline or cancellation' -and
        $clock.ElapsedMilliseconds -lt 2000) 'a partial frame ends at its deadline'

    $control.SetResult(0)
    $errorMessage = ''
    try { [void](Read-Field ($receiver.GetStream()) $control.Task ([Diagnostics.Stopwatch]::StartNew())) }
    catch { $errorMessage = $_.Exception.Message }
    Assert-Check ($errorMessage -eq 'Launch frame deadline or cancellation') 'a stopped launch aborts frame reads'
} finally {
    if ($receiver) { $receiver.Dispose() }
    $sender.Dispose()
    $listener.Stop()
}

$session = Join-Path ([IO.Path]::GetTempPath()) ('ab-reaper-test-' + [Guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($session)
try {
    $script:lease = Join-Path $session ('r-' + [Guid]::NewGuid().ToString('N'))
    [IO.File]::WriteAllLines($script:lease, @('2345', '12345', 'worker'), $utf8)
    function Stop-VerifiedLease {
        Record-Cleanup $script:lease 'clean'
        return $false
    }
    [void](Reap-Session $session)
    Assert-Check (![IO.Directory]::Exists($session)) 'receipt proves cleanup when the wrapper exits during taskkill'

    [void][IO.Directory]::CreateDirectory($session)
    [IO.File]::WriteAllLines($script:lease, @('2345', '12345', 'worker'), $utf8)
    [IO.File]::WriteAllText($script:lease + '.done', 'cle', $utf8)
    $script:verified = 0
    function Stop-VerifiedLease { $script:verified++; return $false }
    [void](Reap-Session $session)
    Assert-Check ($script:verified -eq 1) 'incomplete proof must go through identity verification'
    Assert-Check ([IO.File]::Exists($script:lease)) 'incomplete proof cannot clear a lease'
} finally {
    if ([IO.File]::Exists($script:lease)) { [IO.File]::Delete($script:lease) }
    if ([IO.File]::Exists($script:lease + '.done')) { [IO.File]::Delete($script:lease + '.done') }
    if ([IO.Directory]::Exists($session)) { [IO.Directory]::Delete($session) }
}

# Restore real cmdlets and helper implementations before testing native job objects,
# file-locking resilience, gone-child refusal and per-session lease cursors.
Remove-Item Function:\Get-Process -ErrorAction SilentlyContinue
Remove-Item Function:\Get-ProcessState -ErrorAction SilentlyContinue
Remove-Item Function:\Stop-Tree -ErrorAction SilentlyContinue
Remove-Item Function:\Get-CimInstance -ErrorAction SilentlyContinue
Remove-Item Function:\Stop-VerifiedLease -ErrorAction SilentlyContinue
. $Helper

$liveDir = Join-Path ([IO.Path]::GetTempPath()) ('ab-live-checks-' + [Guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($liveDir)
try {
    function Send-LaunchFrame($stream, [string]$fileName, [string[]]$arguments, [string[]]$envEntries = @(), [string]$cwd = '', [string]$envMode = 'inherit') {
        $ms = [IO.MemoryStream]::new()
        try {
            $fields = @($fileName, [string]$arguments.Count) + @($arguments) + @([string]$envEntries.Count) + @($envEntries) + @($cwd, $envMode)
            foreach ($field in $fields) {
                $bytes = $utf8.GetBytes([string]$field)
                if ($bytes.Length -gt 0) { $ms.Write($bytes, 0, $bytes.Length) }
                $ms.WriteByte(0)
            }
            $wire = $ms.ToArray()
            $stream.Write($wire, 0, $wire.Length)
            $stream.Flush()
        } finally {
            $ms.Dispose()
        }
    }

    function Read-LineBounded($reader, [int]$timeoutMs = 10000, [string]$label = 'helper') {
        $task = $reader.ReadLineAsync()
        Assert-Check ($task.Wait($timeoutMs)) "timed out reading line from $label"
        return $task.Result
    }

    function Start-WorkerFixture([string]$wrapperScript, [string]$jobId, [string]$leasePath, [string]$targetExe, [string[]]$targetArgs, [string[]]$envEntries = @(), [string]$cwd = '', [string]$envMode = 'inherit') {
        $psExeLocal = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $token = 'd' * 32
        $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
        $listener.Start()
        $portNum = $listener.LocalEndpoint.Port
        $psi = [Diagnostics.ProcessStartInfo]::new(
            $psExeLocal,
            "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$wrapperScript`" `"$Helper`" `"$jobId`""
        )
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardInput = $true
        $psi.RedirectStandardOutput = $true
        $psi.EnvironmentVariables['AB_PROCESS_PORT'] = "$portNum"
        $psi.EnvironmentVariables['AB_PROCESS_TOKEN'] = $token
        $psi.EnvironmentVariables['AB_PROCESS_LEASE'] = $leasePath
        # Prevent .NET Framework from flushing a UTF-8 BOM onto the helper's
        # stdin control pipe during Process.Start, which would trigger early cancellation.
        if ([Console]::InputEncoding.GetPreamble().Length -gt 0) {
            [Console]::InputEncoding = [Text.UnicodeEncoding]::new($false, $false)
        }
        $workerProc = [Diagnostics.Process]::Start($psi)
        $inClient = $null
        $outClient = $null
        try {
            $a1 = $listener.AcceptTcpClientAsync()
            Assert-Check ($a1.Wait(10000)) 'worker fixture input connect'
            $inClient = $a1.Result
            $inClient.NoDelay = $true
            $inClient.ReceiveTimeout = 5000
            $inClient.SendTimeout = 5000
            $inReader = [IO.StreamReader]::new($inClient.GetStream(), $utf8, $false, 1024, $true)
            $gotTok = Read-LineBounded $inReader 5000 'worker input token'
            Assert-Check ($gotTok -ceq $token) 'worker fixture input token'
            $pidLine = Read-LineBounded $inReader 5000 'worker pid'
            $startLine = Read-LineBounded $inReader 5000 'worker start time'
            $cmdLine = Read-LineBounded $inReader 5000 'worker command line'
            $inReader.Dispose()

            $a2 = $listener.AcceptTcpClientAsync()
            Assert-Check ($a2.Wait(10000)) 'worker fixture output connect'
            $outClient = $a2.Result
            $outClient.NoDelay = $true
            $outClient.ReceiveTimeout = 5000
            $outClient.SendTimeout = 5000
            $outReader = [IO.StreamReader]::new($outClient.GetStream(), $utf8, $false, 1024, $true)
            $gotTok2 = Read-LineBounded $outReader 5000 'worker output token'
            Assert-Check ($gotTok2 -ceq $token) 'worker fixture output token'
            $outReader.Dispose()

            [IO.File]::WriteAllLines($leasePath, @($pidLine, $startLine, $cmdLine), $utf8)
            Send-LaunchFrame ($inClient.GetStream()) $targetExe $targetArgs $envEntries $cwd $envMode
            return @{
                Proc = $workerProc
                Listener = $listener
                InClient = $inClient
                OutClient = $outClient
            }
        } catch {
            if ($outClient) { $outClient.Dispose() }
            if ($inClient) { $inClient.Dispose() }
            $listener.Stop()
            try { if (!$workerProc.HasExited) { $workerProc.Kill() } } catch {}
            $workerProc.Dispose()
            throw
        }
    }

    function Kill-SinglePid([int]$targetPid) {
        $killInfo = [Diagnostics.ProcessStartInfo]::new($taskkill, "/F /PID $targetPid")
        $killInfo.UseShellExecute = $false
        $killInfo.CreateNoWindow = $true
        $killer = [Diagnostics.Process]::Start($killInfo)
        try {
            Assert-Check ($killer.WaitForExit(5000)) 'taskkill completed'
        } finally {
            $killer.Dispose()
        }
    }

    # Gone child PID without job-backed dead-helper proof must stay pending with 0 CIM calls.
    $goneChild = Join-Path $liveDir 'r-gone.child'
    [IO.File]::WriteAllLines($goneChild, @('99999999', '12345', ('sha256:' + ('0' * 64)), 'job'), $utf8)
    $script:cimCalls = 0
    function Get-CimInstance { $script:cimCalls++; return @() }
    Assert-Check (!(Stop-VerifiedChildRecord $goneChild 4000)) 'gone child PID must stay pending by default'
    Assert-Check ($script:cimCalls -eq 0) 'gone child PID must not issue a CIM sweep'
    Remove-Item Function:\Get-CimInstance -ErrorAction SilentlyContinue

    # Blocker 5: Stop-VerifiedChildRecord verifies full command line before calling taskkill.
    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $livePsi = [Diagnostics.ProcessStartInfo]::new(
        $psExe,
        '-NoLogo -NoProfile -NonInteractive -Command "Start-Sleep -Seconds 60"'
    )
    $livePsi.UseShellExecute = $false
    $livePsi.CreateNoWindow = $true
    $liveTarget = [Diagnostics.Process]::Start($livePsi)
    try {
        [void]$liveTarget.Handle
        $liveTicks = $liveTarget.StartTime.ToUniversalTime().Ticks.ToString()
        $mismatchChild = Join-Path $liveDir 'r-mismatch.child'
        [IO.File]::WriteAllLines(
            $mismatchChild,
            @("$($liveTarget.Id)", $liveTicks, ('sha256:' + ('0' * 64)), 'job'),
            $utf8
        )
        Assert-Check (!(Stop-VerifiedChildRecord $mismatchChild 4000 $true)) 'mismatched command hash must not kill live target'
        Assert-Check (!$liveTarget.HasExited) 'live target must survive mismatched command hash'

        $legacyChild = Join-Path $liveDir 'r-legacy.child'
        [IO.File]::WriteAllLines($legacyChild, @("$($liveTarget.Id)", $liveTicks, $livePsi.FileName), $utf8)
        Assert-Check (!(Stop-VerifiedChildRecord $legacyChild 4000 $true)) 'filename-only sidecar must not kill live target'
        Assert-Check (!$liveTarget.HasExited) 'live target must survive filename-only sidecar'

        $verifiedLease = Join-Path $liveDir ('r-' + ('b' * 32))
        Write-ChildRecord $verifiedLease $liveTarget $livePsi.FileName $livePsi.Arguments
        Assert-Check (Stop-VerifiedChildRecord ($verifiedLease + '.child') 4000 $true) 'verified command-line sidecar kills live target'
        Assert-Check ($liveTarget.WaitForExit(5000)) 'verified live target exited'
    } finally {
        try { if (!$liveTarget.HasExited) { $liveTarget.Kill() } } catch {}
        $liveTarget.Dispose()
    }

    # Write-ChildRecord throws rather than swallowing publication failures.
    $badLease = Join-Path $liveDir ('r-' + [Guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($badLease + '.child')
    $writeThrew = $false
    $selfProc = [Diagnostics.Process]::GetCurrentProcess()
    try {
        try {
            Write-ChildRecord $badLease $selfProc 'fixture.exe' ''
        } catch {
            $writeThrew = $true
        }
    } finally {
        $selfProc.Dispose()
    }
    Assert-Check $writeThrew 'Write-ChildRecord must throw when .child publication fails'

    # Should-fix 1a: Start-Worker itself puts target and grandchild into KILL_ON_JOB_CLOSE
    # before .child publication, so killing ONLY the helper kills the grandchild.
    $preChildScript = Join-Path $liveDir 'worker_before_child.ps1'
    $preChildBody = @'
param([string]$HelperPath, [string]$JobId)
$ErrorActionPreference = 'Stop'
. $HelperPath
$Id = $JobId
$identity = @(New-Identity)
function Write-ChildRecord([string]$lease, $child, [string]$fileName, [AllowEmptyString()][string]$arguments = '') {
    [Console]::Write("BEFORE_CHILD`n")
    [Console]::Out.Flush()
    Start-Sleep -Seconds 60
}
$witness = [Threading.EventWaitHandle]::new($true, [Threading.EventResetMode]::ManualReset, (Get-WitnessName $identity))
$exitCode = 0
try {
    Start-Worker
} catch {
    [Console]::Error.WriteLine($_)
    [Console]::Error.Flush()
    $exitCode = 1
} finally {
    $witness.Dispose()
}
[Environment]::Exit($exitCode)
'@
    [IO.File]::WriteAllText($preChildScript, $preChildBody, $utf8)
    $gcSpawnScript = Join-Path $liveDir 'spawn_gc_stay.ps1'
    $gcSpawnBody = @'
param([string]$PsExe, [string]$PidFile)
$psi = [Diagnostics.ProcessStartInfo]::new($PsExe, '-NoLogo -NoProfile -NonInteractive -Command "Start-Sleep -Seconds 60"')
$psi.UseShellExecute = $false
$psi.CreateNoWindow = $true
$gc = [Diagnostics.Process]::Start($psi)
$tmp = $PidFile + '.tmp'
[IO.File]::WriteAllText($tmp, "$($gc.Id)")
[IO.File]::Move($tmp, $PidFile)
Start-Sleep -Seconds 60
'@
    [IO.File]::WriteAllText($gcSpawnScript, $gcSpawnBody, $utf8)
    $gcPidFile = Join-Path $liveDir 'prechild_gc.pid'
    $preLease = Join-Path $liveDir ('r-' + ('c' * 32))
    $fx = Start-WorkerFixture $preChildScript ('c' * 32) $preLease $psExe @(
        '-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
        '-File', $gcSpawnScript, $psExe, $gcPidFile
    )
    $gcProc = $null
    try {
        $markerLine = Read-LineBounded $fx.Proc.StandardOutput 10000 'worker_before_child stdout'
        Assert-Check ($markerLine -ceq 'BEFORE_CHILD') "Start-Worker reached Write-ChildRecord (got: $markerLine)"
        $sw = [Diagnostics.Stopwatch]::StartNew()
        while ($sw.ElapsedMilliseconds -lt 10000 -and ![IO.File]::Exists($gcPidFile)) {
            Start-Sleep -Milliseconds 50
        }
        Assert-Check ([IO.File]::Exists($gcPidFile)) 'target spawned grandchild'
        $gcPid = [int]([IO.File]::ReadAllText($gcPidFile).Trim())
        $gcProc = Get-Process -Id $gcPid -ErrorAction Stop
        $null = $gcProc.Handle
        Assert-Check (![IO.File]::Exists($preLease + '.child')) '.child not yet published'
        Assert-Check (!(Test-DeadPreChildLease @(Read-Record $preLease) $preLease)) 'live pre-child helper lease must not expire before helper dies'
        Kill-SinglePid $fx.Proc.Id
        Assert-Check ($fx.Proc.WaitForExit(5000)) 'pre-child helper exited'
        Assert-Check ($gcProc.WaitForExit(5000)) 'Start-Worker KILL_ON_JOB_CLOSE killed grandchild before .child publication'
        Assert-Check ([IO.File]::Exists($preLease) -and ![IO.File]::Exists($preLease + '.child') -and ![IO.File]::Exists($preLease + '.done')) 'pre-child crash left bare lease'
        Assert-Check (Reap-SingleLease $preLease ([Diagnostics.Stopwatch]::StartNew()) 4000) 'Reap-SingleLease expires bare pre-child lease after verified helper death'
        Assert-Check (![IO.File]::Exists($preLease)) 'expired bare pre-child lease removed'
    } finally {
        if ($gcProc) {
            try { if (!$gcProc.HasExited) { $gcProc.Kill() } } catch {}
            $gcProc.Dispose()
        }
        $fx.OutClient.Dispose()
        $fx.InClient.Dispose()
        $fx.Listener.Stop()
        try { if (!$fx.Proc.HasExited) { $fx.Proc.Kill() } } catch {}
        $fx.Proc.Dispose()
    }

    # Should-fix 1b: Start-Worker surfaces Enter-LaunchJob assignment failure cleanly.
    $jobFailScript = Join-Path $liveDir 'worker_job_fail.ps1'
    $jobFailBody = @'
param([string]$HelperPath, [string]$JobId)
$ErrorActionPreference = 'Stop'
. $HelperPath
$Id = $JobId
$identity = @(New-Identity)
function Enter-LaunchJob { throw 'AssignProcessToJobObject failed' }
$witness = [Threading.EventWaitHandle]::new($true, [Threading.EventResetMode]::ManualReset, (Get-WitnessName $identity))
$exitCode = 0
try {
    Start-Worker
} catch {
    [Console]::Error.WriteLine($_)
    [Console]::Error.Flush()
    $exitCode = 1
} finally {
    $witness.Dispose()
}
[Environment]::Exit($exitCode)
'@
    [IO.File]::WriteAllText($jobFailScript, $jobFailBody, $utf8)
    $neverSpawned = Join-Path $liveDir 'never_spawned.txt'
    $failLease = Join-Path $liveDir ('r-' + ('d' * 32))
    $fxFail = Start-WorkerFixture $jobFailScript ('d' * 32) $failLease $psExe @(
        '-NoLogo', '-NoProfile', '-NonInteractive', '-Command', "[IO.File]::WriteAllText('$neverSpawned', 'bad')"
    )
    try {
        $jobFailLine = Read-LineBounded $fxFail.Proc.StandardOutput 10000 'worker_job_fail stdout'
        Assert-Check ($jobFailLine -ceq 'JOB_FAILED') "Start-Worker reports JOB_FAILED when Enter-LaunchJob fails (got: $jobFailLine)"
        Assert-Check ($fxFail.Proc.WaitForExit(5000) -and $fxFail.Proc.ExitCode -eq 0) 'Start-Worker exits 0 after JOB_FAILED'
        Assert-Check (([IO.File]::ReadAllText($failLease + '.done', $utf8)) -ceq "not_launched`n") 'JOB_FAILED writes not_launched receipt'
        Assert-Check (![IO.File]::Exists($neverSpawned)) 'target never launches when Enter-LaunchJob fails'
    } finally {
        $fxFail.OutClient.Dispose()
        $fxFail.InClient.Dispose()
        $fxFail.Listener.Stop()
        try { if (!$fxFail.Proc.HasExited) { $fxFail.Proc.Kill() } } catch {}
        $fxFail.Proc.Dispose()
    }

    # Should-fix 1c: Start-Guardian surfaces Test-JobObjectSupport failure instead of READY.
    $guardFailScript = Join-Path $liveDir 'guardian_job_fail.ps1'
    $guardFailBody = @'
param([string]$HelperPath, [string]$JobId)
$ErrorActionPreference = 'Stop'
. $HelperPath
$Id = $JobId
$identity = @(New-Identity)
function Test-JobObjectSupport { return $false }
$witness = [Threading.EventWaitHandle]::new($true, [Threading.EventResetMode]::ManualReset, (Get-WitnessName $identity))
$exitCode = 0
try {
    Start-Guardian
} catch {
    [Console]::Error.WriteLine($_)
    [Console]::Error.Flush()
    $exitCode = 1
} finally {
    $witness.Dispose()
}
[Environment]::Exit($exitCode)
'@
    [IO.File]::WriteAllText($guardFailScript, $guardFailBody, $utf8)
    $guardRoot = Join-Path $liveDir 'guard-job-fail'
    [void][IO.Directory]::CreateDirectory($guardRoot)
    $guardId = '7' * 32
    $gPsi = [Diagnostics.ProcessStartInfo]::new(
        $psExe,
        "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$guardFailScript`" `"$Helper`" `"$guardId`""
    )
    $gPsi.UseShellExecute = $false
    $gPsi.CreateNoWindow = $true
    $gPsi.RedirectStandardOutput = $true
    $gPsi.EnvironmentVariables['AB_PROCESS_ROOT'] = $guardRoot
    $gProc = [Diagnostics.Process]::Start($gPsi)
    try {
        $gLine = Read-LineBounded $gProc.StandardOutput 10000 'guardian_job_fail stdout'
        Assert-Check ($gLine -ceq 'UNAVAILABLE job_object') "Start-Guardian reports UNAVAILABLE job_object instead of READY (got: $gLine)"
        Assert-Check ($gProc.WaitForExit(5000)) 'Start-Guardian exits after job probe failure'
        Assert-Check (![IO.Directory]::Exists((Join-Path $guardRoot "s-$guardId"))) 'Start-Guardian removes its session dir on failure'
    } finally {
        try { if (!$gProc.HasExited) { $gProc.Kill() } } catch {}
        $gProc.Dispose()
    }

    # Blocker 1: Interrupted cleanup (target exited, helper killed before descendant sweep or .done)
    # terminates surviving grandchild via KILL_ON_JOB_CLOSE and boot recovery removes owner/r-<id>/.child.
    $icRoot = Join-Path $liveDir 'interrupted-cleanup'
    $icSession = Join-Path $icRoot ('s-' + ('e' * 32))
    [void][IO.Directory]::CreateDirectory($icSession)
    [IO.File]::WriteAllLines((Join-Path $icSession 'owner'), @('99999999', '12345', 'dead-guardian'), $utf8)
    $icJobId = 'f' * 32
    $icLease = Join-Path $icSession "r-$icJobId"
    $icWrapper = Join-Path $liveDir 'worker_mid_cleanup.ps1'
    $icWrapperBody = @'
param([string]$HelperPath, [string]$JobId)
$ErrorActionPreference = 'Stop'
. $HelperPath
$Id = $JobId
$identity = @(New-Identity)
function Stop-RemainingChildren($parent, [int]$budgetMs = 4000) {
    [Console]::Write("IN_CLEANUP`n")
    [Console]::Out.Flush()
    Start-Sleep -Seconds 60
    return $false
}
$witness = [Threading.EventWaitHandle]::new($true, [Threading.EventResetMode]::ManualReset, (Get-WitnessName $identity))
$exitCode = 0
try {
    Start-Worker
} catch {
    [Console]::Error.WriteLine($_)
    [Console]::Error.Flush()
    $exitCode = 1
} finally {
    $witness.Dispose()
}
[Environment]::Exit($exitCode)
'@
    [IO.File]::WriteAllText($icWrapper, $icWrapperBody, $utf8)
    $icTargetScript = Join-Path $liveDir 'spawn_gc_exit.ps1'
    $icTargetBody = @'
param([string]$PsExe, [string]$PidFile)
$psi = [Diagnostics.ProcessStartInfo]::new($PsExe, '-NoLogo -NoProfile -NonInteractive -Command "Start-Sleep -Seconds 60"')
$psi.UseShellExecute = $false
$psi.CreateNoWindow = $true
$gc = [Diagnostics.Process]::Start($psi)
$tmp = $PidFile + '.tmp'
[IO.File]::WriteAllText($tmp, "$($gc.Id)")
[IO.File]::Move($tmp, $PidFile)
exit 0
'@
    [IO.File]::WriteAllText($icTargetScript, $icTargetBody, $utf8)
    $icGcPidFile = Join-Path $liveDir 'ic_gc.pid'
    $fxIc = Start-WorkerFixture $icWrapper $icJobId $icLease $psExe @(
        '-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
        '-File', $icTargetScript, $psExe, $icGcPidFile
    )
    $icGcProc = $null
    try {
        $seenCleanup = $false
        for ($n = 0; $n -lt 5; $n++) {
            $ln = Read-LineBounded $fxIc.Proc.StandardOutput 10000 'worker_mid_cleanup stdout'
            Assert-Check ($null -ne $ln) 'worker_mid_cleanup exited before reaching Stop-RemainingChildren'
            if ($ln -ceq 'IN_CLEANUP') {
                $seenCleanup = $true
                break
            }
        }
        Assert-Check $seenCleanup 'Start-Worker reached Stop-RemainingChildren after target exited'
        Assert-Check ([IO.File]::Exists($icLease) -and [IO.File]::Exists($icLease + '.child')) 'lease and .child exist mid-cleanup'
        Assert-Check (![IO.File]::Exists($icLease + '.done')) '.done not yet written mid-cleanup'
        Assert-Check ([IO.File]::Exists($icGcPidFile)) 'target recorded grandchild PID before exit'
        $icGcPid = [int]([IO.File]::ReadAllText($icGcPidFile).Trim())
        $icGcProc = Get-Process -Id $icGcPid -ErrorAction Stop
        $null = $icGcProc.Handle
        Assert-Check (!$icGcProc.HasExited) 'grandchild is still alive mid-cleanup before helper kill'

        Kill-SinglePid $fxIc.Proc.Id
        Assert-Check ($fxIc.Proc.WaitForExit(5000)) 'worker helper died'
        Assert-Check ($icGcProc.WaitForExit(5000)) 'KILL_ON_JOB_CLOSE killed surviving grandchild after helper died mid-cleanup'
    } finally {
        if ($icGcProc) {
            try { if (!$icGcProc.HasExited) { $icGcProc.Kill() } } catch {}
            $icGcProc.Dispose()
        }
        $fxIc.OutClient.Dispose()
        $fxIc.InClient.Dispose()
        $fxIc.Listener.Stop()
        try { if (!$fxIc.Proc.HasExited) { $fxIc.Proc.Kill() } } catch {}
        $fxIc.Proc.Dispose()
    }

    $script:sweepCursor = $null
    $script:leaseCursors = @{}
    $sweptIc = Sweep-DeadSessions $icRoot (Join-Path $icRoot ('s-' + ('9' * 32))) 5000
    Assert-Check $sweptIc 'boot recovery swept interrupted-cleanup session cleanly'
    Assert-Check (![IO.Directory]::Exists($icSession)) 'boot recovery removed owner, r-<id>, r-<id>.child and dead session dir'

    # Should-fix 2: Reap-SingleLease keeps pending if .child is held without delete sharing even when main lease is gone.
    $sidecarLease = Join-Path $liveDir ('r-' + ('a' * 32))
    [IO.File]::WriteAllLines($sidecarLease + '.child', @('99999999', '12345', ('sha256:' + ('0' * 64)), 'job'), $utf8)
    [IO.File]::WriteAllText($sidecarLease + '.done', "clean`n", $utf8)
    $sidecarLock = [IO.FileStream]::new(
        $sidecarLease + '.child', [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read
    )
    try {
        Assert-Check (!(Reap-SingleLease $sidecarLease ([Diagnostics.Stopwatch]::StartNew()) 4000)) 'locked .child without main lease must stay pending'
        Assert-Check ([IO.File]::Exists($sidecarLease + '.child') -and [IO.File]::Exists($sidecarLease + '.done')) 'sidecars remain while locked'
    } finally {
        $sidecarLock.Dispose()
    }
    Assert-Check (Reap-SingleLease $sidecarLease ([Diagnostics.Stopwatch]::StartNew()) 4000) 'unlocked sidecars reap cleanly'
    Assert-Check (![IO.File]::Exists($sidecarLease + '.child') -and ![IO.File]::Exists($sidecarLease + '.done')) 'sidecars removed after unlock'

    # Exclusively locked main lease returns false instead of throwing.
    $lockedLease = Join-Path $liveDir ('r-' + [Guid]::NewGuid().ToString('N'))
    [IO.File]::WriteAllLines($lockedLease, @('2345', '12345', 'worker'), $utf8)
    $lockStream = [IO.FileStream]::new(
        $lockedLease, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None
    )
    try {
        $reapOk = Reap-SingleLease $lockedLease ([Diagnostics.Stopwatch]::StartNew()) 4000
        Assert-Check (!$reapOk) 'exclusively locked lease returns false instead of throwing'
    } finally {
        $lockStream.Dispose()
    }
    [IO.File]::WriteAllText($lockedLease + '.done', "clean`n", $utf8)
    Assert-Check (Reap-SingleLease $lockedLease ([Diagnostics.Stopwatch]::StartNew()) 4000) 'unlocked lease reaps cleanly'
    Assert-Check (![IO.File]::Exists($lockedLease)) 'unlocked lease file removed'

    # Blockers 2 & 3 live check: when target exits leaving a child with a deeper
    # grandchild (independent stdio) and the follow-up ProcessId CIM identity query
    # returns nothing, Start-Worker must NOT write .done or disarm KILL_ON_JOB_CLOSE;
    # exiting 125 lets the armed Job Object kill both child and grandchild while
    # preserving the lease for recovery.
    $missWrapper = Join-Path $liveDir 'worker_missing_identity.ps1'
    $missWrapperBody = @'
param([string]$HelperPath, [string]$JobId)
$ErrorActionPreference = 'Stop'
. $HelperPath
$Id = $JobId
$identity = @(New-Identity)
function Get-CimInstance {
    param($ClassName, $Filter, $OperationTimeoutSec, $ErrorAction = 'Stop')
    if ($Filter -like 'ParentProcessId*') {
        return CimCmdlets\Get-CimInstance -ClassName $ClassName -Filter $Filter -OperationTimeoutSec $OperationTimeoutSec -ErrorAction $ErrorAction
    }
    return $null
}
$witness = [Threading.EventWaitHandle]::new($true, [Threading.EventResetMode]::ManualReset, (Get-WitnessName $identity))
$exitCode = 0
try {
    Start-Worker
} catch {
    [Console]::Error.WriteLine($_)
    [Console]::Error.Flush()
    $exitCode = 1
} finally {
    $witness.Dispose()
}
[Environment]::Exit($exitCode)
'@
    [IO.File]::WriteAllText($missWrapper, $missWrapperBody, $utf8)

    $missChildScript = Join-Path $liveDir 'spawn_gc_independent.ps1'
    $missChildBody = @'
param([string]$PsExe, [string]$GcPidFile)
$psi = [Diagnostics.ProcessStartInfo]::new($PsExe, '-NoLogo -NoProfile -NonInteractive -Command "Start-Sleep -Seconds 60"')
$psi.UseShellExecute = $false
$psi.CreateNoWindow = $true
$psi.RedirectStandardInput = $true
$psi.RedirectStandardOutput = $true
$psi.RedirectStandardError = $true
$gc = [Diagnostics.Process]::Start($psi)
$tmp = $GcPidFile + '.tmp'
[IO.File]::WriteAllText($tmp, "$($gc.Id)")
[IO.File]::Move($tmp, $GcPidFile)
Start-Sleep -Seconds 60
'@
    [IO.File]::WriteAllText($missChildScript, $missChildBody, $utf8)

    $missTargetScript = Join-Path $liveDir 'spawn_child_tree_exit.ps1'
    $missTargetBody = @'
param([string]$PsExe, [string]$ChildScript, [string]$ChildPidFile, [string]$GcPidFile, [string]$GoFile)
$psi = [Diagnostics.ProcessStartInfo]::new(
    $PsExe,
    "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$ChildScript`" `"$PsExe`" `"$GcPidFile`""
)
$psi.UseShellExecute = $false
$psi.CreateNoWindow = $true
$psi.RedirectStandardInput = $true
$psi.RedirectStandardOutput = $true
$psi.RedirectStandardError = $true
$ch = [Diagnostics.Process]::Start($psi)
$tmp = $ChildPidFile + '.tmp'
[IO.File]::WriteAllText($tmp, "$($ch.Id)")
[IO.File]::Move($tmp, $ChildPidFile)
$sw = [Diagnostics.Stopwatch]::StartNew()
while ($sw.ElapsedMilliseconds -lt 10000 -and (![IO.File]::Exists($GcPidFile) -or ![IO.File]::Exists($GoFile))) {
    Start-Sleep -Milliseconds 50
}
exit 0
'@
    [IO.File]::WriteAllText($missTargetScript, $missTargetBody, $utf8)

    $missChildPidFile = Join-Path $liveDir 'miss_child.pid'
    $missGcPidFile = Join-Path $liveDir 'miss_gc.pid'
    $missGoFile = Join-Path $liveDir 'miss_go.txt'
    $missJobId = '5' * 32
    $missShard = Join-Path $liveDir '55'
    [void][IO.Directory]::CreateDirectory($missShard)
    $missLease = Join-Path $missShard "r-$missJobId"
    $fxMiss = Start-WorkerFixture $missWrapper $missJobId $missLease $psExe @(
        '-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
        '-File', $missTargetScript, $psExe, $missChildScript, $missChildPidFile, $missGcPidFile, $missGoFile
    )
    $liveChildProc = $null
    $liveGcProc = $null
    try {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        while ($sw.ElapsedMilliseconds -lt 12000 -and (![IO.File]::Exists($missChildPidFile) -or ![IO.File]::Exists($missGcPidFile))) {
            Start-Sleep -Milliseconds 50
        }
        Assert-Check ([IO.File]::Exists($missChildPidFile) -and [IO.File]::Exists($missGcPidFile)) 'child and grandchild recorded PIDs'
        $liveChildPid = [int]([IO.File]::ReadAllText($missChildPidFile).Trim())
        $liveGcPid = [int]([IO.File]::ReadAllText($missGcPidFile).Trim())
        $liveChildProc = Get-Process -Id $liveChildPid -ErrorAction Stop
        $null = $liveChildProc.Handle
        $liveGcProc = Get-Process -Id $liveGcPid -ErrorAction Stop
        $null = $liveGcProc.Handle
        Assert-Check (!$liveChildProc.HasExited -and !$liveGcProc.HasExited) 'child and deeper grandchild are alive before target exit'
        [IO.File]::WriteAllText($missGoFile, 'go', $utf8)

        Assert-Check ($fxMiss.Proc.WaitForExit(15000)) 'worker exited when follow-up CIM identity row was missing'
        Assert-Check ($fxMiss.Proc.ExitCode -eq 125) "worker exited 125 instead of certifying clean (got: $($fxMiss.Proc.ExitCode))"
        Assert-Check (![IO.File]::Exists($missLease + '.done')) 'worker must not write .done when child identity is unverified'
        Assert-Check ([IO.File]::Exists($missLease) -and [IO.File]::Exists($missLease + '.child')) 'lease and .child remain for retry'
        Assert-Check ($liveChildProc.WaitForExit(5000)) 'armed Job Object killed child on exit 125'
        Assert-Check ($liveGcProc.WaitForExit(5000)) 'armed Job Object killed deeper grandchild on exit 125'
        Assert-Check (Reap-SingleLease $missLease ([Diagnostics.Stopwatch]::StartNew()) 4000) 'guardian reaps dead-helper sharded lease cleanly'
        Assert-Check (![IO.File]::Exists($missLease) -and ![IO.Directory]::Exists($missShard)) 'reap removed sharded lease and pruned empty shard dir'
    } finally {
        if ($liveGcProc) {
            try { if (!$liveGcProc.HasExited) { $liveGcProc.Kill() } } catch {}
            $liveGcProc.Dispose()
        }
        if ($liveChildProc) {
            try { if (!$liveChildProc.HasExited) { $liveChildProc.Kill() } } catch {}
            $liveChildProc.Dispose()
        }
        $fxMiss.OutClient.Dispose()
        $fxMiss.InClient.Dispose()
        $fxMiss.Listener.Stop()
        try { if (!$fxMiss.Proc.HasExited) { $fxMiss.Proc.Kill() } } catch {}
        $fxMiss.Proc.Dispose()
    }

    # Per-session lease cursor advances past budget-consuming leases.
    $cursorRoot = Join-Path $liveDir 'cursor-root'
    $deadSess = Join-Path $cursorRoot ('s-' + ('1' * 32))
    $liveSess = Join-Path $cursorRoot ('s-' + ('2' * 32))
    [void][IO.Directory]::CreateDirectory($deadSess)
    [void][IO.Directory]::CreateDirectory($liveSess)
    [IO.File]::WriteAllLines((Join-Path $deadSess 'owner'), @('99999999', '12345', 'dead'), $utf8)
    $id1 = ('0' * 31) + '1'
    $id2 = ('0' * 31) + '2'
    $id3 = ('0' * 31) + '3'
    [IO.File]::WriteAllLines((Join-Path $deadSess "r-$id1"), @('99999999', '12345', 'worker'), $utf8)
    [IO.File]::WriteAllLines((Join-Path $deadSess "r-$id2"), @('99999999', '12345', 'worker'), $utf8)
    [IO.File]::WriteAllLines((Join-Path $deadSess "r-$id3"), @('99999999', '12345', 'worker'), $utf8)
    [IO.File]::WriteAllText((Join-Path $deadSess "r-$id3.done"), "clean`n", $utf8)

    $script:sweepCursor = $null
    $script:leaseCursors = @{}
    function Stop-VerifiedLease {
        Start-Sleep -Milliseconds 60
        return $false
    }
    [void](Sweep-DeadSessions $cursorRoot $liveSess 40)
    Assert-Check ([IO.File]::Exists((Join-Path $deadSess "r-$id3"))) 'sweep 1 stops after lease 1'
    [void](Sweep-DeadSessions $cursorRoot $liveSess 40)
    Assert-Check ([IO.File]::Exists((Join-Path $deadSess "r-$id3"))) 'sweep 2 stops after lease 2'
    [void](Sweep-DeadSessions $cursorRoot $liveSess 40)
    Assert-Check (![IO.File]::Exists((Join-Path $deadSess "r-$id3"))) 'sweep 3 advances to and clears lease 3'

    # Working directory and clean environment checks.
    $prevSecret = [Environment]::GetEnvironmentVariable('AB_TEST_SECRET')
    $env:AB_TEST_SECRET = 'win-helper-secret'
    try {
        $cleanPsi = [Diagnostics.ProcessStartInfo]::new()
        Apply-TargetEnvironment $cleanPsi 'clean' @(, @('AB_OVERRIDE', 'kept'))
        Assert-Check (!$cleanPsi.Environment.ContainsKey('AB_TEST_SECRET')) 'clean mode strips AB_TEST_SECRET'
        Assert-Check ($cleanPsi.Environment['AB_OVERRIDE'] -ceq 'kept') 'clean mode keeps explicit override'
        Assert-Check ($cleanPsi.Environment.ContainsKey('PATH') -and $cleanPsi.Environment.ContainsKey('SYSTEMROOT')) 'clean mode keeps minimal Windows allow-list'

        $inheritPsi = [Diagnostics.ProcessStartInfo]::new()
        Apply-TargetEnvironment $inheritPsi 'inherit' @(, @('AB_OVERRIDE', 'kept'))
        Assert-Check ($inheritPsi.Environment['AB_TEST_SECRET'] -ceq 'win-helper-secret') 'inherit mode keeps AB_TEST_SECRET'
        Assert-Check ($inheritPsi.Environment['AB_OVERRIDE'] -ceq 'kept') 'inherit mode keeps explicit override'

        $cwdDir = Join-Path $liveDir 'target cwd dir'
        [void][IO.Directory]::CreateDirectory($cwdDir)
        $cleanWrapper = Join-Path $liveDir 'worker_cwd_env.ps1'
        $cleanWrapperBody = @'
param([string]$HelperPath, [string]$JobId)
$ErrorActionPreference = 'Stop'
. $HelperPath
$Id = $JobId
$identity = @(New-Identity)
$witness = [Threading.EventWaitHandle]::new($true, [Threading.EventResetMode]::ManualReset, (Get-WitnessName $identity))
$exitCode = 0
try {
    Start-Worker
} catch {
    [Console]::Error.WriteLine($_)
    [Console]::Error.Flush()
    $exitCode = 1
} finally {
    $witness.Dispose()
}
[Environment]::Exit($exitCode)
'@
        [IO.File]::WriteAllText($cleanWrapper, $cleanWrapperBody, $utf8)
        $gcScript = Join-Path $liveDir 'probe_grandchild.ps1'
        $gcBody = @'
[Console]::WriteLine('ok:' + $env:AB_TEST_SECRET)
'@
        [IO.File]::WriteAllText($gcScript, $gcBody, $utf8)
        $probeScript = Join-Path $liveDir 'probe_cwd_env.ps1'
        $probeBody = @'
param([string]$GcScript)
[Console]::WriteLine((Get-Location).Path)
[Console]::WriteLine('secret=' + $env:AB_TEST_SECRET)
[Console]::WriteLine('override=' + $env:AB_OVERRIDE)
[Console]::WriteLine('has_path=' + ([bool]$env:PATH))
$gcOut = & powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $GcScript
[Console]::WriteLine('grandchild=' + ($gcOut -join '').Trim())
'@
        [IO.File]::WriteAllText($probeScript, $probeBody, $utf8)
        $cwdLease = Join-Path $liveDir ('r-' + ('6' * 32))
        $fxCwd = Start-WorkerFixture $cleanWrapper ('6' * 32) $cwdLease $psExe @(
            '-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
            '-File', $probeScript, $gcScript
        ) @('AB_OVERRIDE=kept') $cwdDir 'clean'
        try {
            $inLine = Read-LineBounded $fxCwd.Proc.StandardOutput 10000 'worker_cwd_env INPUT'
            Assert-Check ($inLine -ceq 'INPUT') "expected INPUT from worker_cwd_env (got: $inLine)"
            try { $fxCwd.InClient.Client.Shutdown([Net.Sockets.SocketShutdown]::Send) } catch {}
            $outReader = [IO.StreamReader]::new($fxCwd.OutClient.GetStream(), $utf8, $false, 1024, $true)
            $readTask = $outReader.ReadToEndAsync()
            Assert-Check ($readTask.Wait(15000)) 'timed out reading worker_cwd_env output'
            $outReader.Dispose()
            $exitLine = Read-LineBounded $fxCwd.Proc.StandardOutput 10000 'worker_cwd_env EXIT'
            Assert-Check ($exitLine -ceq 'EXIT 0') "expected EXIT 0 from worker_cwd_env (got: $exitLine)"
            Assert-Check ($fxCwd.Proc.WaitForExit(5000)) 'worker_cwd_env exited'
            $lines = @($readTask.Result -split "`r?`n" | Where-Object { $_ -ne '' })
            Assert-Check ($lines.Count -eq 5) "expected 5 probe lines (got $($lines.Count): $($lines -join ' | '))"
            Assert-Check ($lines[0] -ieq $cwdDir) "expected cwd '$cwdDir' (got '$($lines[0])')"
            Assert-Check ($lines[1] -ceq 'secret=') "expected empty secret in clean mode (got '$($lines[1])')"
            Assert-Check ($lines[2] -ceq 'override=kept') "expected override=kept (got '$($lines[2])')"
            Assert-Check ($lines[3] -ceq 'has_path=True') "expected has_path=True (got '$($lines[3])')"
            Assert-Check ($lines[4] -ceq 'grandchild=ok:') "expected grandchild without secret (got '$($lines[4])')"
        } finally {
            $fxCwd.OutClient.Dispose()
            $fxCwd.InClient.Dispose()
            $fxCwd.Listener.Stop()
            try { if (!$fxCwd.Proc.HasExited) { $fxCwd.Proc.Kill() } } catch {}
            $fxCwd.Proc.Dispose()
        }
    } finally {
        if ($null -eq $prevSecret) {
            Remove-Item Env:AB_TEST_SECRET -ErrorAction SilentlyContinue
        } else {
            $env:AB_TEST_SECRET = $prevSecret
        }
    }
} finally {
    if ([IO.Directory]::Exists($liveDir)) { [IO.Directory]::Delete($liveDir, $true) }
}

[Console]::WriteLine('Windows helper identity, exit races and I/O waits passed.')
[Console]::Out.Flush()
# The parent Port keeps stdin open while waiting for our exit status.
[Environment]::Exit(0)
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    if ($_.InvocationInfo -and $_.InvocationInfo.PositionMessage) {
        [Console]::Error.WriteLine($_.InvocationInfo.PositionMessage)
    }
    [Console]::Error.Flush()
    [Environment]::Exit(1)
}
