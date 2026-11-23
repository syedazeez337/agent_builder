param([int]$Port)

$ErrorActionPreference = 'Stop'
$peer = [Net.Sockets.TcpClient]::new()
try {
    $peer.ReceiveTimeout = 10000
    if (!$peer.ConnectAsync('127.0.0.1', $Port).Wait(2000)) { throw 'test peer unreachable' }

    # ConsoleStream does not own the redirected handle in Windows PowerShell.
    $stdin = [Console]::OpenStandardInput()
    $field = $stdin.GetType().GetField('_handle', [Reflection.BindingFlags]'NonPublic, Instance')
    $borrowed = $field.GetValue($stdin)
    $owned = [Microsoft.Win32.SafeHandles.SafeFileHandle]::new($borrowed.DangerousGetHandle(), $true)
    $owned.Dispose()

    [Console]::WriteLine('ready')
    $stream = $peer.GetStream()
    if ($stream.ReadByte() -ne 103) { throw 'expected go' }
    [Console]::WriteLine('done')
    [Console]::Out.Flush()
} finally {
    $peer.Dispose()
}
[Environment]::Exit(0)
