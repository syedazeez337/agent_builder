# Restore or refresh the upstream clones listed in resources.lock.
#   ./scripts/resources.ps1          clone missing repos and check out the pinned commit
#   ./scripts/resources.ps1 -Update  pull each repo to its latest default branch and rewrite resources.lock
param([switch]$Update)

$root = Split-Path $PSScriptRoot -Parent
$lock = Join-Path $root 'resources.lock'
$rows = Get-Content $lock | Where-Object { $_ -and -not $_.StartsWith('#') } | ForEach-Object {
    $f = $_ -split '\s+'
    [pscustomobject]@{ Name = $f[0]; Url = $f[1]; Commit = $f[2]; Date = $f[3] }
}

foreach ($r in $rows) {
    $dir = Join-Path $root "resources/$($r.Name)"
    if (-not (Test-Path $dir)) { git clone $r.Url $dir }
    if ($Update) {
        git -C $dir pull --ff-only
        $r.Commit = git -C $dir rev-parse HEAD
        $r.Date = git -C $dir log -1 --format=%cs
    } else {
        git -C $dir fetch --quiet
        git -C $dir checkout --quiet $r.Commit
    }
}

if ($Update) {
    $out = @('# name  url  commit  commit-date') + ($rows | ForEach-Object { "$($_.Name)  $($_.Url)  $($_.Commit)  $($_.Date)" })
    Set-Content -Path $lock -Value $out
    Write-Host 'resources.lock updated. Review with: git diff resources.lock'
}
