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

function Stop-Tree([int]$ProcessId, [int]$timeoutMs = 3000) {
    if ($timeoutMs -le 0) { return $false }
    $killer = [Diagnostics.ProcessStartInfo]::new($taskkill, "/T /F /PID $ProcessId")
    $killer.UseShellExecute = $false
    $killer.CreateNoWindow = $true
    $killer.RedirectStandardOutput = $true
    $killer.RedirectStandardError = $true
    $proc = [Diagnostics.Process]::Start($killer)
    try {
        [void]$proc.StandardOutput.BaseStream.CopyToAsync([IO.Stream]::Null)
        [void]$proc.StandardError.BaseStream.CopyToAsync([IO.Stream]::Null)
        if (!$proc.WaitForExit($timeoutMs)) {
            $proc.Kill()
            return $false
        }
        return $proc.ExitCode -eq 0
    } finally {
        $proc.Dispose()
    }
}

function Stop-VerifiedLease($record, [int]$timeoutMs = 3000) {
    $processId = 0
    if ($timeoutMs -le 0 -or $record.Count -ne 3 -or $record[0] -notmatch '^[1-9][0-9]{0,9}$' -or
        ![int]::TryParse($record[0], [ref]$processId) -or $processId -le 1) { return $false }
    $witness = $null
    $proc = $null
    try {
        $witness = [Threading.EventWaitHandle]::OpenExisting((Get-WitnessName $record))
        $proc = Get-Process -Id $processId -ErrorAction Stop
        # Accessing .Handle opens and caches a native OS process handle until
        # $proc.Dispose(), pinning $processId in the kernel against PID reuse.
        $null = $proc.Handle
        if ($proc.HasExited) { return $false }
        if ($proc.StartTime.ToUniversalTime().Ticks.ToString() -cne $record[1]) { return $false }
        if (!(Stop-Tree $processId ([Math]::Min(3000, $timeoutMs)))) { return $false }
        return $proc.WaitForExit([Math]::Min(1000, [Math]::Max(1, $timeoutMs)))
    } catch {
        return $false
    } finally {
        if ($proc) { $proc.Dispose() }
        if ($witness) { $witness.Dispose() }
    }
}

if (-not (Get-Variable -Name jobApi -Scope Script -ErrorAction SilentlyContinue)) {
    $script:jobApi = $null
}
if (-not (Get-Variable -Name activeLaunchJob -Scope Script -ErrorAction SilentlyContinue)) {
    $script:activeLaunchJob = [IntPtr]::Zero
}
if (-not (Get-Variable -Name childJob -Scope Script -ErrorAction SilentlyContinue)) {
    $script:childJob = [IntPtr]::Zero
}

function Get-Sha256Hex([string]$value) {
    $hash = [Security.Cryptography.SHA256]::Create()
    try {
        $digest = $hash.ComputeHash($utf8.GetBytes($value))
        return [BitConverter]::ToString($digest).Replace('-', '').ToLowerInvariant()
    } finally {
        $hash.Dispose()
    }
}

function Get-ExpectedCommandLine([string]$fileName, [AllowEmptyString()][string]$arguments = '') {
    # Matches .NET Framework Process.BuildCommandLine so Win32_Process.CommandLine verifies verbatim.
    $trimmed = $fileName.Trim()
    $quoted = if ($trimmed.Length -ge 2 -and $trimmed.StartsWith('"') -and $trimmed.EndsWith('"')) {
        $trimmed
    } else {
        '"' + $trimmed + '"'
    }
    if ([string]::IsNullOrEmpty($arguments)) { return $quoted }
    return $quoted + ' ' + $arguments
}

function Get-JobApi {
    if ($script:jobApi) { return $script:jobApi }
    $asmName = [Reflection.AssemblyName]::new('ABProcessJobApi')
    if ($PSVersionTable.PSEdition -eq 'Core') {
        $asm = [Reflection.Emit.AssemblyBuilder]::DefineDynamicAssembly(
            $asmName, [Reflection.Emit.AssemblyBuilderAccess]::Run
        )
    } else {
        $asm = [AppDomain]::CurrentDomain.DefineDynamicAssembly(
            $asmName, [Reflection.Emit.AssemblyBuilderAccess]::Run
        )
    }
    $mod = $asm.DefineDynamicModule('ABProcessJobApi')
    $tb = $mod.DefineType(
        'ABProcessNativeJob', [Reflection.TypeAttributes]'Public, Abstract, Sealed'
    )
    $attrs = [Reflection.MethodAttributes]'Public, Static, PinvokeImpl'
    $call = [Runtime.InteropServices.CallingConvention]::Winapi
    $charset = [Runtime.InteropServices.CharSet]::Unicode

    $defs = @(
        @('CreateJobObjectW', [IntPtr], [Type[]]@([IntPtr], [IntPtr])),
        @('SetInformationJobObject', [bool], [Type[]]@([IntPtr], [int], [IntPtr], [uint32])),
        @('QueryInformationJobObject', [bool], [Type[]]@([IntPtr], [int], [IntPtr], [uint32], [IntPtr])),
        @('AssignProcessToJobObject', [bool], [Type[]]@([IntPtr], [IntPtr])),
        @('TerminateJobObject', [bool], [Type[]]@([IntPtr], [uint32])),
        @('CloseHandle', [bool], [Type[]]@([IntPtr]))
    )
    foreach ($def in $defs) {
        $mb = $tb.DefinePInvokeMethod(
            $def[0], 'kernel32.dll', $attrs,
            [Reflection.CallingConventions]::Standard, $def[1], [Type[]]$def[2], $call, $charset
        )
        $mb.SetImplementationFlags(
            $mb.GetMethodImplementationFlags() -bor [Reflection.MethodImplAttributes]::PreserveSig
        )
    }
    $script:jobApi = $tb.CreateType()
    return $script:jobApi
}

function Set-JobLimits([IntPtr]$jobHandle, [int]$limitFlags) {
    $api = Get-JobApi
    # JOBOBJECT_EXTENDED_LIMIT_INFORMATION is 144 bytes on x64 and 112 bytes on x86;
    # BasicLimitInformation.LimitFlags sits at offset 16 on both architectures.
    $size = if ([IntPtr]::Size -eq 8) { 144 } else { 112 }
    $buf = [Runtime.InteropServices.Marshal]::AllocHGlobal($size)
    try {
        $zeros = [byte[]]::new($size)
        [Runtime.InteropServices.Marshal]::Copy($zeros, 0, $buf, $size)
        [Runtime.InteropServices.Marshal]::WriteInt32($buf, 16, $limitFlags)
        return $api::SetInformationJobObject($jobHandle, 9, $buf, [uint32]$size)
    } finally {
        [Runtime.InteropServices.Marshal]::FreeHGlobal($buf)
    }
}

function Test-JobObjectSupport {
    $api = $null
    $jobHandle = [IntPtr]::Zero
    $cur = $null
    try {
        $api = Get-JobApi
        $jobHandle = $api::CreateJobObjectW([IntPtr]::Zero, [IntPtr]::Zero)
        if ($jobHandle -eq [IntPtr]::Zero) { return $false }
        if (!(Set-JobLimits $jobHandle 0x2000)) { return $false }
        $cur = [Diagnostics.Process]::GetCurrentProcess()
        if (!$api::AssignProcessToJobObject($jobHandle, $cur.Handle)) { return $false }
        if (!(Set-JobLimits $jobHandle 0)) { return $false }
        return $true
    } catch {
        return $false
    } finally {
        if ($cur) { $cur.Dispose() }
        if ($api -and $jobHandle -ne [IntPtr]::Zero) {
            try { [void](Set-JobLimits $jobHandle 0) } catch {}
            [void]$api::CloseHandle($jobHandle)
        }
    }
}

function Enter-LaunchJob {
    $api = Get-JobApi
    $jobHandle = $api::CreateJobObjectW([IntPtr]::Zero, [IntPtr]::Zero)
    if ($jobHandle -eq [IntPtr]::Zero) { throw 'CreateJobObjectW failed' }
    $cur = [Diagnostics.Process]::GetCurrentProcess()
    try {
        # 0x2000 = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE. Keeping the helper in this job
        # until cleanup writes .done ensures the kernel kills the target and all
        # descendants if the helper dies during launch, execution, or cleanup.
        if (!(Set-JobLimits $jobHandle 0x2000)) { throw 'SetInformationJobObject failed' }
        if (!$api::AssignProcessToJobObject($jobHandle, $cur.Handle)) {
            throw 'AssignProcessToJobObject failed'
        }
        return $jobHandle
    } catch {
        [void]$api::CloseHandle($jobHandle)
        throw
    } finally {
        $cur.Dispose()
    }
}

function Release-LaunchJob([IntPtr]$jobHandle) {
    if ($jobHandle -eq [IntPtr]::Zero) { return }
    $api = Get-JobApi
    if (!(Set-JobLimits $jobHandle 0)) { throw 'SetInformationJobObject clear failed' }
    [void]$api::CloseHandle($jobHandle)
}

function Enter-ChildJob($child) {
    # Assign only the target child to a nested KILL_ON_JOB_CLOSE Job Object so
    # cancellation can call TerminateJobObject (<10ms kernel tree kill) without
    # killing this worker process before it writes .done (#150).
    $api = Get-JobApi
    $jobHandle = $api::CreateJobObjectW([IntPtr]::Zero, [IntPtr]::Zero)
    if ($jobHandle -eq [IntPtr]::Zero) { return [IntPtr]::Zero }
    try {
        if (!(Set-JobLimits $jobHandle 0x2000)) {
            [void]$api::CloseHandle($jobHandle)
            return [IntPtr]::Zero
        }
        if (!$api::AssignProcessToJobObject($jobHandle, $child.Handle)) {
            [void]$api::CloseHandle($jobHandle)
            return [IntPtr]::Zero
        }
        return $jobHandle
    } catch {
        [void]$api::CloseHandle($jobHandle)
        return [IntPtr]::Zero
    }
}

function Release-ChildJob([IntPtr]$jobHandle) {
    if ($jobHandle -eq [IntPtr]::Zero) { return }
    $api = Get-JobApi
    try { [void](Set-JobLimits $jobHandle 0) } catch {}
    [void]$api::CloseHandle($jobHandle)
}

function Stop-ChildJob([IntPtr]$jobHandle, $child, [int]$waitMs = 500) {
    if ($jobHandle -eq [IntPtr]::Zero) { return $false }
    $api = Get-JobApi
    try {
        if (!$api::TerminateJobObject($jobHandle, 1)) { return $false }
        if ($child -and !$child.HasExited) {
            [void]$child.WaitForExit($waitMs)
        }
        $deadline = [Diagnostics.Stopwatch]::StartNew()
        while ($deadline.ElapsedMilliseconds -lt $waitMs) {
            $active = Get-JobActiveProcesses $jobHandle
            if ($active -eq 0) { return $true }
            Start-Sleep -Milliseconds 10
        }
        return (Get-JobActiveProcesses $jobHandle) -eq 0
    } catch {
        return $false
    }
}

function Get-JobActiveProcesses([IntPtr]$jobHandle) {
    if ($jobHandle -eq [IntPtr]::Zero) { return -1 }
    $api = Get-JobApi
    # JOBOBJECT_BASIC_ACCOUNTING_INFORMATION (class 1) is 48 bytes; ActiveProcesses sits at offset 40.
    $size = 48
    $buf = [Runtime.InteropServices.Marshal]::AllocHGlobal($size)
    try {
        $zeros = [byte[]]::new($size)
        [Runtime.InteropServices.Marshal]::Copy($zeros, 0, $buf, $size)
        if ($api::QueryInformationJobObject($jobHandle, 1, $buf, [uint32]$size, [IntPtr]::Zero)) {
            return [Runtime.InteropServices.Marshal]::ReadInt32($buf, 40)
        }
        return -1
    } finally {
        [Runtime.InteropServices.Marshal]::FreeHGlobal($buf)
    }
}

function Test-HelperDead($record) {
    $processId = 0
    if ($record.Count -ne 3 -or $record[0] -notmatch '^[1-9][0-9]{0,9}$' -or
        ![int]::TryParse($record[0], [ref]$processId) -or $processId -le 1) { return $false }
    try {
        $witness = [Threading.EventWaitHandle]::OpenExisting((Get-WitnessName $record))
        $witness.Dispose()
        return $false
    } catch [Threading.WaitHandleCannotBeOpenedException] {
        # Witness closed; verify the helper PID is no longer running with its recorded start time.
    } catch {
        return $false
    }
    $state = Get-ProcessState $processId $record[1]
    return $state -in @('gone', 'reused')
}

function Stop-VerifiedChildRecord([string]$childPath, [int]$budgetMs = 4000, [bool]$allowJobGone = $false) {
    if ($budgetMs -le 0) { return $false }
    $budget = [Diagnostics.Stopwatch]::StartNew()
    $proc = $null
    $isJobBacked = $false
    try {
        $record = @(Read-Record $childPath)
        $processId = 0
        $isJobBacked = $record.Count -eq 4 -and $record[3] -ceq 'job'
        if (($record.Count -ne 3 -and !$isJobBacked) -or
            $record[0] -notmatch '^[1-9][0-9]{0,9}$' -or
            ![int]::TryParse($record[0], [ref]$processId) -or $processId -le 1 -or
            $record[1] -notmatch '^[0-9]{1,20}$' -or
            $record[2] -cnotmatch '^sha256:[0-9a-f]{64}$') {
            return $false
        }
        # Never sweep an already-gone, unpinned parent PID: Windows can reuse it for
        # an unrelated process whose children would pass a creation-time check.
        # When the helper died with KILL_ON_JOB_CLOSE still armed ($allowJobGone and
        # $isJobBacked), the kernel already terminated every process in the job.
        try {
            $proc = Get-Process -Id $processId -ErrorAction Stop
        } catch {
            if ($_.CategoryInfo.Category -eq [Management.Automation.ErrorCategory]::ObjectNotFound) {
                return ($allowJobGone -and $isJobBacked)
            }
            return $false
        }
        $null = $proc.Handle
        if ($proc.StartTime.ToUniversalTime().Ticks.ToString() -cne $record[1]) {
            return ($allowJobGone -and $isJobBacked)
        }
        if (!$proc.HasExited) {
            $remMs = [int]($budgetMs - $budget.ElapsedMilliseconds)
            if ($remMs -lt 1000) { return $false }
            $opSec = [Math]::Min(3, [int][Math]::Floor($remMs / 1000.0))
            $cim = Get-CimInstance Win32_Process -Filter "ProcessId = $processId" -OperationTimeoutSec $opSec -ErrorAction Stop
            if (!$cim -or [string]::IsNullOrEmpty($cim.CommandLine)) {
                if ($proc.HasExited -and $allowJobGone -and $isJobBacked) { return $true }
                return $false
            }
            if (('sha256:' + (Get-Sha256Hex $cim.CommandLine)) -cne $record[2]) {
                return $false
            }
            $remMs = [int]($budgetMs - $budget.ElapsedMilliseconds)
            if ($remMs -le 0) { return $false }
            [void](Stop-Tree $processId ([Math]::Min(3000, $remMs)))
            $remMs = [int]($budgetMs - $budget.ElapsedMilliseconds)
            if (!$proc.WaitForExit([Math]::Max(1, [Math]::Min(1000, $remMs)))) { return $false }
        }
        $remMs = [int]($budgetMs - $budget.ElapsedMilliseconds)
        return Stop-RemainingChildren $proc $remMs
    } catch {
        if ($proc -and $allowJobGone -and $isJobBacked) {
            try { if ($proc.HasExited) { return $true } } catch {}
        }
        return $false
    } finally {
        if ($proc) { $proc.Dispose() }
    }
}

function Write-ChildRecord([string]$lease, $child, [string]$fileName, [AllowEmptyString()][string]$arguments = '') {
    if (!$lease) { return }
    $target = $lease + '.child'
    $stage = Join-Path ([IO.Path]::GetDirectoryName($lease)) ('.ab-write-' + [Guid]::NewGuid().ToString('N'))
    $cmdDigest = 'sha256:' + (Get-Sha256Hex (Get-ExpectedCommandLine $fileName $arguments))
    $lines = @("$($child.Id)", $child.StartTime.ToUniversalTime().Ticks.ToString(), $cmdDigest, 'job')
    $bytes = $utf8.GetBytes(($lines -join "`n") + "`n")
    $delay = 10
    for ($attempt = 0; $attempt -lt 5; $attempt++) {
        try {
            $stream = [IO.FileStream]::new($stage, [IO.FileMode]::CreateNew,
                [IO.FileAccess]::Write, [IO.FileShare]::None)
            try {
                $stream.Write($bytes, 0, $bytes.Length)
                $stream.Flush($true)
            } finally {
                $stream.Dispose()
            }
            [IO.File]::Move($stage, $target)
            return
        } catch {
            try { [IO.File]::Delete($stage) } catch {}
            if ($attempt -eq 4) { throw }
            Start-Sleep -Milliseconds $delay
            $delay = [Math]::Min($delay * 2, 160)
        }
    }
}

function Read-Record([string]$path) {
    $delay = 10
    for ($attempt = 0; $attempt -lt 4; $attempt++) {
        try {
            $file = Get-Item -LiteralPath $path -ErrorAction SilentlyContinue
            if (!$file -or $file.PSIsContainer -or $file.Length -gt 24576 -or
                ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                return $null
            }
            return [IO.File]::ReadAllLines($path, $utf8)
        } catch [IO.FileNotFoundException] {
            return $null
        } catch [IO.DirectoryNotFoundException] {
            return $null
        } catch {
            if ($attempt -eq 3) { throw }
            Start-Sleep -Milliseconds $delay
            $delay = [Math]::Min($delay * 2, 80)
        }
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

function Remove-FileWithRetry([string]$path) {
    $delay = 10
    for ($attempt = 0; $attempt -lt 4; $attempt++) {
        try {
            [IO.File]::Delete($path)
            return
        } catch [IO.DirectoryNotFoundException] {
            return
        } catch {
            if ($attempt -eq 3) { throw }
            Start-Sleep -Milliseconds $delay
            $delay = [Math]::Min($delay * 2, 80)
        }
    }
}

function Remove-LeaseFiles([string]$leasePath) {
    Remove-FileWithRetry ($leasePath + '.child')
    Remove-FileWithRetry $leasePath
    Remove-FileWithRetry ($leasePath + '.done')
    $parent = [IO.Path]::GetDirectoryName($leasePath)
    if ($parent -and ([IO.Path]::GetFileName($parent) -cmatch '^[0-9a-f]{2}$')) {
        try { [IO.Directory]::Delete($parent) } catch [IO.IOException] {} catch [UnauthorizedAccessException] {}
    }
}

function Test-DeadPreChildLease($record, [string]$leasePath) {
    if ($record.Count -ne 3 -or $record[1] -notmatch '^[0-9]{1,20}$') { return $false }
    $leaf = [IO.Path]::GetFileName($leasePath)
    if ($leaf -cnotmatch '^r-([0-9a-f]{32})$') { return $false }
    $jobId = $Matches[1]
    if ($record[2].IndexOf($jobId, [StringComparison]::Ordinal) -lt 0 -and
        $record[2] -cnotmatch 'warm_worker [0-9a-f]{32}') { return $false }
    return Test-HelperDead $record
}

function Reap-SingleLease([string]$leasePath, $budget, [int]$budgetMs) {
    try {
        $leaseExists = [IO.File]::Exists($leasePath)
        $donePath = $leasePath + '.done'
        $childPath = $leasePath + '.child'
        $doneExists = [IO.File]::Exists($donePath)
        $childExists = [IO.File]::Exists($childPath)
        if (!$leaseExists -and !$doneExists -and !$childExists) { return $true }
        if (Test-CleanupReceipt $donePath) {
            Remove-LeaseFiles $leasePath
            return $true
        }
        if (!$leaseExists) {
            if ($childExists) {
                $remMs = if ($budget) { [int]($budgetMs - $budget.ElapsedMilliseconds) } else { 4000 }
                if ($remMs -gt 0 -and (Stop-VerifiedChildRecord $childPath ([Math]::Min(4000, $remMs)) $false)) {
                    Remove-LeaseFiles $leasePath
                    return $true
                }
                return $false
            }
            Remove-FileWithRetry $donePath
            return $true
        }
        $lease = @(Read-Record $leasePath)
        $remMs = if ($budget) { [int]($budgetMs - $budget.ElapsedMilliseconds) } else { 3000 }
        if ($remMs -le 0) { return $false }
        if (Stop-VerifiedLease $lease ([Math]::Min(3000, $remMs))) {
            Remove-LeaseFiles $leasePath
            return $true
        }
        if (Test-CleanupReceipt $donePath) {
            Remove-LeaseFiles $leasePath
            return $true
        }
        if ($childExists) {
            $helperDead = Test-HelperDead $lease
            $remMs = if ($budget) { [int]($budgetMs - $budget.ElapsedMilliseconds) } else { 4000 }
            if ($remMs -gt 0 -and (Stop-VerifiedChildRecord $childPath ([Math]::Min(4000, $remMs)) $helperDead)) {
                Remove-LeaseFiles $leasePath
                return $true
            }
        } elseif (![IO.File]::Exists($donePath) -and ![IO.File]::Exists($childPath)) {
            # Start-Worker enters KILL_ON_JOB_CLOSE before spawning the target and
            # releases it only after writing .done. A lease with neither .child nor
            # .done whose helper is verified gone has no surviving job processes.
            $remMs = if ($budget) { [int]($budgetMs - $budget.ElapsedMilliseconds) } else { 1000 }
            if ($remMs -gt 0 -and (Test-DeadPreChildLease $lease $leasePath)) {
                Remove-LeaseFiles $leasePath
                return $true
            }
        }
        return $false
    } catch {
        return $false
    }
}

$script:sweepCursor = $null
$script:leaseCursors = @{}

function Reap-Session([string]$session, $budget = $null, [int]$budgetMs = 0) {
    $pending = $false
    $shardDirs = @(Get-ChildItem -LiteralPath $session -Directory -Force -ErrorAction SilentlyContinue | Where-Object {
        $_.Name -cmatch '^[0-9a-f]{2}$' -and
        !($_.Attributes -band [IO.FileAttributes]::ReparsePoint)
    } | Sort-Object Name)
    $items = @()
    $items += @(Get-ChildItem -LiteralPath $session -File -Filter 'r-*' -ErrorAction SilentlyContinue | Where-Object {
        $_.Name -cmatch '^r-[0-9a-f]{32}$' -and
        !($_.Attributes -band [IO.FileAttributes]::ReparsePoint)
    })
    foreach ($shard in $shardDirs) {
        $items += @(Get-ChildItem -LiteralPath $shard.FullName -File -Filter 'r-*' -ErrorAction SilentlyContinue | Where-Object {
            $_.Name -cmatch '^r-[0-9a-f]{32}$' -and
            !($_.Attributes -band [IO.FileAttributes]::ReparsePoint)
        })
    }
    $items = @($items | Sort-Object Name)
    if ($items.Count -gt 0) {
        $startIdx = 0
        $cursor = $script:leaseCursors[$session]
        if ($cursor) {
            for ($i = 0; $i -lt $items.Count; $i++) {
                if ($items[$i].Name -cgt $cursor) {
                    $startIdx = $i
                    break
                }
            }
        }
        for ($i = 0; $i -lt $items.Count; $i++) {
            if ($budget -and ($budgetMs - $budget.ElapsedMilliseconds) -le 0) {
                $pending = $true
                break
            }
            $item = $items[($startIdx + $i) % $items.Count]
            $script:leaseCursors[$session] = $item.Name
            try {
                if (!(Reap-SingleLease $item.FullName $budget $budgetMs)) {
                    $pending = $true
                }
            } catch {
                $pending = $true
            }
        }
    }
    if ($pending) {
        [Console]::Write("PENDING`n")
        return $false
    } else {
        $script:leaseCursors.Remove($session)
        foreach ($shard in $shardDirs) {
            foreach ($item in Get-ChildItem -LiteralPath $shard.FullName -File -Force -ErrorAction SilentlyContinue) {
                if ($item.Name -cmatch '^r-[0-9a-f]{32}\.(?:done|child)$|^\.ab-write-' -and
                    !($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                    Remove-FileWithRetry $item.FullName
                }
            }
            try { [IO.Directory]::Delete($shard.FullName) } catch [IO.IOException] {}
        }
        foreach ($item in Get-ChildItem -LiteralPath $session -File -Force -ErrorAction SilentlyContinue) {
            if ($item.Name -cmatch '^r-[0-9a-f]{32}\.(?:done|child)$|^\.ab-write-' -and
                !($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                Remove-FileWithRetry $item.FullName
            }
        }
        Remove-FileWithRetry (Join-Path $session 'owner')
        try { [IO.Directory]::Delete($session) } catch [IO.IOException] {}
        return $true
    }
}

function Sweep-DeadSessions([string]$root, [string]$session, [int]$budgetMs = 8000) {
    $budget = [Diagnostics.Stopwatch]::StartNew()
    $allClean = $true
    foreach ($tracked in @($script:leaseCursors.Keys)) {
        if (![IO.Directory]::Exists($tracked)) {
            $script:leaseCursors.Remove($tracked)
        }
    }
    $dirs = @(Get-ChildItem -LiteralPath $root -Directory -Filter 's-*' | Where-Object {
        $_.Name -match '^s-[0-9a-f]{32}$' -and $_.FullName -ne $session -and
        !($_.Attributes -band [IO.FileAttributes]::ReparsePoint)
    } | Sort-Object Name)
    if ($dirs.Count -eq 0) {
        $script:sweepCursor = $null
        return $true
    }
    $startIdx = 0
    if ($script:sweepCursor) {
        for ($i = 0; $i -lt $dirs.Count; $i++) {
            if ($dirs[$i].Name -cgt $script:sweepCursor) {
                $startIdx = $i
                break
            }
        }
    }
    for ($i = 0; $i -lt $dirs.Count; $i++) {
        if (($budgetMs - $budget.ElapsedMilliseconds) -le 0) {
            $allClean = $false
            [Console]::Write("PENDING`n")
            break
        }
        $dir = $dirs[($startIdx + $i) % $dirs.Count]
        $script:sweepCursor = $dir.Name
        try {
            $old = @(Read-Record (Join-Path $dir.FullName 'owner'))
            if ($old.Count -eq 3) {
                $verified = Test-Identity $old
                if ($verified -eq $false) {
                    if (!(Reap-Session $dir.FullName $budget $budgetMs)) { $allClean = $false }
                } elseif ($null -eq $verified) {
                    $allClean = $false
                    [Console]::Write("PENDING`n")
                }
            }
        } catch {
            $allClean = $false
            [Console]::Write("PENDING`n")
        }
    }
    return $allClean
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

    [void](Sweep-DeadSessions $root $session 8000)
    try {
        if (!(Test-JobObjectSupport)) {
            [Console]::Write("UNAVAILABLE job_object`n")
            return
        }
        [Console]::Write("READY`n")
        while ($null -ne ($cmd = [Console]::In.ReadLine())) {
            if ($cmd -eq 'SWEEP') {
                try {
                    if (Sweep-DeadSessions $root $session 5000) {
                        [Console]::Write("SWEPT`n")
                    }
                } catch {
                    [Console]::Write("PENDING`n")
                }
            } elseif ($cmd -cmatch '^REAP ([0-9a-f]{32})$') {
                $reapId = $Matches[1]
                $shardedLease = Join-Path (Join-Path $session $reapId.Substring(0, 2)) "r-$reapId"
                $flatLease = Join-Path $session "r-$reapId"
                $reapBudget = [Diagnostics.Stopwatch]::StartNew()
                $reaped = $false
                try {
                    $reaped = (Reap-SingleLease $shardedLease $reapBudget 4000) -and
                        (Reap-SingleLease $flatLease $reapBudget 4000)
                } catch {
                    $reaped = $false
                }
                if ($reaped) {
                    [Console]::Write("REAPED $reapId ok`n")
                } else {
                    [Console]::Write("REAPED $reapId pending`n")
                }
            } else {
                break
            }
        }
    } finally {
        [void](Reap-Session $session)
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

function Test-CimRestricted($errorRecord) {
    $cat = $errorRecord.CategoryInfo.Category
    if ($cat -in @(
        [Management.Automation.ErrorCategory]::PermissionDenied,
        [Management.Automation.ErrorCategory]::NotImplemented,
        [Management.Automation.ErrorCategory]::NotInstalled
    )) { return $true }
    $ex = $errorRecord.Exception
    if ($ex -is [Management.Automation.CommandNotFoundException]) { return $true }
    if ($ex -and $ex.PSObject.Properties['NativeErrorCode']) {
        $code = $ex.NativeErrorCode.ToString()
        if ($code -in @('AccessDenied', 'InvalidNamespace', 'InvalidClass', 'NotSupported')) {
            return $true
        }
    }
    return $false
}

function Stop-RemainingChildren($parent, [int]$budgetMs = 4000, [int]$depth = 0) {
    # Require an open native process handle on $parent so the kernel pins
    # $parent.Id against PID reuse across the CIM query and child kills.
    if ($budgetMs -lt 1000 -or $null -eq $parent -or $depth -ge 8) { return $false }
    try {
        $handle = $parent.Handle
        if ($null -eq $handle -or $handle -eq [IntPtr]::Zero) { return $false }
    } catch {
        return $false
    }
    $budget = [Diagnostics.Stopwatch]::StartNew()
    $creation = $parent.StartTime.ToUniversalTime()
    $parentId = [int]$parent.Id
    $parentState = Get-ProcessState $parentId $creation.Ticks.ToString()
    if ($parentState -notin @('gone', 'same')) { return $false }
    $children = $null
    for ($attempt = 0; $attempt -lt 2; $attempt++) {
        $remMs = [int]($budgetMs - $budget.ElapsedMilliseconds)
        if ($remMs -lt 1000) { return $false }
        $opSec = [Math]::Min(3, [int][Math]::Floor($remMs / 1000.0))
        try {
            $children = @(Get-CimInstance Win32_Process -Filter "ParentProcessId = $parentId" -OperationTimeoutSec $opSec -ErrorAction Stop)
            break
        } catch {
            if (Test-CimRestricted $_) {
                # Some Windows environments restrict CIM. Live tree cancellation
                # still uses taskkill, and the late descendant sweep is unavailable.
                return $true
            }
            if ($attempt -eq 1) { return $false }
            Start-Sleep -Milliseconds 50
        }
    }
    if ($children.Count -gt 256) { return $false }
    $clean = $true
    $pinned = @()
    try {
        # Pin every candidate child handle immediately alongside the ParentProcessId
        # query so an earlier sibling's kill cannot open a PID-reuse window on later ones.
        foreach ($child in $children) {
            if (!$child -or !$child.CreationDate -or !$child.CommandLine -or
                $child.CreationDate.ToUniversalTime() -lt $creation) { continue }
            $childId = [int]$child.ProcessId
            $childProc = $null
            try {
                $childProc = Get-Process -Id $childId -ErrorAction Stop
                $null = $childProc.Handle
                if ($childProc.HasExited) {
                    $childProc.Dispose()
                    continue
                }
                try { $null = $childProc.StartTime } catch {}
                $pinned += @{ Row = $child; Proc = $childProc; Id = $childId }
            } catch {
                if ($childProc) { $childProc.Dispose() }
                if ($_.CategoryInfo.Category -eq [Management.Automation.ErrorCategory]::ObjectNotFound) {
                    continue
                }
                $clean = $false
            }
        }

        foreach ($entry in $pinned) {
            $remMs = [int]($budgetMs - $budget.ElapsedMilliseconds)
            if ($remMs -lt 1000) { return $false }
            $child = $entry.Row
            $childProc = $entry.Proc
            $childId = $entry.Id
            try {
                if ($childProc.HasExited) { continue }
                $opSec = [Math]::Min(3, [int][Math]::Floor($remMs / 1000.0))
                $idState = Get-CimIdentityState $child $parentId $opSec
                if ($idState -eq 'match') {
                    $remMs = [int]($budgetMs - $budget.ElapsedMilliseconds)
                    if ($remMs -le 0) { return $false }
                    $killMs = [Math]::Min(3000, $remMs)
                    $killed = Stop-Tree $childId $killMs
                    $remMs = [int]($budgetMs - $budget.ElapsedMilliseconds)
                    $waitMs = [Math]::Max(0, [Math]::Min(500, $remMs))
                    if (!$killed -and !($childProc.WaitForExit($waitMs))) {
                        $clean = $false
                        continue
                    }
                    if (!$childProc.HasExited -and !($childProc.WaitForExit($waitMs))) {
                        $clean = $false
                        continue
                    }
                    # Walk the verified, still-pinned child's own descendants before
                    # certifying clean so deeper subprocesses cannot survive.
                    $remMs = [int]($budgetMs - $budget.ElapsedMilliseconds)
                    if (!(Stop-RemainingChildren $childProc $remMs ($depth + 1))) {
                        $clean = $false
                    }
                } elseif ($idState -eq 'missing') {
                    # Never fall back to a weaker tolerance check or kill an unverified
                    # candidate, and never certify clean while it stays alive. Keep the
                    # lease for retry and leave KILL_ON_JOB_CLOSE armed.
                    if (!$childProc.HasExited) {
                        $clean = $false
                    }
                }
            } catch {
                $clean = $false
            }
        }
    } finally {
        foreach ($entry in $pinned) {
            if ($entry.Proc) { $entry.Proc.Dispose() }
        }
    }
    return $clean
}

function Get-CimIdentityState($child, [int]$parentId, [int]$opSec = 3) {
    $current = Get-CimInstance Win32_Process -Filter "ProcessId = $($child.ProcessId)" -OperationTimeoutSec $opSec -ErrorAction Stop
    if (!$current) { return 'missing' }
    if ([int]$current.ParentProcessId -eq $parentId -and
        $current.CreationDate -eq $child.CreationDate -and
        $current.CommandLine -ceq $child.CommandLine) {
        return 'match'
    }
    return 'mismatch'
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
        try { [IO.File]::Delete($lease + '.child') } catch {}
    } catch {
        # BEAM can still record the receipt after it reads the completion report.
    } finally {
        try { [IO.File]::Delete($stage) } catch {}
    }
}

function Complete-WorkerCleanup([string]$lease, [string]$result) {
    Record-Cleanup $lease $result
    # Release KILL_ON_JOB_CLOSE only after .done is durable (or no lease exists),
    # so clean exit honors detached descendants while any crash/kill reaps the job.
    if ($script:activeLaunchJob -ne [IntPtr]::Zero -and
        (!$lease -or ![IO.File]::Exists($lease) -or (Test-CleanupReceipt ($lease + '.done')))) {
        Release-LaunchJob $script:activeLaunchJob
        $script:activeLaunchJob = [IntPtr]::Zero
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

$script:cleanEnvAllowList = @(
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

function Apply-TargetEnvironment($start, [string]$envMode, $overrides) {
    if ($envMode -ceq 'clean') {
        $kept = [Collections.Generic.Dictionary[string, string]]::new(
            [StringComparer]::OrdinalIgnoreCase
        )
        foreach ($name in $script:cleanEnvAllowList) {
            $val = [Environment]::GetEnvironmentVariable($name)
            if ($null -ne $val) {
                $kept[$name] = $val
            }
        }
        $start.Environment.Clear()
        foreach ($entry in $kept.GetEnumerator()) {
            $start.Environment[$entry.Key] = $entry.Value
        }
    }
    foreach ($pair in $overrides) {
        $start.Environment[$pair[0]] = $pair[1]
    }
}

function Start-Worker {
    $port = [int]$env:AB_PROCESS_PORT
    $token = $env:AB_PROCESS_TOKEN
    $lease = $env:AB_PROCESS_LEASE
    Remove-Item Env:AB_PROCESS_PORT, Env:AB_PROCESS_TOKEN, Env:AB_PROCESS_LEASE -ErrorAction SilentlyContinue
    $control = [Console]::OpenStandardInput()
    Start-WorkerBody $control $port $token $lease
}

function Start-WarmWorker {
    # Pre-emit P/Invoke bindings while idle in the pool so checkout skips
    # PowerShell startup, script parsing, and Reflection.Emit (#153).
    [void](Get-JobApi)
    $control = [Console]::OpenStandardInput()
    [Console]::Write("WARM`n")
    $buf = [IO.MemoryStream]::new()
    try {
        while ($true) {
            $b = $control.ReadByte()
            if ($b -lt 0) { return }
            if ($b -eq 10) { break }
            if ($buf.Length -ge 8192) { exit 125 }
            $buf.WriteByte([byte]$b)
        }
        $line = $utf8.GetString($buf.ToArray()).TrimEnd("`r")
    } finally {
        $buf.Dispose()
    }
    if ($line -cnotmatch '^ASSIGN ([1-9][0-9]{0,4}) ([0-9a-f]{32}) (.+)$') {
        return
    }
    $port = [int]$Matches[1]
    $token = $Matches[2]
    $lease = $Matches[3]
    Start-WorkerBody $control $port $token $lease
}

function Start-WorkerBody($control, [int]$port, [string]$token, [string]$lease) {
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
        $overrides = [Collections.Generic.List[object]]::new()
        for ($i = 0; $i -lt $count; $i++) {
            $pair = (Read-Field $inputStream $controlRead $clock) -split '=', 2
            if ($pair.Count -ne 2) { throw 'Invalid env entry' }
            $overrides.Add($pair)
        }
        $cwd = Read-Field $inputStream $controlRead $clock
        $envMode = Read-Field $inputStream $controlRead $clock
        if ($envMode -cne 'inherit' -and $envMode -cne 'clean') {
            throw 'Invalid env mode'
        }
        if ($cwd.Length -gt 0) {
            $start.WorkingDirectory = $cwd
        }
        Apply-TargetEnvironment $start $envMode $overrides
    } catch {
        Record-Cleanup $lease 'not_launched'
        throw
    }

    if ($controlRead.IsCompleted) {
        Record-Cleanup $lease 'not_launched'
        [Console]::Write("CLEAN`n")
        $outputClient.Dispose()
        $client.Dispose()
        return
    }
    $script:activeLaunchJob = [IntPtr]::Zero
    try {
        $script:activeLaunchJob = Enter-LaunchJob
    } catch {
        Record-Cleanup $lease 'not_launched'
        [Console]::Write("JOB_FAILED`n")
        $outputClient.Dispose()
        $client.Dispose()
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
        Release-LaunchJob $script:activeLaunchJob
        $script:activeLaunchJob = [IntPtr]::Zero
        Record-Cleanup $lease 'spawn_failed'
        [Console]::Write("SPAWN`n")
        $outputClient.Dispose()
        $client.Dispose()
        return
    } catch [Management.Automation.MethodInvocationException] {
        Release-LaunchJob $script:activeLaunchJob
        $script:activeLaunchJob = [IntPtr]::Zero
        if ($_.Exception.InnerException -is [ComponentModel.Win32Exception]) {
            Record-Cleanup $lease 'spawn_failed'
            [Console]::Write("SPAWN`n")
            $outputClient.Dispose()
            $client.Dispose()
            return
        }
        throw
    } catch {
        Release-LaunchJob $script:activeLaunchJob
        $script:activeLaunchJob = [IntPtr]::Zero
        throw
    }
    $script:childJob = [IntPtr]::Zero
    try {
        [void]$child.StartTime
        [void]$child.Handle
        $script:childJob = Enter-ChildJob $child
        Write-ChildRecord $lease $child $start.FileName $start.Arguments
        [Console]::Write("INPUT`n")
        Pump-Child $child $client $inputStream $network $controlRead $lease
    } catch {
        # A failed Write-ChildRecord or output write can arrive before the control pipe's EOF.
        if (Stop-OwnedChild $child) {
            Complete-WorkerCleanup $lease 'clean'
            [Console]::Write("CLEAN`n")
        } else {
            # Leave $script:activeLaunchJob armed until process exit so KILL_ON_JOB_CLOSE
            # terminates $child and all remaining descendants.
            exit 125
        }
    } finally {
        try {
            if ($script:childJob -ne [IntPtr]::Zero) {
                if (!$child.HasExited) { [void](Stop-ChildJob $script:childJob $child 500) }
                Release-ChildJob $script:childJob
                $script:childJob = [IntPtr]::Zero
            } elseif (!$child.HasExited) {
                [void](Stop-Tree $child.Id)
            }
        } finally {
            $outputClient.Dispose()
            $client.Dispose()
            $child.Dispose()
        }
    }
}

function Stop-OwnedChild($child) {
    if ($script:childJob -ne [IntPtr]::Zero) {
        if (Stop-ChildJob $script:childJob $child 500) {
            return $true
        }
    }
    $budget = [Diagnostics.Stopwatch]::StartNew()
    $budgetMs = 4500
    if (!$child.HasExited) { [void](Stop-Tree $child.Id 3000) }
    $remMs = [int]($budgetMs - $budget.ElapsedMilliseconds)
    if ($remMs -le 0) { return $false }
    if (!$child.WaitForExit([Math]::Min(1000, $remMs))) { return $false }
    $remMs = [int]($budgetMs - $budget.ElapsedMilliseconds)
    return Stop-RemainingChildren $child $remMs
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

function Test-PendingAck($pump) {
    return $null -ne $pump -and (
        $pump.Phase -eq 'ack' -or ($pump.Phase -eq 'write' -and $pump.Remaining -eq 0)
    )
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
    $ackClock = $null

    while (!$swept -or $reads[0] -or $reads[1] -or $write -or (Test-PendingAck $pump)) {
        if ($controlRead.IsCompleted) {
            if (!$swept -and !(Stop-OwnedChild $child)) { exit 125 }
            Complete-WorkerCleanup $lease 'clean'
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
            # Fast path (#69): if the launch Job Object reports exactly 1 active
            # process (this worker itself), zero descendants remain and we skip WMI.
            $activeProcs = Get-JobActiveProcesses $script:activeLaunchJob
            if ($activeProcs -ne 1) {
                if (!(Stop-RemainingChildren $child)) { exit 125 }
            }
            $swept = $true
            $postExitClock = [Diagnostics.Stopwatch]::StartNew()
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
                if ($postExitClock) { $postExitClock.Restart() }
            }
        }
        # Pipe-hang guard (#153): once the target and all job descendants have exited,
        # break if an escaped/detached process holds stdout/stderr open with no data
        # for 250ms, preventing multi-minute hangs while draining all buffered output.
        if ($swept -and !$write -and $postExitClock -and $postExitClock.ElapsedMilliseconds -ge 250 -and ($reads[0] -or $reads[1])) {
            $reads[0] = $null
            $reads[1] = $null
        }
        $outputActive = !$swept -or $reads[0] -or $reads[1] -or $write
        if (!$outputActive -and (Test-PendingAck $pump)) {
            if (!$ackClock) { $ackClock = [Diagnostics.Stopwatch]::StartNew() }
            if ($ackClock.ElapsedMilliseconds -ge 2000) { break }
        }
        if ($outputActive -or (Test-PendingAck $pump)) {
            $inputPending = if ($pump) { $pump.Pending } else { $null }
            [void](Wait-Pump $controlRead $inputPending $write $reads)
        }
    }
    if ($pump) {
        try { $client.Client.Shutdown([Net.Sockets.SocketShutdown]::Send) } catch {}
    }
    $status = [BitConverter]::ToUInt32([BitConverter]::GetBytes([int]$child.ExitCode), 0)
    Complete-WorkerCleanup $lease "exit $status"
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
    return [Threading.Tasks.Task]::WaitAny([Threading.Tasks.Task[]]$active, 15)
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
            'warm_worker' { Start-WarmWorker }
            default { exit 125 }
        }
    } finally {
        $witness.Dispose()
    }
} catch {
    # Exceptions can include argv, paths and environment values.
    exit 125
}
