param([string]$Mode, [string]$Id)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$utf8 = [System.Text.UTF8Encoding]::new($false, $true)
$taskkill = Join-Path $env:SystemRoot 'System32\taskkill.exe'

function Get-WitnessName($record) {
    $hash = [Security.Cryptography.SHA256]::Create()
    try {
        $digest = $hash.ComputeHash($utf8.GetBytes(($record -join "`n")))
        return 'Local\AgentBuilderProcess-' + [BitConverter]::ToString($digest).Replace('-', '')
    } finally {
        $hash.Dispose()
    }
}

function New-Identity {
    $p = [Diagnostics.Process]::GetCurrentProcess()
    try {
        $command = [Environment]::CommandLine
        if ($command.Contains([char]10) -or $command.Contains([char]13)) { exit 125 }
        return @("$PID", $p.StartTime.ToUniversalTime().Ticks.ToString(), $command)
    } finally {
        $p.Dispose()
    }
}

function Test-Identity($record) {
    $processId = 0
    if ($record.Count -ne 3 -or $record[0] -notmatch '^[1-9][0-9]{0,9}$' -or
        ![int]::TryParse($record[0], [ref]$processId) -or $processId -le 1) { return $false }
    # The helper holds a kernel object named for its actual command line
    # and creation time. Check it before looking up a potentially reused PID.
    try {
        $witness = [Threading.EventWaitHandle]::OpenExisting((Get-WitnessName $record))
    } catch [Threading.WaitHandleCannotBeOpenedException] {
        return $false
    } catch {
        return $null
    }

    try {
        $current = Get-ProcessState $processId $record[1]
        if ($current -eq 'unknown') { return $null }
        return $current -eq 'same'
    } finally {
        $witness.Dispose()
    }
}

function Get-ProcessState([int]$processId, [string]$started) {
    $proc = $null
    try {
        $proc = Get-Process -Id $processId -ErrorAction Stop
        if ($proc.HasExited) { return 'gone' }
        if ($proc.StartTime.ToUniversalTime().Ticks.ToString() -ceq $started) { return 'same' }
        return 'reused'
    } catch {
        if ($_.CategoryInfo.Category -eq [Management.Automation.ErrorCategory]::ObjectNotFound) {
            return 'gone'
        }
        if ($proc) {
            try { if ($proc.HasExited) { return 'gone' } } catch {}
        }
        return 'unknown'
    } finally {
        if ($proc) { $proc.Dispose() }
    }
}

function Stop-Tree([int]$ProcessId) {
    $killer = [Diagnostics.ProcessStartInfo]::new($taskkill, "/T /F /PID $ProcessId")
    $killer.UseShellExecute = $false
    $killer.CreateNoWindow = $true
    $killer.RedirectStandardOutput = $true
    $killer.RedirectStandardError = $true
    $proc = [Diagnostics.Process]::Start($killer)
    try {
        [void]$proc.StandardOutput.BaseStream.CopyToAsync([IO.Stream]::Null)
        [void]$proc.StandardError.BaseStream.CopyToAsync([IO.Stream]::Null)
        if (!$proc.WaitForExit(3000)) {
            $proc.Kill()
            return $false
        }
        return $proc.ExitCode -eq 0
    } finally {
        $proc.Dispose()
    }
}

function Read-Record([string]$path) {
    $file = Get-Item -LiteralPath $path -ErrorAction SilentlyContinue
    if ($file -and !$file.PSIsContainer -and $file.Length -le 24576 -and
        !($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        return [IO.File]::ReadAllLines($path, $utf8)
    }
}

function Test-CleanupReceipt([string]$path) {
    try {
        $file = Get-Item -LiteralPath $path -ErrorAction Stop
        if ($file.PSIsContainer -or $file.Length -gt 32 -or
            ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return $false }
        $contents = $utf8.GetString([IO.File]::ReadAllBytes($path))
        return $contents -cmatch '\A(?:clean|spawn_failed|not_launched|exit [0-9]+)\n\z'
    } catch {
        return $false
    }
}

function Reap-Session([string]$session) {
    $pending = $false
    foreach ($item in Get-ChildItem -LiteralPath $session -File -Filter 'r-*') {
        if ($item.Name -notmatch '^r-[0-9a-f]{32}$') { continue }
        try {
            $lease = @(Read-Record $item.FullName)
            if (Test-CleanupReceipt ($item.FullName + '.done')) {
                [IO.File]::Delete($item.FullName)
                [IO.File]::Delete($item.FullName + '.done')
            } else {
                $verified = Test-Identity $lease
                if ($verified -eq $true -and (Stop-Tree ([int]$lease[0]))) {
                    [IO.File]::Delete($item.FullName)
                    [IO.File]::Delete($item.FullName + '.done')
                } elseif (Test-CleanupReceipt ($item.FullName + '.done')) {
                    # The helper completed cleanup while taskkill was starting.
                    [IO.File]::Delete($item.FullName)
                    [IO.File]::Delete($item.FullName + '.done')
                } else {
                    # A vanished root alone cannot prove its descendants are gone.
                    $pending = $true
                }
            }
        } catch {
            $pending = $true
        }
    }
    if ($pending) {
        [Console]::Write("PENDING`n")
    } else {
        foreach ($item in Get-ChildItem -LiteralPath $session -File -Force) {
            if ($item.Name -match '^r-[0-9a-f]{32}\.done$|^\.ab-write-' -and
                !($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                [IO.File]::Delete($item.FullName)
            }
        }
        [IO.File]::Delete((Join-Path $session 'owner'))
        try { [IO.Directory]::Delete($session) } catch [IO.IOException] {}
    }
}

function Start-Guardian {
    $root = $env:AB_PROCESS_ROOT
    $session = Join-Path $root "s-$Id"
    $rootInfo = Get-Item -LiteralPath $root -ErrorAction SilentlyContinue
    if ($rootInfo -and ($rootInfo.Attributes -band [IO.FileAttributes]::ReparsePoint)) { exit 125 }
    [void][IO.Directory]::CreateDirectory($session)
    $stage = Join-Path $session 'owner.stage'
    [IO.File]::WriteAllLines($stage, $identity, $utf8)
    [IO.File]::Move($stage, (Join-Path $session 'owner'))

    foreach ($dir in Get-ChildItem -LiteralPath $root -Directory -Filter 's-*') {
        if ($dir.Name -notmatch '^s-[0-9a-f]{32}$' -or $dir.FullName -eq $session -or
            ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint)) { continue }
        try {
            $old = @(Read-Record (Join-Path $dir.FullName 'owner'))
            if ($old.Count -eq 3) {
                $verified = Test-Identity $old
                if ($verified -eq $false) { Reap-Session $dir.FullName }
                elseif ($null -eq $verified) { [Console]::Write("PENDING`n") }
            }
        } catch {
            [Console]::Write("PENDING`n")
        }
    }
    try {
        [Console]::Write("READY`n")
        [void][Console]::OpenStandardInput().ReadByte()
    } finally {
        Reap-Session $session
    }
}

function Read-Field($stream, $controlRead, $clock, [int]$timeout = 12000) {
    $field = [IO.MemoryStream]::new()
    try {
        while (!$controlRead.IsCompleted -and $clock.ElapsedMilliseconds -lt $timeout) {
            try {
                $byte = $stream.ReadByte()
            } catch {
                $cause = $_.Exception.GetBaseException()
                if ($cause -is [Net.Sockets.SocketException] -and
                    $cause.SocketErrorCode -in @('TimedOut', 'WouldBlock')) { continue }
                throw
            }
            if ($byte -eq 0) { return $utf8.GetString($field.ToArray()) }
            if ($byte -lt 0 -or $field.Length -ge 262144) { throw 'Invalid launch frame' }
            $field.WriteByte([byte]$byte)
        }
        throw 'Launch frame deadline or cancellation'
    } finally {
        $field.Dispose()
    }
}

function Read-Count($stream, $controlRead, $clock) {
    $field = Read-Field $stream $controlRead $clock
    if ($field -notmatch '^[0-9]{1,4}$' -or [int]$field -gt 4096) { throw 'Invalid count' }
    return [int]$field
}

function Format-Argument([AllowEmptyString()][string]$value) {
    if ($value.Length -gt 0 -and $value -notmatch '[\s"]') { return $value }
    $value = [regex]::Replace($value, '(\\*)"', '$1$1\"')
    $value = [regex]::Replace($value, '(\\+)$', '$1$1')
    return '"' + $value + '"'
}

function Stop-RemainingChildren($parent) {
    # CIM retains the creating PID when the process has already exited.
    # Refuse the sweep if that PID now belongs to a different process.
    $creation = $parent.StartTime.ToUniversalTime()
    $parentId = $parent.Id
    $parentState = Get-ProcessState $parentId $creation.Ticks.ToString()
    if ($parentState -notin @('gone', 'same')) { return $false }
    try {
        $children = @(Get-CimInstance Win32_Process -Filter "ParentProcessId = $parentId" -OperationTimeoutSec 3)
    } catch {
        # Some Windows environments restrict CIM. Live tree cancellation
        # still uses taskkill, and the late descendant sweep is unavailable.
        return $true
    }
    if ($children.Count -gt 256) { return $false }
    $clean = $true
    foreach ($child in $children) {
        if (!$child.CreationDate -or !$child.CommandLine -or
            $child.CreationDate.ToUniversalTime() -lt $creation) { continue }
        $childId = [int]$child.ProcessId
        try {
            if ((Test-CimIdentity $child) -and !(Stop-Tree $childId) -and
                (Test-CimIdentity $child)) { $clean = $false }
        } catch {
            $clean = $false
        }
    }
    return $clean
}

function Test-CimIdentity($child) {
    $current = Get-CimInstance Win32_Process -Filter "ProcessId = $($child.ProcessId)" -OperationTimeoutSec 3
    return $current -and $current.CreationDate -eq $child.CreationDate -and
        $current.CommandLine -ceq $child.CommandLine
}

function Record-Cleanup([string]$lease, [string]$result) {
    if (!$lease -or ![IO.File]::Exists($lease)) { return }
    $stage = Join-Path ([IO.Path]::GetDirectoryName($lease)) ('.ab-write-' + [Guid]::NewGuid().ToString('N'))
    try {
        $receipt = [IO.FileStream]::new($stage, [IO.FileMode]::CreateNew,
            [IO.FileAccess]::Write, [IO.FileShare]::None)
        try {
            $bytes = $utf8.GetBytes($result + "`n")
            $receipt.Write($bytes, 0, $bytes.Length)
            $receipt.Flush($true)
        } finally {
            $receipt.Dispose()
        }
        [IO.File]::Move($stage, $lease + '.done')
    } catch {
        # BEAM can still record the receipt after it reads the completion report.
    } finally {
        try { [IO.File]::Delete($stage) } catch {}
    }
}

function Connect-Channel([int]$port) {
    $channel = [Net.Sockets.TcpClient]::new()
    try {
        $channel.NoDelay = $true
        $channel.ReceiveTimeout = 200
        $channel.SendTimeout = 2000
        if (!$channel.ConnectAsync('127.0.0.1', $port).Wait(2000)) { throw 'Channel connect deadline' }
        return $channel
    } catch {
        $channel.Dispose()
        throw
    }
}

function Start-Worker {
    $port = [int]$env:AB_PROCESS_PORT
    $token = $env:AB_PROCESS_TOKEN
    $lease = $env:AB_PROCESS_LEASE
    Remove-Item Env:AB_PROCESS_PORT, Env:AB_PROCESS_TOKEN, Env:AB_PROCESS_LEASE -ErrorAction SilentlyContinue
    $control = [Console]::OpenStandardInput()
    $controlRead = $control.ReadAsync([byte[]]::new(1), 0, 1)
    $client = Connect-Channel $port
    $inputNetwork = $client.GetStream()
    $inputStream = [IO.BufferedStream]::new($inputNetwork, 8192)
    $hello = $utf8.GetBytes(((@($token) + $identity) -join "`n") + "`n")
    $inputNetwork.Write($hello, 0, $hello.Length)
    $outputClient = Connect-Channel $port
    $network = $outputClient.GetStream()
    $hello = $utf8.GetBytes($token + "`n")
    $network.Write($hello, 0, $hello.Length)

    try {
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $start = [Diagnostics.ProcessStartInfo]::new()
        $start.FileName = Read-Field $inputStream $controlRead $clock
        $start.UseShellExecute = $false
        $start.CreateNoWindow = $true
        $start.RedirectStandardInput = $true
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
        $count = Read-Count $inputStream $controlRead $clock
        $arguments = for ($i = 0; $i -lt $count; $i++) {
            Format-Argument (Read-Field $inputStream $controlRead $clock)
        }
        $start.Arguments = $arguments -join ' '
        $count = Read-Count $inputStream $controlRead $clock
        for ($i = 0; $i -lt $count; $i++) {
            $pair = (Read-Field $inputStream $controlRead $clock) -split '=', 2
            $start.EnvironmentVariables[$pair[0]] = $pair[1]
        }
    } catch {
        Record-Cleanup $lease 'not_launched'
        throw
    }

    if ($controlRead.IsCompleted) {
        Record-Cleanup $lease 'not_launched'
        [Console]::Write("CLEAN`n")
        return
    }
    try {
        # .NET Framework auto-flushes its stdin writer during Process.Start.
        # A BOM-free UTF-16 encoding updates the helper's cache without changing
        # the console code page. The pump only writes to the underlying stream.
        if ([Console]::InputEncoding.GetPreamble().Length -gt 0) {
            [Console]::InputEncoding = [Text.UnicodeEncoding]::new($false, $false)
        }
        $child = [Diagnostics.Process]::Start($start)
    } catch [ComponentModel.Win32Exception] {
        Record-Cleanup $lease 'spawn_failed'
        [Console]::Write("SPAWN`n")
        return
    } catch [Management.Automation.MethodInvocationException] {
        if ($_.Exception.InnerException -is [ComponentModel.Win32Exception]) {
            Record-Cleanup $lease 'spawn_failed'
            [Console]::Write("SPAWN`n")
            return
        }
        throw
    }
    try {
        [void]$child.StartTime
        [Console]::Write("INPUT`n")
        Pump-Child $child $client $inputStream $network $controlRead $lease
    } catch {
        # A failed output write can arrive before the control pipe's EOF.
        if (Stop-OwnedChild $child) {
            Record-Cleanup $lease 'clean'
            [Console]::Write("CLEAN`n")
        } else {
            exit 125
        }
    } finally {
        try {
            if (!$child.HasExited) { [void](Stop-Tree $child.Id) }
        } finally {
            $outputClient.Dispose()
            $client.Dispose()
            $child.Dispose()
        }
    }
}

function Stop-OwnedChild($child) {
    if (!$child.HasExited) { [void](Stop-Tree $child.Id) }
    # Even a failed taskkill can race a termination already in progress.
    return $child.WaitForExit(1000) -and (Stop-RemainingChildren $child)
}

function Read-InputPart($pump, [string]$phase, [int]$offset, [int]$count) {
    $pump.Phase = $phase
    $pump.Pending = $pump.Stream.ReadAsync($pump.Buffer, $offset, $count)
}

function Advance-Input($pump, $stdin, $socket) {
    switch ($pump.Phase) {
        'header' {
            $count = $pump.Pending.GetAwaiter().GetResult()
            if ($count -eq 0) { return $false }
            $pump.HeaderSize += $count
            if ($pump.HeaderSize -lt 8) {
                Read-InputPart $pump 'header' $pump.HeaderSize (8 - $pump.HeaderSize)
            } else {
                $header = [Text.Encoding]::ASCII.GetString($pump.Buffer, 0, 8)
                if ($header -notmatch '\A[0-9]{8}\z' -or ([int]$header -lt 1 -or [int]$header -gt 1048576)) { return $false }
                $pump.Remaining = [int]$header
                Read-InputPart $pump 'payload' 0 ([Math]::Min($pump.Remaining, $pump.Buffer.Length))
            }
        }
        'payload' {
            $count = $pump.Pending.GetAwaiter().GetResult()
            if ($count -eq 0) { return $false }
            $pump.Remaining -= $count
            $pump.Phase = 'write'
            $pump.Pending = $stdin.WriteAsync($pump.Buffer, 0, $count)
        }
        'write' {
            [void]$pump.Pending.GetAwaiter().GetResult()
            if ($pump.Remaining -gt 0) {
                Read-InputPart $pump 'payload' 0 ([Math]::Min($pump.Remaining, $pump.Buffer.Length))
            } else {
                $pump.Phase = 'ack'
                $pump.Pending = $socket.WriteAsync($pump.Ack, 0, $pump.Ack.Length)
            }
        }
        'ack' {
            [void]$pump.Pending.GetAwaiter().GetResult()
            $pump.HeaderSize = 0
            Read-InputPart $pump 'header' 0 8
        }
    }
    return $true
}

function Pump-Child($child, $client, $inputStream, $network, $controlRead, $lease) {
    $stdin = $child.StandardInput.BaseStream
    # FileStream can suppress broken-pipe errors on Windows. Use the same
    # handle as an unbuffered pipe so each write reports the actual result.
    $handle = [Microsoft.Win32.SafeHandles.SafePipeHandle]::new($stdin.SafeFileHandle.DangerousGetHandle(), $false)
    $pipe = [IO.Pipes.AnonymousPipeClientStream]::new([IO.Pipes.PipeDirection]::Out, $handle)
    try {
        Invoke-Pump $child $client $stdin $pipe $inputStream $network $controlRead $lease
    } finally {
        $pipe.Dispose()
        $stdin.Dispose()
    }
}

function Invoke-Pump($child, $client, $stdin, $pipe, $inputStream, $network, $controlRead, $lease) {
    $inputSocket = $client.GetStream()
    $pump = @{
        Stream = $inputStream; Buffer = [byte[]]::new(8192)
        HeaderSize = 0; Remaining = 0; Ack = $utf8.GetBytes("WRITTEN`n")
    }
    Read-InputPart $pump 'header' 0 8
    $sources = @($child.StandardOutput.BaseStream, $child.StandardError.BaseStream)
    $buffers = @([byte[]]::new(8192), [byte[]]::new(8192))
    $reads = @($sources[0].ReadAsync($buffers[0], 0, 8192), $sources[1].ReadAsync($buffers[1], 0, 8192))
    $write = $null
    $prefer = 0
    $swept = $false

    while (!$swept -or $reads[0] -or $reads[1] -or $write) {
        if ($controlRead.IsCompleted) {
            if (!$swept -and !(Stop-OwnedChild $child)) { exit 125 }
            Record-Cleanup $lease 'clean'
            [Console]::Write("CLEAN`n")
            return
        }
        if ($pump -and $pump.Pending.IsCompleted) {
            $inputOpen = $false
            try {
                $inputOpen = Advance-Input $pump $pipe $inputSocket
            } catch [IO.IOException] {
                # A broken stdin pipe must leave the output pump running.
            } catch [Net.Sockets.SocketException] {
            }
            if (!$inputOpen) {
                $pipe.Dispose()
                $stdin.Dispose()
                $client.Dispose()
                $pump = $null
            }
        }
        if (!$swept -and $child.HasExited) {
            if (!(Stop-RemainingChildren $child)) { exit 125 }
            $swept = $true
        }
        if ($write -and $write.IsCompleted) {
            [void]$write.GetAwaiter().GetResult()
            $reads[$written] = $sources[$written].ReadAsync($buffers[$written], 0, 8192)
            $write = $null
        }

        # Only one socket write may own a buffer at a time. Start the next
        # pipe read after the write finishes, with alternating priority.
        for ($offset = 0; !$write -and $offset -lt 2; $offset++) {
            $i = ($prefer + $offset) % 2
            if (!$reads[$i] -or !$reads[$i].IsCompleted) { continue }
            $count = $reads[$i].GetAwaiter().GetResult()
            $reads[$i] = $null
            if ($count -gt 0) {
                $write = $network.WriteAsync($buffers[$i], 0, $count)
                $written = $i
                $prefer = 1 - $i
            }
        }
        if (!$swept -or $reads[0] -or $reads[1] -or $write) {
            [void](Wait-Pump $controlRead $pump.Pending $write $reads)
        }
    }
    $status = [BitConverter]::ToUInt32([BitConverter]::GetBytes([int]$child.ExitCode), 0)
    Record-Cleanup $lease "exit $status"
    [Console]::Write("EXIT $status`n")
}

function Wait-Pump($controlRead, $inputCopy, $write, $reads) {
    $active = @($controlRead)
    if ($inputCopy) { $active += $inputCopy }
    if ($write) { $active += $write }
    else {
        foreach ($read in $reads) { if ($read) { $active += $read } }
    }
    # The timeout also checks for a process exit if descendants hold the pipes.
    return [Threading.Tasks.Task]::WaitAny([Threading.Tasks.Task[]]$active, 100)
}

if ($MyInvocation.InvocationName -eq '.') { return }

try {
    if ($Id -notmatch '^[0-9a-f]{32}$') { exit 125 }
    $identity = @(New-Identity)
    $witness = [Threading.EventWaitHandle]::new($true, [Threading.EventResetMode]::ManualReset,
        (Get-WitnessName $identity))
    try {
        switch ($Mode) {
            'guardian' { Start-Guardian }
            'worker' { Start-Worker }
            default { exit 125 }
        }
    } finally {
        $witness.Dispose()
    }
} catch {
    # Exceptions can include argv, paths and environment values.
    exit 125
}
