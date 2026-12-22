param([int]$Port, [string]$Token)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$utf8 = [System.Text.UTF8Encoding]::new($false, $false)

# Emit Win32 Job Object P/Invoke once into this AppDomain (works on both pwsh 7+ Core and WinPS 5.1).
$asmName = [Reflection.AssemblyName]::new('ABWinDaemonJobApi')
if ($PSVersionTable.PSEdition -eq 'Core') {
    $asm = [Reflection.Emit.AssemblyBuilder]::DefineDynamicAssembly($asmName, [Reflection.Emit.AssemblyBuilderAccess]::Run)
} else {
    $asm = [AppDomain]::CurrentDomain.DefineDynamicAssembly($asmName, [Reflection.Emit.AssemblyBuilderAccess]::Run)
}
$mod = $asm.DefineDynamicModule('ABWinDaemonJobApi')
$tb = $mod.DefineType('ABWinDaemonNativeJob', [Reflection.TypeAttributes]'Public, Abstract, Sealed')
$attrs = [Reflection.MethodAttributes]'Public, Static, PinvokeImpl'
$call = [Runtime.InteropServices.CallingConvention]::Winapi
$cs = [Runtime.InteropServices.CharSet]::Unicode
foreach ($d in @(
    @('CreateJobObjectW', [IntPtr], [Type[]]@([IntPtr], [IntPtr])),
    @('SetInformationJobObject', [bool], [Type[]]@([IntPtr], [int], [IntPtr], [uint32])),
    @('QueryInformationJobObject', [bool], [Type[]]@([IntPtr], [int], [IntPtr], [uint32], [IntPtr])),
    @('AssignProcessToJobObject', [bool], [Type[]]@([IntPtr], [IntPtr])),
    @('TerminateJobObject', [bool], [Type[]]@([IntPtr], [uint32])),
    @('CloseHandle', [bool], [Type[]]@([IntPtr]))
)) {
    $mb = $tb.DefinePInvokeMethod($d[0], 'kernel32.dll', $attrs, [Reflection.CallingConventions]::Standard, $d[1], [Type[]]$d[2], $call, $cs)
    $mb.SetImplementationFlags($mb.GetMethodImplementationFlags() -bor [Reflection.MethodImplAttributes]::PreserveSig)
}
$jobApi = $tb.CreateType()

$cleanEnvAllowList = @(
    'PATH', 'SYSTEMROOT', 'COMSPEC', 'PATHEXT', 'TEMP', 'TMP',
    'HOME', 'USERPROFILE', 'LANG', 'LC_ALL',
    'SystemDrive', 'windir', 'ProgramData', 'ProgramFiles',
    'ProgramFiles(x86)', 'CommonProgramFiles', 'CommonProgramFiles(x86)',
    'APPDATA', 'LOCALAPPDATA',
    'USERDOMAIN', 'USERNAME', 'HOMEDRIVE', 'HOMEPATH', 'OS',
    'NUMBER_OF_PROCESSORS', 'PROCESSOR_ARCHITECTURE',
    'CARGO_HOME', 'RUSTUP_HOME', 'GOPATH', 'GOMODCACHE', 'GOCACHE', 'GOROOT',
    'VIRTUAL_ENV', 'CONDA_PREFIX', 'UV_CACHE_DIR',
    'NODE_PATH', 'NPM_CONFIG_CACHE', 'PNPM_HOME',
    'MIX_HOME', 'HEX_HOME', 'JAVA_HOME', 'MAVEN_HOME', 'GRADLE_USER_HOME',
    'DOTNET_ROOT',
    'VCINSTALLDIR', 'VCToolsInstallDir', 'WindowsSdkDir', 'INCLUDE', 'LIB', 'LIBPATH'
)

$client = [Net.Sockets.TcpClient]::new()
$client.NoDelay = $true
$client.Connect('127.0.0.1', $Port)
$net = $client.GetStream()
$writeLock = [Threading.SemaphoreSlim]::new(1, 1)

# Authenticate
$hello = $utf8.GetBytes($Token + "`n")
$net.Write($hello, 0, $hello.Length)
$net.Flush()

$jobs = [Collections.Concurrent.ConcurrentDictionary[string, object]]::new()

# Pre-opened RunspacePool so up to 32 concurrent jobs run in parallel with zero spawn overhead.
$pool = [Management.Automation.Runspaces.RunspaceFactory]::CreateRunspacePool(2, 32)
$pool.ThreadOptions = [Management.Automation.Runspaces.PSThreadOptions]::ReuseThread
$pool.Open()

$workerScript = @'
    param($jobId, $specJson, $netStream, $writeLock, $jobsDict, $jobApiType, $allowList, $entry)

    function Send-Frame($ns, $lk, [string]$jid, [byte]$t, [byte[]]$pl) {
        $idBytes = [Text.Encoding]::ASCII.GetBytes($jid)
        $len = if ($null -eq $pl) { 0 } else { $pl.Length }
        $hdr = [byte[]]::new(37)
        [Buffer]::BlockCopy($idBytes, 0, $hdr, 0, 32)
        $hdr[32] = $t
        $hdr[33] = [byte](($len -shr 24) -band 0xFF)
        $hdr[34] = [byte](($len -shr 16) -band 0xFF)
        $hdr[35] = [byte](($len -shr 8) -band 0xFF)
        $hdr[36] = [byte]($len -band 0xFF)
        $lk.Wait()
        try {
            $ns.Write($hdr, 0, 37)
            if ($len -gt 0) {
                $ns.Write($pl, 0, $len)
            }
        } finally {
            [void]$lk.Release()
        }
    }

    function Format-Arg([AllowEmptyString()][string]$v) {
        if ($v.Length -gt 0 -and $v -notmatch '[\s"]') { return $v }
        $v = [regex]::Replace($v, '(\\*)"', '$1$1\"')
        $v = [regex]::Replace($v, '(\\+)$', '$1$1')
        return '"' + $v + '"'
    }

    function Set-JobKillOnClose([IntPtr]$h, [int]$flags) {
        $sz = if ([IntPtr]::Size -eq 8) { 144 } else { 112 }
        $buf = [Runtime.InteropServices.Marshal]::AllocHGlobal($sz)
        try {
            [Runtime.InteropServices.Marshal]::Copy([byte[]]::new($sz), 0, $buf, $sz)
            [Runtime.InteropServices.Marshal]::WriteInt32($buf, 16, $flags)
            return $jobApiType::SetInformationJobObject($h, 9, $buf, [uint32]$sz)
        } finally {
            [Runtime.InteropServices.Marshal]::FreeHGlobal($buf)
        }
    }

    function Get-JobActive([IntPtr]$h) {
        $sz = 48
        $buf = [Runtime.InteropServices.Marshal]::AllocHGlobal($sz)
        try {
            [Runtime.InteropServices.Marshal]::Copy([byte[]]::new($sz), 0, $buf, $sz)
            if ($jobApiType::QueryInformationJobObject($h, 1, $buf, [uint32]$sz, [IntPtr]::Zero)) {
                return [Runtime.InteropServices.Marshal]::ReadInt32($buf, 40)
            }
            return -1
        } finally {
            [Runtime.InteropServices.Marshal]::FreeHGlobal($buf)
        }
    }

    $spec = $specJson | ConvertFrom-Json
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = [string]$spec.exe
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    if ($spec.args -and $spec.args.Count -gt 0) {
        $formatted = foreach ($a in $spec.args) { Format-Arg ([string]$a) }
        $psi.Arguments = $formatted -join ' '
    }
    if ($spec.cwd -and ([string]$spec.cwd).Length -gt 0) {
        $psi.WorkingDirectory = [string]$spec.cwd
    }
    if ([string]$spec.env_mode -ceq 'clean') {
        $kept = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($name in $allowList) {
            $val = [Environment]::GetEnvironmentVariable($name)
            if ($null -ne $val) { $kept[$name] = $val }
        }
        $psi.Environment.Clear()
        foreach ($e in $kept.GetEnumerator()) { $psi.Environment[$e.Key] = $e.Value }
    }
    if ($spec.env) {
        foreach ($pair in $spec.env) {
            $psi.Environment[[string]$pair[0]] = [string]$pair[1]
        }
    }

    $jobHandle = [IntPtr]::Zero
    $child = $null
    $cancelEvent = $entry.CancelEvent
    $stdinQueue = $entry.StdinQueue
    $stdinSignal = $entry.StdinSignal

    try {
        if ($entry.Cancelled -or $cancelEvent.IsSet) {
            Send-Frame $netStream $writeLock $jobId 15 ([byte[]]::new(0))
            return
        }

        $jobHandle = $jobApiType::CreateJobObjectW([IntPtr]::Zero, [IntPtr]::Zero)
        if ($jobHandle -ne [IntPtr]::Zero) {
            if (!(Set-JobKillOnClose $jobHandle 0x2000)) {
                [void]$jobApiType::CloseHandle($jobHandle)
                $jobHandle = [IntPtr]::Zero
            }
        }
        $entry.JobHandle = $jobHandle

        if ($entry.Cancelled -or $cancelEvent.IsSet) {
            Send-Frame $netStream $writeLock $jobId 15 ([byte[]]::new(0))
            return
        }

        try {
            $child = [Diagnostics.Process]::Start($psi)
        } catch {
            Send-Frame $netStream $writeLock $jobId 13 ([byte[]]::new(0))
            return
        }

        if ($jobHandle -ne [IntPtr]::Zero) {
            try { [void]$jobApiType::AssignProcessToJobObject($jobHandle, $child.Handle) } catch {}
        }

        if ($entry.Cancelled -or $cancelEvent.IsSet) {
            if ($jobHandle -ne [IntPtr]::Zero) {
                [void]$jobApiType::TerminateJobObject($jobHandle, 1)
            } elseif (!$child.HasExited) {
                try { $child.Kill($true) } catch { try { $child.Kill() } catch {} }
            }
            try { [void]$child.WaitForExit(500) } catch {}
            Send-Frame $netStream $writeLock $jobId 15 ([byte[]]::new(0))
            return
        }

        if ($spec.stdin_close -eq $true) {
            try { $child.StandardInput.Close() } catch {}
        }

        Send-Frame $netStream $writeLock $jobId 10 ([byte[]]::new(0))

        $stdinRaw = if ($spec.stdin_close -ne $true) { $child.StandardInput.BaseStream } else { $null }
        $stdinPipe = $null
        if ($stdinRaw) {
            $pipeHandle = [Microsoft.Win32.SafeHandles.SafePipeHandle]::new($stdinRaw.SafeFileHandle.DangerousGetHandle(), $false)
            $stdinPipe = [IO.Pipes.AnonymousPipeClientStream]::new([IO.Pipes.PipeDirection]::Out, $pipeHandle)
        }
        $sources = @($child.StandardOutput.BaseStream, $child.StandardError.BaseStream)
        $buffers = @([byte[]]::new(8192), [byte[]]::new(8192))
        $reads = @($sources[0].ReadAsync($buffers[0], 0, 8192), $sources[1].ReadAsync($buffers[1], 0, 8192))
        $postExitClock = $null

        while ($reads[0] -or $reads[1] -or !$child.HasExited) {
            if ($entry.Cancelled -or $cancelEvent.IsSet) {
                if ($jobHandle -ne [IntPtr]::Zero) {
                    [void]$jobApiType::TerminateJobObject($jobHandle, 1)
                } elseif (!$child.HasExited) {
                    try { $child.Kill($true) } catch { try { $child.Kill() } catch {} }
                }
                try { [void]$child.WaitForExit(500) } catch {}
                Send-Frame $netStream $writeLock $jobId 15 ([byte[]]::new(0))
                return
            }

            if ($stdinSignal.IsSet) {
                $stdinSignal.Reset()
                $item = $null
                while ($stdinQueue.TryDequeue([ref]$item)) {
                    if ($null -eq $item) {
                        if ($stdinPipe) { try { $stdinPipe.Dispose() } catch {}; $stdinPipe = $null }
                        if ($stdinRaw) { try { $stdinRaw.Dispose() } catch {}; $stdinRaw = $null }
                    } elseif ($null -eq $stdinPipe) {
                        Send-Frame $netStream $writeLock $jobId 16 ([byte[]]::new(0))
                    } else {
                        try {
                            $stdinPipe.Write($item, 0, $item.Length)
                            $stdinPipe.Flush()
                            Send-Frame $netStream $writeLock $jobId 14 ([byte[]]::new(0))
                        } catch {
                            try { $stdinPipe.Dispose() } catch {}; $stdinPipe = $null
                            if ($stdinRaw) { try { $stdinRaw.Dispose() } catch {}; $stdinRaw = $null }
                            Send-Frame $netStream $writeLock $jobId 16 ([byte[]]::new(0))
                        }
                    }
                }
            }

            $progressed = $false
            for ($i = 0; $i -lt 2; $i++) {
                if ($reads[$i] -and $reads[$i].IsCompleted) {
                    $progressed = $true
                    $count = 0
                    try { $count = $reads[$i].GetAwaiter().GetResult() } catch { $count = 0 }
                    if ($count -gt 0) {
                        $chunk = [byte[]]::new($count)
                        [Buffer]::BlockCopy($buffers[$i], 0, $chunk, 0, $count)
                        Send-Frame $netStream $writeLock $jobId 11 $chunk
                        $reads[$i] = $sources[$i].ReadAsync($buffers[$i], 0, 8192)
                        if ($postExitClock) { $postExitClock.Restart() }
                    } else {
                        $reads[$i] = $null
                    }
                }
            }

            if ($child.HasExited) {
                if (!$postExitClock) { $postExitClock = [Diagnostics.Stopwatch]::StartNew() }
                if ($postExitClock.ElapsedMilliseconds -ge 100 -and ($reads[0] -or $reads[1])) {
                    $reads[0] = $null
                    $reads[1] = $null
                }
            }

            if (!$progressed -and ($reads[0] -or $reads[1] -or !$child.HasExited)) {
                $active = @()
                if ($reads[0]) { $active += $reads[0] }
                if ($reads[1]) { $active += $reads[1] }
                if ($active.Count -gt 0) {
                    [void][Threading.Tasks.Task]::WaitAny([Threading.Tasks.Task[]]$active, 10)
                } else {
                    [void]$child.WaitForExit(10)
                }
            }
        }

        if ($jobHandle -ne [IntPtr]::Zero) {
            $activeProcs = Get-JobActive $jobHandle
            if ($activeProcs -gt 0) {
                [void]$jobApiType::TerminateJobObject($jobHandle, 1)
            }
        }

        $code = [BitConverter]::ToUInt32([BitConverter]::GetBytes([int]$child.ExitCode), 0)
        $codeBytes = [byte[]]@(
            [byte](($code -shr 24) -band 0xFF),
            [byte](($code -shr 16) -band 0xFF),
            [byte](($code -shr 8) -band 0xFF),
            [byte]($code -band 0xFF)
        )
        Send-Frame $netStream $writeLock $jobId 12 $codeBytes
    } finally {
        if ($stdinPipe) { try { $stdinPipe.Dispose() } catch {} }
        if ($stdinRaw) { try { $stdinRaw.Dispose() } catch {} }
        $removed = $null
        [void]$jobsDict.TryRemove($jobId, [ref]$removed)
        if ($jobHandle -ne [IntPtr]::Zero) {
            try { [void](Set-JobKillOnClose $jobHandle 0) } catch {}
            [void]$jobApiType::CloseHandle($jobHandle)
        }
        if ($child) { $child.Dispose() }
        $cancelEvent.Dispose()
        $stdinSignal.Dispose()
    }
'@

function Read-Exact($stream, [int]$count) {
    $buf = [byte[]]::new($count)
    $offset = 0
    while ($offset -lt $count) {
        $n = $stream.Read($buf, $offset, $count - $offset)
        if ($n -le 0) { return $null }
        $offset += $n
    }
    return $buf
}

$activePs = [Collections.Generic.List[object]]::new()

try {
    [Console]::Write("DAEMON_READY`n")
    [Console]::Out.Flush()

    while ($true) {
        $hdr = Read-Exact $net 37
        if ($null -eq $hdr) { break }
        $jobId = [Text.Encoding]::ASCII.GetString($hdr, 0, 32)
        $type = $hdr[32]
        $len = ([int]$hdr[33] -shl 24) -bor ([int]$hdr[34] -shl 16) -bor ([int]$hdr[35] -shl 8) -bor [int]$hdr[36]
        $payload = if ($len -gt 0) { Read-Exact $net $len } else { $null }
        if ($len -gt 0 -and $null -eq $payload) { break }

        # Reap completed PowerShell async handles periodically
        for ($k = $activePs.Count - 1; $k -ge 0; $k--) {
            if ($activePs[$k].Handle.IsCompleted) {
                try { $activePs[$k].Ps.EndInvoke($activePs[$k].Handle) } catch {}
                $activePs[$k].Ps.Dispose()
                $activePs.RemoveAt($k)
            }
        }

        switch ($type) {
            1 {
                $specJson = $utf8.GetString($payload)
                $entry = @{
                    JobHandle = [IntPtr]::Zero
                    CancelEvent = [Threading.ManualResetEventSlim]::new($false)
                    Cancelled = $false
                    StdinQueue = [Collections.Concurrent.ConcurrentQueue[object]]::new()
                    StdinSignal = [Threading.ManualResetEventSlim]::new($false)
                }
                $jobs[$jobId] = $entry

                $ps = [PowerShell]::Create()
                $ps.RunspacePool = $pool
                [void]$ps.AddScript($workerScript).
                    AddArgument($jobId).
                    AddArgument($specJson).
                    AddArgument($net).
                    AddArgument($writeLock).
                    AddArgument($jobs).
                    AddArgument($jobApi).
                    AddArgument($cleanEnvAllowList).
                    AddArgument($entry)
                $handle = $ps.BeginInvoke()
                $activePs.Add(@{ Ps = $ps; Handle = $handle })
            }
            2 {
                $entry = $null
                if ($jobs.TryGetValue($jobId, [ref]$entry)) {
                    $entry.StdinQueue.Enqueue($payload)
                    $entry.StdinSignal.Set()
                }
            }
            3 {
                $entry = $null
                if ($jobs.TryGetValue($jobId, [ref]$entry)) {
                    $entry.StdinQueue.Enqueue($null)
                    $entry.StdinSignal.Set()
                }
            }
            4 {
                $entry = $null
                if ($jobs.TryGetValue($jobId, [ref]$entry)) {
                    $entry.Cancelled = $true
                    $entry.CancelEvent.Set()
                    if ($entry.JobHandle -ne [IntPtr]::Zero) {
                        try { [void]$jobApi::TerminateJobObject($entry.JobHandle, 1) } catch {}
                    }
                }
            }
        }
    }
} finally {
    # BEAM disconnected or daemon shutting down: terminate every active job immediately.
    if ($jobs) {
        foreach ($kv in $jobs.GetEnumerator()) {
            $entry = $kv.Value
            $entry.Cancelled = $true
            try { $entry.CancelEvent.Set() } catch {}
            if ($entry.JobHandle -ne [IntPtr]::Zero) {
                try { [void]$jobApi::TerminateJobObject($entry.JobHandle, 1) } catch {}
            }
        }
    }
    if ($activePs) {
        foreach ($item in $activePs) {
            try { $item.Ps.Dispose() } catch {}
        }
    }
    if ($pool) { try { $pool.Close(); $pool.Dispose() } catch {} }
    if ($client) { try { $client.Dispose() } catch {} }
    if ($writeLock) { try { $writeLock.Dispose() } catch {} }
}
