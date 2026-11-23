param([string]$Helper)

. $Helper

function Assert-Check($condition, [string]$description) {
    if (!$condition) { throw $description }
}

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
    $proc = [pscustomobject]@{ checks = 0 }
    $proc | Add-Member ScriptProperty HasExited {
        $this.checks++
        return $this.checks -gt 1
    }
    $proc | Add-Member ScriptProperty StartTime { throw [InvalidOperationException]::new() }
    $proc | Add-Member ScriptMethod Dispose {}
    return $proc
}

Assert-Check ((Get-ProcessState 2345 '12345') -eq 'gone') 'process exited while reading start time'

function Get-ProcessState { return 'gone' }
function Stop-Tree {
    param([int]$ProcessId)
    $script:attempts++
    return $false
}
function Get-CimInstance {
    param($ClassName, $Filter, $OperationTimeoutSec)
    if ($Filter -like 'ParentProcessId*' -or $script:attempts -eq 0) {
        return $script:child
    }
    if ($script:failLookup) { throw [ComponentModel.Win32Exception]::new(5) }
}

$parent = [pscustomobject]@{ Id = 11; StartTime = [DateTime]::UtcNow.AddSeconds(-2) }
$script:child = [pscustomobject]@{ ProcessId = 12; CreationDate = [DateTime]::UtcNow; CommandLine = 'child' }
$script:attempts = 0
$script:failLookup = $false
Assert-Check (Stop-RemainingChildren $parent) 'vanished child after failed taskkill'
Assert-Check ($script:attempts -eq 1) 'the simulated race must attempt taskkill'
$script:attempts = 0
$script:failLookup = $true
Assert-Check (!(Stop-RemainingChildren $parent)) 'unverifiable child must keep cleanup pending'

$owned = [pscustomobject]@{ Id = 13; StartTime = [DateTime]::UtcNow.AddSeconds(-2); HasExited = $false }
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
    function Test-Identity { return $true }
    function Stop-Tree {
        Record-Cleanup $script:lease 'clean'
        return $false
    }
    Reap-Session $session
    Assert-Check (![IO.Directory]::Exists($session)) 'receipt proves cleanup when the wrapper exits during taskkill'

    [void][IO.Directory]::CreateDirectory($session)
    [IO.File]::WriteAllLines($script:lease, @('2345', '12345', 'worker'), $utf8)
    [IO.File]::WriteAllText($script:lease + '.done', 'cle', $utf8)
    $script:verified = 0
    function Test-Identity { $script:verified++; return $false }
    Reap-Session $session
    Assert-Check ($script:verified -eq 1) 'incomplete proof must go through identity verification'
    Assert-Check ([IO.File]::Exists($script:lease)) 'incomplete proof cannot clear a lease'
} finally {
    if ([IO.File]::Exists($script:lease)) { [IO.File]::Delete($script:lease) }
    if ([IO.File]::Exists($script:lease + '.done')) { [IO.File]::Delete($script:lease + '.done') }
    if ([IO.Directory]::Exists($session)) { [IO.Directory]::Delete($session) }
}

[Console]::WriteLine('Windows helper identity, exit races and I/O waits passed.')
[Console]::Out.Flush()
# The parent Port keeps stdin open while waiting for our exit status.
[Environment]::Exit(0)
