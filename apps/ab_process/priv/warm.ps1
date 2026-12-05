# Loaded by process.ps1. The helper shares these bindings with every runspace.
function Get-WarmApi {
    if ($script:warmApi) { return $script:warmApi }
    $assembly = [AppDomain]::CurrentDomain.DefineDynamicAssembly(
        [Reflection.AssemblyName]::new('ABProcessWarmApi'), [Reflection.Emit.AssemblyBuilderAccess]::Run)
    $type = $assembly.DefineDynamicModule('ABProcessWarmApi').DefineType(
        'ABProcessNativeWarm', [Reflection.TypeAttributes]'Public, Abstract, Sealed')
    $import = [Runtime.InteropServices.DllImportAttribute]
    $fields = [Reflection.FieldInfo[]]@(
        $import.GetField('CallingConvention'), $import.GetField('CharSet'),
        $import.GetField('SetLastError'), $import.GetField('ExactSpelling'))
    $attribute = [Reflection.Emit.CustomAttributeBuilder]::new(
        $import.GetConstructor([Type[]]@([string])), [object[]]@('kernel32.dll'), $fields,
        [object[]]@([Runtime.InteropServices.CallingConvention]::Winapi,
            [Runtime.InteropServices.CharSet]::Unicode, $true, $true))
    $p = [IntPtr]
    $u = [uint32]
    $defs = @(
        @('InitializeProcThreadAttributeList', [bool], [Type[]]@($p, [int], $u, $p)),
        @('UpdateProcThreadAttribute', [bool], [Type[]]@($p, $u, $p, $p, $p, $p, $p)),
        @('DeleteProcThreadAttributeList', [void], [Type[]]@($p)),
        @('CreateProcessW', [bool], [Type[]]@([string], $p, $p, $p, [bool], $u, $p, $p, $p, $p)),
        @('CreateFileW', $p, [Type[]]@([string], $u, $u, $p, $u, $u, $p)),
        @('SetHandleInformation', [bool], [Type[]]@($p, $u, $u)),
        @('WaitForSingleObject', $u, [Type[]]@($p, $u)),
        @('GetExitCodeProcess', [bool], [Type[]]@($p, $p)),
        @('GetProcessTimes', [bool], [Type[]]@($p, $p, $p, $p, $p)),
        @('IsProcessInJob', [bool], [Type[]]@($p, $p, $p)),
        @('ResumeThread', $u, [Type[]]@($p)),
        @('QueryInformationJobObject', [bool], [Type[]]@($p, [int], $p, $u, $p)),
        @('TerminateJobObject', [bool], [Type[]]@($p, $u)),
        @('GetStdHandle', $p, [Type[]]@([int])),
        @('PeekNamedPipe', [bool], [Type[]]@($p, $p, $u, $p, $p, $p)),
        @('ReadFile', [bool], [Type[]]@($p, $p, $u, $p, $p))
    )
    foreach ($def in $defs) {
        $method = $type.DefineMethod($def[0], [Reflection.MethodAttributes]'Public, Static, PinvokeImpl',
            $def[1], $def[2])
        $method.SetCustomAttribute($attribute)
        $method.SetImplementationFlags([Reflection.MethodImplAttributes]::PreserveSig)
    }
    $script:warmApi = $type.CreateType()
    return $script:warmApi
}

function New-ClearedBuffer([int]$length) {
    $memory = [Runtime.InteropServices.Marshal]::AllocHGlobal($length)
    [Runtime.InteropServices.Marshal]::Copy([byte[]]::new($length), 0, $memory, $length)
    return $memory
}

function New-WarmPipe($direction, $security) {
    $api = $script:warmApi
    $jobApi = $script:jobApi
    $name = 'ab-process-' + [Guid]::NewGuid().ToString('N')
    $server = [IO.Pipes.NamedPipeServerStream]::new($name, $direction, 1,
        [IO.Pipes.PipeTransmissionMode]::Byte, [IO.Pipes.PipeOptions]::Asynchronous,
        8192, 8192, $security)
    $client = [IntPtr]::new(-1)
    try {
        $access = if ($direction -eq [IO.Pipes.PipeDirection]::Out) { 2147483648 } else { 1073741824 }
        $client = $api::CreateFileW("\\.\pipe\$name", [uint32]$access, 0, [IntPtr]::Zero,
            3, 0, [IntPtr]::Zero)
        if ($client -eq [IntPtr]::new(-1) -or !$api::SetHandleInformation($client, 1, 1)) {
            throw 'Stdio pipe setup failed'
        }
        if (!$server.WaitForConnectionAsync().Wait(1500)) { throw 'Stdio pipe deadline' }
        return @{ Server = $server; Client = $client }
    } catch {
        if ($client -ne [IntPtr]::new(-1)) { [void]$jobApi::CloseHandle($client) }
        $server.Dispose()
        throw
    }
}

function New-WarmLaunch($start, [IntPtr]$job, $security, [bool]$probe, $request = $null) {
    $api = $script:warmApi
    $jobApi = $script:jobApi
    $marshal = [Runtime.InteropServices.Marshal]
    $ptrSize = [IntPtr]::Size
    # STARTUPINFO ends at its third stdio handle. STARTUPINFOEX adds a pointer.
    $stdOffset = if ($ptrSize -eq 8) { 80 } else { 56 }
    $flagsOffset = if ($ptrSize -eq 8) { 60 } else { 44 }
    $attrOffset = $stdOffset + 3 * $ptrSize
    $zero = [IntPtr]::Zero
    $allocations = [Collections.Generic.List[IntPtr]]::new()
    $pipes = [Collections.Generic.List[object]]::new()
    $attrs = $zero
    $initialized = $false
    $process = $zero
    $thread = $zero
    $keep = $false
    try {
        $size = New-ClearedBuffer $ptrSize
        $allocations.Add($size)
        [void]$api::InitializeProcThreadAttributeList($zero, 2, 0, $size)
        $length = $marshal::ReadIntPtr($size).ToInt64()
        if ($length -lt 1 -or $length -gt 4096) { throw 'Attribute list size failed' }
        $attrs = New-ClearedBuffer $length
        $allocations.Add($attrs)
        if (!$api::InitializeProcThreadAttributeList($attrs, 2, 0, $size)) {
            throw 'Attribute list initialization failed'
        }
        $initialized = $true

        $jobs = New-ClearedBuffer $ptrSize
        $allocations.Add($jobs)
        $marshal::WriteIntPtr($jobs, $job)
        if (!$api::UpdateProcThreadAttribute($attrs, 0, [IntPtr]0x2000D, $jobs, [IntPtr]$ptrSize, $zero, $zero)) {
            $code = $marshal::GetLastWin32Error()
            if ($probe -and $code -in @(50, 87, 120)) { return 'fallback' }
            return 'job_failed'
        }

        $handles = New-ClearedBuffer (3 * $ptrSize)
        $allocations.Add($handles)
        $startup = New-ClearedBuffer ($attrOffset + $ptrSize)
        $allocations.Add($startup)
        $marshal::WriteInt32($startup, $attrOffset + $ptrSize)
        $marshal::WriteInt32($startup, $flagsOffset, 0x100)
        $marshal::WriteIntPtr($startup, $attrOffset, $attrs)
        $pipes.Add((New-WarmPipe ([IO.Pipes.PipeDirection]::Out) $security))
        $pipes.Add((New-WarmPipe ([IO.Pipes.PipeDirection]::In) $security))
        $pipes.Add((New-WarmPipe ([IO.Pipes.PipeDirection]::In) $security))
        for ($i = 0; $i -lt 3; $i++) {
            $marshal::WriteIntPtr($handles, $i * $ptrSize, $pipes[$i].Client)
            $marshal::WriteIntPtr($startup, $stdOffset + $i * $ptrSize, $pipes[$i].Client)
        }
        if (!$api::UpdateProcThreadAttribute($attrs, 0, [IntPtr]0x20002, $handles, [IntPtr](3 * $ptrSize), $zero, $zero)) {
            $code = $marshal::GetLastWin32Error()
            if ($probe -and $code -in @(50, 87, 120)) { return 'fallback' }
            return 'job_failed'
        }

        $environment = New-WarmEnvironment $start
        $allocations.Add($environment)
        $command = $marshal::StringToHGlobalUni((Get-ExpectedCommandLine $start.FileName $start.Arguments))
        $allocations.Add($command)
        $info = New-ClearedBuffer (2 * $ptrSize + 8)
        $allocations.Add($info)

        # Suspend the probe so its membership can be inspected even if cmd exits immediately.
        $flags = if ($probe) { 0x08080404 } else { 0x08080400 }
        if ($request) {
            if ($request.Cancel.Task.IsCompleted) { return 'cancelled' }
            if ($request.Started.ElapsedMilliseconds -ge $request.Budget) { return 'expired' }
        }
        if (!$api::CreateProcessW($start.FileName, $command, $zero, $zero, $true, $flags,
                $environment, $zero, $startup, $info)) {
            $code = $marshal::GetLastWin32Error()
            if ($probe -and $code -in @(50, 120)) { return 'fallback' }
            if (($probe -and $code -eq 5) -or $code -in @(50, 1816)) { return 'job_failed' }
            return 'spawn_failed'
        }

        $process = $marshal::ReadIntPtr($info)
        $thread = $marshal::ReadIntPtr($info, $ptrSize)
        if ($probe) {
            if (!$api::IsProcessInJob($process, $job, $size) -or $marshal::ReadInt32($size) -eq 0 -or
                $api::ResumeThread($thread) -ne 1 -or $api::WaitForSingleObject($process, 2000) -ne 0 -or
                !$api::GetExitCodeProcess($process, $size) -or $marshal::ReadInt32($size) -ne 0) {
                throw 'Creation-path probe failed'
            }
            return 'ready'
        }
        $child = New-WarmChild $process ($marshal::ReadInt32($info, 2 * $ptrSize))
        $keep = $true
        return @{ Child = $child; Stdin = $pipes[0].Server; Stdout = $pipes[1].Server; Stderr = $pipes[2].Server }
    } finally {
        if ($thread -ne $zero) { [void]$jobApi::CloseHandle($thread) }
        if (!$keep -and $process -ne $zero) { [void]$jobApi::CloseHandle($process) }
        if ($initialized) { $api::DeleteProcThreadAttributeList($attrs) }
        foreach ($memory in $allocations) { $marshal::FreeHGlobal($memory) }
        foreach ($pipe in $pipes) {
            [void]$jobApi::CloseHandle($pipe.Client)
            if (!$keep) { $pipe.Server.Dispose() }
        }
    }
}

function New-WarmEnvironment($start) {
    $entries = [Collections.Generic.SortedDictionary[string,string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($key in $start.EnvironmentVariables.Keys) { $entries[$key] = $start.EnvironmentVariables[$key] }
    $block = [Text.StringBuilder]::new()
    foreach ($entry in $entries.GetEnumerator()) {
        [void]$block.Append($entry.Key).Append('=').Append($entry.Value).Append([char]0)
    }
    [void]$block.Append([char]0)
    return [Runtime.InteropServices.Marshal]::StringToHGlobalUni($block.ToString())
}

function New-WarmChild([IntPtr]$process, [int]$processId) {
    $api = $script:warmApi
    $marshal = [Runtime.InteropServices.Marshal]
    $times = New-ClearedBuffer 32
    try {
        if (!$api::GetProcessTimes($process, $times, [IntPtr]::Add($times, 8),
                [IntPtr]::Add($times, 16), [IntPtr]::Add($times, 24))) { throw 'Process time unavailable' }
        $child = [pscustomobject]@{
            Id = $processId; Handle = $process; Api = $api
            StartTime = [DateTime]::FromFileTimeUtc($marshal::ReadInt64($times))
        }
    } finally { $marshal::FreeHGlobal($times) }
    $child | Add-Member -MemberType ScriptMethod -Name WaitForExit -Value {
        param([int]$timeout)
        $api = $this.Api
        return $api::WaitForSingleObject($this.Handle, [uint32]$timeout) -eq 0
    }
    $child | Add-Member -MemberType ScriptProperty -Name HasExited -Value { $this.WaitForExit(0) }
    $child | Add-Member -MemberType ScriptProperty -Name ExitCode -Value {
        $api = $this.Api
        $memory = [Runtime.InteropServices.Marshal]::AllocHGlobal(4)
        try {
            if (!$api::GetExitCodeProcess($this.Handle, $memory)) { throw 'Exit status unavailable' }
            return [uint32]([Runtime.InteropServices.Marshal]::ReadInt32($memory) -band 4294967295L)
        } finally { [Runtime.InteropServices.Marshal]::FreeHGlobal($memory) }
    }
    return $child
}

function Test-WarmJobEmpty([IntPtr]$job) {
    $api = $script:warmApi
    $memory = New-ClearedBuffer 48
    try {
        # JOBOBJECT_BASIC_ACCOUNTING_INFORMATION.ActiveProcesses is at offset 40.
        return $api::QueryInformationJobObject($job, 1, $memory, 48, [IntPtr]::Zero) -and
            [Runtime.InteropServices.Marshal]::ReadInt32($memory, 40) -eq 0
    } finally { [Runtime.InteropServices.Marshal]::FreeHGlobal($memory) }
}

function New-WarmJob {
    $api = $script:jobApi
    $handle = $api::CreateJobObjectW([IntPtr]::Zero, [IntPtr]::Zero)
    if ($handle -eq [IntPtr]::Zero) { throw 'Warm Job Object creation failed' }
    if (!(Set-JobLimits $handle 0x2000)) {
        [void]$api::CloseHandle($handle)
        throw 'Warm Job Object setup failed'
    }
    return $handle
}

function Invoke-WarmJob($request) {
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'
    $script:warmApi = $request.NativeApi
    $script:jobApi = $request.JobApi
    $script:warmSecurity = $request.Security
    $api = $script:jobApi
    $cancel = $request.Cancel.Task
    $inputClient = $null
    $outputClient = $null
    $launch = $null
    $job = [IntPtr]::Zero
    $safe = $null
    $attempted = $false
    try {
        if ($cancel.IsCompleted) { return 'FAILED' }
        $inputClient = Connect-Channel $request.Port
        $inputSocket = $inputClient.GetStream()
        $hello = $utf8.GetBytes($request.Token + "`n")
        $inputSocket.Write($hello, 0, $hello.Length)
        $inputStream = [IO.BufferedStream]::new($inputSocket, 8192)
        Confirm-WarmChannel $inputStream $request $cancel
        $outputClient = Connect-Channel $request.Port
        $network = $outputClient.GetStream()
        $network.Write($hello, 0, $hello.Length)
        Confirm-WarmChannel $network $request $cancel
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $start = [Diagnostics.ProcessStartInfo]::new()
        $frame = @{ Remaining = 262144 }
        $start.FileName = Read-Field $inputStream $cancel $clock 12000 $frame
        $count = Read-Count $inputStream $cancel $clock $frame
        $arguments = for ($i = 0; $i -lt $count; $i++) {
            Format-Argument (Read-Field $inputStream $cancel $clock 12000 $frame)
        }
        $start.Arguments = $arguments -join ' '
        $count = Read-Count $inputStream $cancel $clock $frame
        for ($i = 0; $i -lt $count; $i++) {
            $pair = (Read-Field $inputStream $cancel $clock 12000 $frame) -split '=', 2
            $start.EnvironmentVariables[$pair[0]] = $pair[1]
        }
        if ($cancel.IsCompleted) { return 'FAILED' }
        # The lease already exists by dispatch. Require the exact version, generation and job.
        $record = @(Read-Record $request.Lease)
        if (($record -join "`n") -cne $request.Intent -or
            !(Wait-WarmCheckpoint $request 'before_create')) { return 'FAILED' }
        try { $job = New-WarmJob } catch { return 'JOB_FAILED' }
        $safe = [Microsoft.Win32.SafeHandles.SafeFileHandle]::new($job, $true)
        $request.Containment.Handle = $safe
        $attempted = $true
        $created = New-WarmLaunch $start $job $request.Security $false $request
        if ($created -eq 'spawn_failed') {
            Write-NativeRecord ($request.Lease + '.done') "spawn_failed`n"
            return 'SPAWN'
        }
        if ($created -eq 'job_failed') {
            $attempted = $false
            return 'JOB_FAILED'
        }
        if ($created -eq 'cancelled') {
            $attempted = $false
            return 'FAILED'
        }
        if ($created -eq 'expired') {
            Write-NativeRecord ($request.Lease + '.done') "not_launched`n"
            return 'TIMED_OUT'
        }
        $launch = $created
        $child = $launch.Child
        $request.Events.Enqueue("CREATED $($request.Id) $($child.StartTime.Ticks)")
        if (!(Wait-WarmCheckpoint $request 'before_child')) { return 'FAILED' }
        Write-ChildRecord $request.Lease $child $start.FileName $start.Arguments
        $request.Events.Enqueue("INPUT $($request.Id)")
        $result = Invoke-Pump $child $inputClient $launch.Stdin $launch.Stdin $inputStream $network $cancel `
            $request.Lease $launch.Stdout $launch.Stderr $job $request
        if (!(Wait-WarmCheckpoint $request 'before_done' ($result -eq 'clean'))) { return 'FAILED' }
        Write-NativeRecord ($request.Lease + '.done') ($result + "`n")
        if (!(Set-JobLimits $job 0)) { return 'FAILED' }
        if ($result -eq 'clean') { return 'CLEAN' }
        return $result.Substring(5)
    } catch {
        # A job without a durable receipt remains armed. Closing it reaps its own tree.
        # The error may contain target argv or environment material.
        return 'FAILED'
    } finally {
        if ($safe) { $safe.Dispose() }
        elseif ($job -ne [IntPtr]::Zero) { [void]$api::CloseHandle($job) }
        if ($launch) {
            Close-WarmLaunch $launch
        }
        if ($inputClient) { $inputClient.Dispose() }
        if ($outputClient) { $outputClient.Dispose() }
        if (!$attempted) {
            try {
                $record = @(Read-Record $request.Lease)
                if (($record -join "`n") -ceq $request.Intent) {
                    Write-NativeRecord ($request.Lease + '.done') "not_launched`n"
                }
            } catch {}
        }
        if ($request.Cleanup) {
            $request.Events.Enqueue("CLEANUP $($request.Id) $($request.Cleanup.ElapsedMilliseconds)")
        }
    }
}

function Confirm-WarmChannel($stream, $request, $cancel) {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    if ((Read-Field $stream $cancel $clock 2000 @{ Remaining = 33 }) -cne $request.Proof) {
        throw 'Channel authentication failed'
    }
}

function Close-WarmLaunch($launch) {
    $api = $script:jobApi
    [void]$api::CloseHandle($launch.Child.Handle)
    $launch.Stdin.Dispose()
    $launch.Stdout.Dispose()
    $launch.Stderr.Dispose()
}

function Stop-WarmTree([int]$processId, [int]$timeoutMs) {
    # Process.Start with redirected stdio inherits unrelated inheritable handles.
    # Use the same handle allowlist for taskkill while launches overlap.
    $job = New-WarmJob
    $api = $script:jobApi
    $launch = $null
    try {
        $start = [Diagnostics.ProcessStartInfo]::new($taskkill, "/T /F /PID $processId")
        $launch = New-WarmLaunch $start $job $script:warmSecurity $false
        return $launch -is [hashtable] -and $launch.Child.WaitForExit($timeoutMs) -and
            $launch.Child.ExitCode -eq 0
    } finally {
        [void]$api::CloseHandle($job)
        if ($launch -is [hashtable]) { Close-WarmLaunch $launch }
    }
}

function Wait-WarmCheckpoint($request, [string]$stage, [bool]$alreadyCancelled = $false) {
    if (!$request.TestDir) { return $alreadyCancelled -or !$request.Cancel.Task.IsCompleted }
    $prefix = Join-Path $request.TestDir ($request.Id + '.' + $stage)
    if ([IO.File]::Exists($prefix + '.disk_full')) {
        throw [IO.IOException]::new('Injected disk full', -2147024784)
    }
    if (![IO.File]::Exists($prefix + '.hold')) {
        return $alreadyCancelled -or !$request.Cancel.Task.IsCompleted
    }
    [IO.File]::WriteAllText(($prefix + '.entered'), '')
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while ([IO.File]::Exists($prefix + '.hold') -and $clock.ElapsedMilliseconds -lt 12000) {
        if (!$alreadyCancelled -and $request.Cancel.Task.IsCompleted) { return $false }
        [Threading.Thread]::Sleep(10)
    }
    return $clock.ElapsedMilliseconds -lt 12000
}

function Stop-OverdueWarmJob($job, $api) {
    if ($job.Forced -or !$job.CancelledAt -or $job.CancelledAt.ElapsedMilliseconds -lt 6000) { return }
    $safe = $job.Containment.Handle
    if (!$safe) { return }
    $pinned = $false
    try {
        $safe.DangerousAddRef([ref]$pinned)
        $job.Forced = $api::TerminateJobObject($safe.DangerousGetHandle(), 125)
    } catch [ObjectDisposedException] {
        $job.Forced = $true
    } finally {
        if ($pinned) { $safe.DangerousRelease() }
    }
}

function New-WarmPool {
    $iss = [Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
    $functions = @(
        'Invoke-WarmJob', 'New-WarmJob', 'New-WarmLaunch', 'New-WarmPipe', 'New-ClearedBuffer',
        'New-WarmChild', 'New-WarmEnvironment', 'Test-WarmJobEmpty', 'Get-JobApi', 'Set-JobLimits',
        'Release-LaunchJob', 'Read-Record', 'Connect-Channel', 'Read-Field', 'Read-Count',
        'Format-Argument', 'Write-ChildRecord', 'Write-NativeRecord', 'Get-Sha256Hex',
        'Get-ExpectedCommandLine', 'Invoke-Pump', 'Read-InputPart', 'Advance-Input',
        'Test-PendingAck', 'Wait-Pump', 'Stop-OwnedChild', 'Stop-Tree', 'Stop-RemainingChildren',
        'Get-ProcessState', 'Get-CimIdentityState', 'Test-CimRestricted', 'Close-WarmLaunch',
        'Stop-WarmTree', 'Wait-WarmCheckpoint', 'Confirm-WarmChannel'
    )
    foreach ($function in $functions) {
        $body = (Get-Command -Name $function -CommandType Function).Definition
        $iss.Commands.Add([Management.Automation.Runspaces.SessionStateFunctionEntry]::new($function, $body))
    }
    $iss.Variables.Add([Management.Automation.Runspaces.SessionStateVariableEntry]::new('utf8', $utf8, 'Control encoding'))
    $iss.Variables.Add([Management.Automation.Runspaces.SessionStateVariableEntry]::new('taskkill', $taskkill, 'System taskkill'))
    $pool = [RunspaceFactory]::CreateRunspacePool(1, 32, $iss, $Host)
    $pool.Open()
    return $pool
}

function New-ControlReader {
    $api = Get-WarmApi
    return @{
        Api = $api; Handle = $api::GetStdHandle(-10); Buffer = (New-ClearedBuffer 512)
        Count = (New-ClearedBuffer 4); Bytes = [byte[]]::new(512)
        Offset = 0; Size = 0; Line = [Text.StringBuilder]::new(128); Closed = $false
    }
}

function Read-ControlLine($reader) {
    $api = $reader.Api
    $z = [IntPtr]::Zero
    if ($reader.Offset -eq $reader.Size) {
        if (!$api::PeekNamedPipe($reader.Handle, $z, 0, $z, $reader.Count, $z)) {
            $reader.Closed = $true
            return
        }
        $available = [Runtime.InteropServices.Marshal]::ReadInt32($reader.Count)
        if ($available -eq 0) { return }
        if (!$api::ReadFile($reader.Handle, $reader.Buffer, [Math]::Min(512, $available), $reader.Count, $z)) {
            $reader.Closed = $true
            return
        }
        $reader.Size = [Runtime.InteropServices.Marshal]::ReadInt32($reader.Count)
        $reader.Offset = 0
        [Runtime.InteropServices.Marshal]::Copy($reader.Buffer, $reader.Bytes, 0, $reader.Size)
    }
    while ($reader.Offset -lt $reader.Size) {
        $byte = $reader.Bytes[$reader.Offset]
        $reader.Offset++
        if ($byte -eq 10) {
            $line = $reader.Line.ToString()
            [void]$reader.Line.Clear()
            return $line
        }
        if ($reader.Line.Length -ge 192 -or $byte -lt 32 -or $byte -gt 126) {
            $reader.Closed = $true
            return
        }
        [void]$reader.Line.Append([char]$byte)
    }
}

function Close-ControlReader($reader) {
    [Runtime.InteropServices.Marshal]::FreeHGlobal($reader.Buffer)
    [Runtime.InteropServices.Marshal]::FreeHGlobal($reader.Count)
}

function Add-WarmReply($writer, [string]$line) {
    if ($writer.Lines.Count -ge 160) { throw 'Control reply capacity exceeded' }
    $writer.Lines.Enqueue("1 $Id $line`n")
}

function Send-WarmReplies($writer) {
    if ($writer.Pending) {
        if (!$writer.Pending.IsCompleted) {
            if ($writer.Clock.ElapsedMilliseconds -ge 4000) { throw 'Control reply deadline' }
            return
        }
        [void]$writer.Pending.GetAwaiter().GetResult()
        $writer.Pending = $null
    }
    if ($writer.Lines.Count -gt 0) {
        $bytes = $utf8.GetBytes(($writer.Lines.ToArray() -join ''))
        $writer.Lines.Clear()
        $writer.Clock.Restart()
        $writer.Pending = $writer.Stream.WriteAsync($bytes, 0, $bytes.Length)
    }
}

function New-PipeSecurity {
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $security = [IO.Pipes.PipeSecurity]::new()
    $security.AddAccessRule([IO.Pipes.PipeAccessRule]::new($sid, [IO.Pipes.PipeAccessRights]::FullControl,
        [Security.AccessControl.AccessControlType]::Allow))
    return $security
}

function Start-WarmLauncher {
    $session = $env:AB_PROCESS_SESSION
    $testDir = $env:AB_PROCESS_WARM_TEST_DIR
    Remove-Item Env:AB_PROCESS_SESSION, Env:AB_PROCESS_WARM_TEST_DIR -ErrorAction SilentlyContinue
    $owner = @(Read-Record (Join-Path $session 'owner'))
    $guardian = Open-WarmIdentity $owner
    if (!$guardian) { return }
    $reader = $null
    $pulse = $null
    $pool = $null
    try {
        $jobApi = Get-JobApi
        $api = Get-WarmApi
        $reader = New-ControlReader
        $pulse = [Threading.EventWaitHandle]::new($false, [Threading.EventResetMode]::AutoReset,
            (Get-WarmPulseName $identity))
        $output = [Console]::OpenStandardOutput()
        $hello = $utf8.GetBytes("IDENTITY " + ($identity -join "`n") + "`n")
        $output.Write($hello, 0, $hello.Length)
        $output.Flush()
        $writer = @{
            Stream = $output; Lines = [Collections.Generic.Queue[string]]::new()
            Pending = $null; Clock = [Diagnostics.Stopwatch]::new()
        }
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $sequence = [long]0
        $phase = 'booting'
        $events = [Collections.Concurrent.ConcurrentQueue[string]]::new()
        $jobs = @{}
        $security = New-PipeSecurity
        while (!$reader.Closed -and !$guardian.Process.HasExited -and $clock.ElapsedMilliseconds -lt 6000) {
            $line = Read-ControlLine $reader
            if ($null -ne $line) {
                if ($line -cmatch '\A1 ([0-9a-f]{32}) ([1-9][0-9]{0,17}) (.+)\z' -and
                    $Matches[1] -ceq $Id -and [long]$Matches[2] -eq ($sequence + 1)) {
                    $sequence++
                    $command = $Matches[3]
                    $clock.Restart()
                    if ($phase -eq 'booting') {
                        if ($command -cne 'PROBE') { return }
                        if ($testDir) {
                            $checkpoint = @{
                                Id = 'launcher'; TestDir = $testDir
                                Cancel = [Threading.Tasks.TaskCompletionSource[bool]]::new()
                            }
                            if (!(Wait-WarmCheckpoint $checkpoint 'probe')) { return }
                        }
                        $result = Invoke-WarmProbe $security
                        if ($result -eq 'fallback') {
                            [Console]::Write("1 $Id FALLBACK`n")
                            return
                        }
                        if ($result -eq 'job_failed') {
                            [Console]::Write("1 $Id UNAVAILABLE`n")
                            return
                        }
                        if ($result -ne 'ready') { return }
                        $pool = New-WarmPool
                        $phase = 'ready'
                        Add-WarmReply $writer 'READY'
                    } elseif ($command -ceq 'PING') {
                        if ($testDir) {
                            $checkpoint = @{
                                Id = 'launcher'; TestDir = $testDir
                                Cancel = [Threading.Tasks.TaskCompletionSource[bool]]::new()
                            }
                            if (!(Wait-WarmCheckpoint $checkpoint 'control')) { return }
                        }
                        Add-WarmReply $writer "PONG $sequence"
                    } elseif ($command -cmatch '\ACANCEL ([0-9a-f]{32})\z') {
                        $job = $jobs[$Matches[1]]
                        if ($job -and $job.Cancel.TrySetResult($true)) {
                            $job.CancelledAt = [Diagnostics.Stopwatch]::StartNew()
                        }
                    } elseif ($command -cmatch '\ALAUNCH ([0-9a-f]{32}) ([1-9][0-9]{0,4}) ([0-9a-f]{32})([0-9a-f]{32}) ([1-9][0-9]{0,4})\z') {
                        $jobId = $Matches[1]
                        $port = [int]$Matches[2]
                        $budget = [int]$Matches[5]
                        if ($port -gt 65535 -or $budget -gt 12000 -or $jobs.Count -ge 32 -or $jobs.ContainsKey($jobId)) { return }
                        $request = @{
                            Id = $jobId; Port = $port; Token = $Matches[3]; Proof = $Matches[4]; Events = $events
                            Lease = Join-Path (Join-Path $session $jobId.Substring(0, 2)) "r-$jobId"
                            Intent = (@('warm-v1', $Id, $jobId) + $identity) -join "`n"
                            NativeApi = $api; JobApi = $jobApi; Security = $security; TestDir = $testDir
                            Budget = $budget; Started = [Diagnostics.Stopwatch]::StartNew()
                            Cancel = [Threading.Tasks.TaskCompletionSource[bool]]::new()
                            Containment = [hashtable]::Synchronized(@{ Handle = $null })
                        }
                        $pipeline = [PowerShell]::Create()
                        $pipeline.RunspacePool = $pool
                        [void]$pipeline.AddCommand('Invoke-WarmJob').AddArgument($request)
                        $jobs[$jobId] = @{
                            Pipeline = $pipeline; Pending = $pipeline.BeginInvoke(); Cancel = $request.Cancel
                            Containment = $request.Containment; CancelledAt = $null; Forced = $false
                        }
                    } else { return }
                } else { return }
            }

            # Collect completed pipelines before draining their final events so DONE always follows INPUT.
            $completed = @(
                foreach ($jobId in $jobs.Keys) {
                    $job = $jobs[$jobId]
                    if ($job.Pending.IsCompleted) { $jobId } else { Stop-OverdueWarmJob $job $api }
                }
            )
            $event = ''
            while ($events.TryDequeue([ref]$event)) { Add-WarmReply $writer $event }
            foreach ($jobId in $completed) {
                $job = $jobs[$jobId]
                $result = 'FAILED'
                try {
                    $values = $job.Pipeline.EndInvoke($job.Pending)
                    if ($values.Count -eq 1 -and
                        [string]$values[0] -cmatch '\A(?:CLEAN|SPAWN|JOB_FAILED|FAILED|TIMED_OUT|[0-9]{1,10})\z') {
                        $result = [string]$values[0]
                    }
                } catch {
                    # Output and error records may contain job material.
                } finally {
                    $job.Pipeline.Dispose()
                    $jobs.Remove($jobId)
                }
                Add-WarmReply $writer "DONE $jobId $result"
            }
            Send-WarmReplies $writer
            [void]$pulse.Set()
            if ($null -eq $line) { [Threading.Thread]::Sleep(5) }
        }
    } finally {
        # Never wait for a runspace here. Exiting the helper closes every still-armed job.
        if ($reader) { Close-ControlReader $reader }
        if ($pulse) { $pulse.Dispose() }
        Close-WarmIdentity $guardian
    }
}

function Invoke-WarmProbe($security) {
    $probe = [Diagnostics.ProcessStartInfo]::new((Join-Path $env:SystemRoot 'System32\cmd.exe'), '/d /c exit 0')
    $job = New-WarmJob
    $api = $script:jobApi
    try { return New-WarmLaunch $probe $job $security $true }
    finally { [void]$api::CloseHandle($job) }
}

function Get-WarmPulseName($record) {
    return (Get-WitnessName $record) + '-progress'
}

function Test-WarmIdentityShape($record) {
    return $record.Count -eq 3 -and $record[0] -cmatch '\A[1-9][0-9]{0,9}\z' -and
        [long]$record[0] -gt 1 -and [long]$record[0] -le [int]::MaxValue -and
        $record[1] -cmatch '\A[0-9]{1,20}\z' -and $record[2].Length -ge 1 -and $record[2].Length -le 8192
}

function Get-WarmGeneration([string]$command) {
    if ($command -cmatch ' (?:"warm"|warm) "?([0-9a-f]{32})"?\z') { return $Matches[1] }
}

function Open-WarmIdentity($record) {
    if (!(Test-WarmIdentityShape $record)) { return }
    $process = $null
    $event = $null
    $keep = $false
    try {
        $event = [Threading.EventWaitHandle]::OpenExisting((Get-WitnessName $record))
        $process = [Diagnostics.Process]::GetProcessById([int]$record[0])
        $null = $process.Handle
        if ($process.HasExited -or $process.StartTime.ToUniversalTime().Ticks.ToString() -cne $record[1]) { return }
        $keep = $true
        return @{ Process = $process; Witness = $event }
    } catch {
        return
    } finally {
        if (!$keep) {
            if ($process) { $process.Dispose() }
            if ($event) { $event.Dispose() }
        }
    }
}

function Close-WarmIdentity($identityHandle) {
    if ($identityHandle) {
        $identityHandle.Process.Dispose()
        $identityHandle.Witness.Dispose()
    }
}

function Get-WarmManifest([string]$path) {
    $record = @(Read-Record $path)
    if ($record.Count -ne 5 -or $record[0] -cne 'warm-v1' -or
        $record[1] -cnotmatch '\A[0-9a-f]{32}\z' -or !(Test-WarmIdentityShape $record[2..4]) -or
        (Get-WarmGeneration $record[4]) -cne $record[1]) { return }
    return $record[2..4]
}

function Stop-PinnedWarmHelper($handle) {
    try {
        if (!$handle.Process.HasExited) { $handle.Process.Kill() }
        return $handle.Process.WaitForExit(1500)
    } catch {
        return $false
    }
}

function Fence-WarmHelper([string]$session) {
    $path = Join-Path $session 'warm'
    try {
        $file = Get-Item -LiteralPath $path -Force -ErrorAction Stop
    } catch [Management.Automation.ItemNotFoundException] {
        return 'clean'
    } catch {
        return 'pending'
    }
    if ($file.PSIsContainer -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        return 'held'
    }
    $held = $null
    try {
        $record = @(Get-WarmManifest $path)
        if ($record.Count -ne 3) { return 'held' }
        $generation = Get-WarmGeneration $record[2]
        $state = Get-ProcessState ([int]$record[0]) $record[1]
        if ($state -eq 'unknown') { return 'pending' }
        if ($state -eq 'same') {
            $held = Open-WarmIdentity $record
            if (!$held) {
                if ((Get-ProcessState ([int]$record[0]) $record[1]) -notin @('gone', 'reused')) {
                    if ((Test-Identity $record) -eq $false) { return 'held' }
                    return 'pending'
                }
            } elseif (!(Stop-PinnedWarmHelper $held)) {
                return 'pending'
            }
        }
        [IO.File]::Move($path, (Join-Path $session "dead-$generation"))
        return 'clean'
    } catch {
        return 'pending'
    } finally {
        Close-WarmIdentity $held
    }
}

function New-WarmWatch([string]$session) {
    $record = @(Get-WarmManifest (Join-Path $session 'warm'))
    $handle = Open-WarmIdentity $record
    if (!$handle) { return }
    try {
        $pulse = [Threading.EventWaitHandle]::OpenExisting((Get-WarmPulseName $record))
        return @{ Handle = $handle; Pulse = $pulse; Last = [Diagnostics.Stopwatch]::StartNew() }
    } catch {
        Close-WarmIdentity $handle
        return
    }
}

function Close-WarmWatch($watch) {
    if ($watch) {
        $watch.Pulse.Dispose()
        Close-WarmIdentity $watch.Handle
    }
}

function Update-WarmWatch($watch) {
    if (!$watch -or $watch.Handle.Process.HasExited) { return $false }
    if ($watch.Pulse.WaitOne(0)) { $watch.Last.Restart() }
    if ($watch.Last.ElapsedMilliseconds -ge 8000 -and (Stop-PinnedWarmHelper $watch.Handle)) {
        return $false
    }
    return $true
}

function Test-WarmLease($record, [string]$leasePath) {
    return $record.Count -eq 6 -and $record[0] -ceq 'warm-v1' -and
        $record[1] -cmatch '\A[0-9a-f]{32}\z' -and $record[2] -cmatch '\A[0-9a-f]{32}\z' -and
        [IO.Path]::GetFileName($leasePath) -ceq ('r-' + $record[2]) -and
        (Test-WarmIdentityShape $record[3..5]) -and
        (Get-WarmGeneration $record[5]) -ceq $record[1]
}

function Test-WarmLeaseManifest($record, [string]$leasePath) {
    $shard = [IO.Path]::GetDirectoryName($leasePath)
    $session = [IO.Path]::GetDirectoryName($shard)
    if ([IO.Path]::GetFileName($shard) -cne $record[2].Substring(0, 2)) { return $false }
    $manifest = @(Get-WarmManifest (Join-Path $session "dead-$($record[1])"))
    if ($manifest.Count -ne 3) { $manifest = @(Get-WarmManifest (Join-Path $session 'warm')) }
    return ($manifest -join "`n") -ceq ($record[3..5] -join "`n")
}

function Get-WarmSidecarState([string]$sidecar) {
    if (![IO.File]::Exists($sidecar)) { return 'gone' }
    $child = @(Read-Record $sidecar)
    if ($child.Count -ne 4 -or $child[0] -cnotmatch '\A[1-9][0-9]{0,9}\z' -or
        [long]$child[0] -gt [int]::MaxValue -or $child[1] -cnotmatch '\A[0-9]{1,20}\z' -or
        $child[2] -cnotmatch '\Asha256:[0-9a-f]{64}\z' -or $child[3] -cne 'job') { return 'held' }
    return Get-ProcessState ([int]$child[0]) $child[1]
}

function Reap-WarmLease($record, [string]$leasePath) {
    if (!(Test-WarmLeaseManifest $record $leasePath)) { return $false }
    # Only the session fence and watchdog can act on a shared helper.
    $status = Get-ProcessState ([int]$record[3]) $record[4]
    if ($status -notin @('gone', 'reused')) { return $false }
    if ((Get-WarmSidecarState ($leasePath + '.child')) -ne 'gone') { return $false }
    Remove-LeaseFiles $leasePath
    return $true
}

function Test-HeldLease([string]$path) {
    $record = @(Read-Record $path)
    if ($record.Count -eq 0) { return $false }
    if ($record.Count -eq 3) {
        if (!(Test-WarmIdentityShape $record)) { return $true }
        return (Get-ProcessState ([int]$record[0]) $record[1]) -eq 'same' -and
            (Test-Identity $record) -eq $false
    }
    if (!(Test-WarmLease $record $path) -and $record.Count -ne 0) { return $true }
    if (!(Test-WarmLeaseManifest $record $path)) { return $true }
    return (Get-WarmSidecarState ($path + '.child')) -in @('held', 'reused')
}

function Test-WarmOwnerDead([string]$session, $owner) {
    if (!(Test-WarmIdentityShape $owner)) { return $false }
    if ((Get-ProcessState ([int]$owner[0]) $owner[1]) -in @('gone', 'reused')) { return $true }
    # A wedged guardian may remain alive after its BEAM and the control pipe are gone.
    $hostRecord = @(Read-Record (Join-Path $session 'host'))
    return $hostRecord.Count -eq 2 -and $hostRecord[0] -cmatch '\A[1-9][0-9]{0,9}\z' -and
        [long]$hostRecord[0] -le [int]::MaxValue -and $hostRecord[1] -cmatch '\A[0-9]{1,20}\z' -and
        (Get-ProcessState ([int]$hostRecord[0]) $hostRecord[1]) -in @('gone', 'reused')
}

function Write-WarmHost([string]$session) {
    $hostProcess = [Diagnostics.Process]::GetProcessById([int]$env:AB_PROCESS_NODE_PID)
    try {
        $null = $hostProcess.Handle
        $record = "$($hostProcess.Id)`n$($hostProcess.StartTime.ToUniversalTime().Ticks)`n"
        Write-NativeRecord (Join-Path $session 'host') $record
    } finally { $hostProcess.Dispose() }
}
