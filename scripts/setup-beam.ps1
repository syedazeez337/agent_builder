# Install the pinned Erlang/OTP and Elixir versions natively on Windows, per user, no admin.
# Uses the official elixir-lang.org install.bat, then persists PATH (install.bat does not).
#   ./scripts/setup-beam.ps1          install if missing, set PATH, verify
#   ./scripts/setup-beam.ps1 -Force   reinstall
param([switch]$Force)
$ErrorActionPreference = 'Stop'

$OtpVersion    = '29.1.2'
$ElixirVersion = '1.20.5'
$OtpRelease    = $OtpVersion.Split('.')[0]

$installs  = Join-Path $env:USERPROFILE '.elixir-install\installs'
$otpBin    = Join-Path $installs "otp\$OtpVersion\bin"
$elixirBin = Join-Path $installs "elixir\$ElixirVersion-otp-$OtpRelease\bin"

if ($Force -or -not (Test-Path "$otpBin\erl.exe") -or -not (Test-Path "$elixirBin\elixir.bat")) {
    # Keep the downloaded installer in its own empty directory.
    $work = Join-Path ([IO.Path]::GetTempPath()) "elixir-install-$([guid]::NewGuid())"
    New-Item -ItemType Directory $work | Out-Null
    try {
        curl.exe -fsSL -o "$work\install.bat" https://elixir-lang.org/install.bat
        if ($LASTEXITCODE) { throw 'download of install.bat failed' }
        $flags = @("elixir@$ElixirVersion", "otp@$OtpVersion", '--force')
        # install.bat unpacks with Windows PowerShell 5.1. A PSModulePath inherited from
        # PowerShell 7 hides Expand-Archive from 5.1, so clear it for the child process.
        $savedModulePath = $env:PSModulePath
        try {
            Remove-Item Env:PSModulePath -ErrorAction SilentlyContinue
            & cmd.exe /c "$work\install.bat" @flags
        } finally {
            $env:PSModulePath = $savedModulePath
        }
        if ($LASTEXITCODE) { throw "install.bat exited with $LASTEXITCODE" }
    } finally {
        Remove-Item -Recurse -Force $work
    }
}

# install.bat can report success after a failed unpack, so check the binaries ourselves.
foreach ($f in "$otpBin\erl.exe", "$elixirBin\elixir.bat", "$elixirBin\mix.bat") {
    if (-not (Test-Path $f)) { throw "install incomplete: $f is missing" }
}

# Persist user PATH: put these two first, drop any other .elixir-install entries.
$userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
$kept = @($userPath -split ';' | Where-Object { $_ -and $_ -notlike "*\.elixir-install\installs\*" })
$newPath = (@($otpBin, $elixirBin) + $kept) -join ';'
if ($newPath -ne $userPath) {
    [Environment]::SetEnvironmentVariable('Path', $newPath, 'User')
    Write-Host 'User PATH updated. Open a new terminal to pick it up.'
}
$env:Path = "$otpBin;$elixirBin;$env:Path"

# On GitHub Actions, expose the binaries to later steps.
if ($env:GITHUB_PATH) {
    Add-Content -Path $env:GITHUB_PATH -Value $otpBin
    Add-Content -Path $env:GITHUB_PATH -Value $elixirBin
}

# Native commands do not throw on failure, so check each exit code.
function Invoke-Native([string]$what, [scriptblock]$block) {
    & $block
    if ($LASTEXITCODE -ne 0) { throw "$what failed with exit code $LASTEXITCODE" }
}

# Package tooling.
Invoke-Native 'mix local.hex' { & "$elixirBin\mix.bat" local.hex --force --if-missing }
Invoke-Native 'mix local.rebar' { & "$elixirBin\mix.bat" local.rebar --force --if-missing }

# Verify.
Invoke-Native 'OTP probe' { & "$otpBin\erl.exe" -noshell -eval "io:format(""OTP ~s, ERTS ~s~n"",[erlang:system_info(otp_release),erlang:system_info(version)]), halt()." }
Invoke-Native 'elixir --version' { & "$elixirBin\elixir.bat" --version }
