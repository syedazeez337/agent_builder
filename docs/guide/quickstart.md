# Run the minimal factory on Windows

Use PowerShell from the umbrella root with Erlang/OTP 29.1.2, Elixir 1.20.5 and
Git for Windows. Run `mix deps.get` once. Use a scratch GitHub repository you own.
A factory run executes the configured check in the candidate checkout and can
merge the resulting PR into that repository.

## Prepare the scratch repository

1. Create a scratch repository on GitHub with a README and merge commits
   enabled. Leave its `main` branch unprotected for this exercise.
2. Set the repository paths. Keep the state directory outside both checkouts
   and use short paths for Git's Windows worktree limit.

```powershell
$env:AB_FACTORY_REPO = 'OWNER/REPO'
$env:AB_FACTORY_REMOTE = "https://github.com/$($env:AB_FACTORY_REPO).git"
$env:AB_FACTORY_CHECKOUT = Join-Path $env:USERPROFILE 'ab-scratch'
$env:AB_FACTORY_HOME = Join-Path $env:USERPROFILE 'ab-factory'
$env:AB_FACTORY_CHECK = '["git","diff","--exit-code","HEAD","--"]'
```

3. Clone the scratch repository. For a private repository, authenticate this
   initial clone with your normal Git credentials.

```powershell
git clone $env:AB_FACTORY_REMOTE $env:AB_FACTORY_CHECKOUT
```

### SSH option

If you already use OpenSSH, set the remote to `ssh://git@github.com/OWNER/REPO.git`
or use a host alias from `~/.ssh/config`. Set the alias's `HostName` to
`github.com` and its `IdentityFile` to the key for this repository. Run the
factory probe from the umbrella root.

```powershell
$env:AB_FACTORY_REMOTE = "ssh://git@github-project/$($env:AB_FACTORY_REPO).git"
Remove-Item Env:GIT_SSH, Env:GIT_SSH_VARIANT -ErrorAction SilentlyContinue
mix ab.factory check-ssh
```

The probe uses Git with the factory's SSH settings, including
`GIT_CONFIG_GLOBAL=NUL` and `GIT_SSH_COMMAND=ssh`. Check which `ssh.exe` Git
can resolve and ensure the corresponding agent has your key. Git for Windows
can use a different OpenSSH installation from the one PowerShell finds.

For an Elixir target with its dependencies available in a fresh checkout, set
`$env:AB_FACTORY_CHECK = '["mix","test"]'`. The value is a JSON array of argv
strings. The check has two minutes and 1 MiB of output.

## Load credentials and dispatch an issue

Install SecretManagement and SecretStore in PowerShell before loading keys.
Register SecretStore as your vault if you do not already have one.

```powershell
Install-Module Microsoft.PowerShell.SecretManagement -Scope CurrentUser
Install-Module Microsoft.PowerShell.SecretStore -Scope CurrentUser
Register-SecretVault -Name FactoryVault -ModuleName Microsoft.PowerShell.SecretStore -DefaultVault
```

Use `Set-Secret -Name KEY_NAME` to enter each of the four keys when prompted.
The read token needs pull request read access and contents read access for HTTPS
Git reads. The write token needs pull request write and contents write access.
The factory supplies it to Git only for the dispatcher HTTPS push. Use GitHub
tokens limited to this repository. The worker tries Numes first and CrowLLM
second using the free DeepSeek model IDs below. Choose a currently available
Numes model from a different family for the reviewer. Changing only the gateway
or the DeepSeek variant still leaves the same family.

Run this block from the umbrella root. Use a separate PowerShell session for
the scratch exercise so the cleanup affects only these settings.

```powershell
$env:NUMES_MODEL = 'deepseek/deepseek-v4.1-flash:free'
$env:CROWLLM_MODEL = 'deepseek-v4-flash-0731:free'
$env:AB_FACTORY_REVIEW_MODEL = Read-Host 'Numes reviewer model ID from a non-DeepSeek family'

try {
    $env:NUMES_API_KEY = Get-Secret NUMES_API_KEY -AsPlainText
    $env:CROWLLM_API_KEY = Get-Secret CROWLLM_API_KEY -AsPlainText
    $env:AB_FORGE_READ_TOKEN = Get-Secret AB_FORGE_READ_TOKEN -AsPlainText
    $env:AB_FORGE_WRITE_TOKEN = Get-Secret AB_FORGE_WRITE_TOKEN -AsPlainText

    $IssueId = (mix ab.factory issue add --title 'Add greeting' --body 'Create greeting.txt containing Hello from the factory.' --repo $env:AB_FACTORY_REPO --base main --tier A | Where-Object { $_ -match '^iss_[0-9a-f-]+$' } | Select-Object -First 1)
    if ($LASTEXITCODE -ne 0 -or $IssueId -notmatch '^iss_[0-9a-f-]+$') {
        throw 'Issue creation did not return an ID.'
    }

    mix ab.factory run
    mix ab.factory status $IssueId
} finally {
    Remove-Item Env:NUMES_API_KEY, Env:CROWLLM_API_KEY, Env:AB_FORGE_READ_TOKEN, Env:AB_FORGE_WRITE_TOKEN -ErrorAction SilentlyContinue
}
```

HTTPS publishes the verified candidate to an issue-specific branch with an
empty lease. SSH reserves the branch at the pinned base and uses that commit as
the lease for publishing. If the remote base has advanced, the factory fetches
the new base before creating the issue worktree.
A completed issue shows `merged`, the approved candidate SHA and the PR
number. A reviewer may request one revision. For a tier C exercise, add a
different file with `--tier C`. The factory stops at `held_for_owner` before
publishing. Read the candidate SHA and findings in status. Inspect the commit
with `git -C $env:AB_FACTORY_CHECKOUT show SHA`. Run `mix ab.factory approve ID` to approve that candidate,
or `mix ab.factory reject ID` to close the issue. After approval, reload the
same credentials and run `mix ab.factory run` again.

## Restart and inspect

Run one factory CLI process at a time against a state directory. After an
interruption, start `mix ab.factory run` again with the same repository, check
and model configuration. The factory consults the journals and reads external
state to recover known successes. If an effect remains unknown, the issue
reports `failed`, `held_step` and `held_effect`. Inspect the journal and compare
the remote branch or PR before creating a replacement issue. The approve and
reject commands act only on tier C owner decisions.

Use an owner-controlled checkout, state directory and check command.

## Explicit OpenRouter / OpenAI-compatible configuration

You can also configure explicit worker and reviewer models from distinct families
against OpenRouter or any OpenAI-compatible endpoint:

```powershell
$env:OPENROUTER_API_KEY = Get-Secret OPENROUTER_API_KEY -AsPlainText
$env:AB_FACTORY_WORKER_MODEL = 'deepseek/deepseek-v4.1-flash-1214'
$env:AB_FACTORY_REVIEW_MODEL = 'anthropic/claude-sonnet-4'
$env:AB_FACTORY_ENDPOINT = 'https://openrouter.ai/api/v1/chat/completions'

mix ab.factory doctor
```

## OTP Releases (Windows, macOS, Linux)

Three clean OTP release profiles are defined in root `mix.exs`:

- `ab_agent` — 11-app headless coding agent core (`MIX_ENV=prod mix release ab_agent`)
- `ab_factory` — 13-app autonomous factory (`MIX_ENV=prod mix release ab_factory`)
- `ab_console` — factory + LiveView console + code explorer + MCP (`MIX_ENV=prod mix release ab_console`)

Verify any release locally with:

```powershell
./scripts/release-smoke.ps1 -Release ab_agent
./scripts/release-smoke.ps1 -Release ab_factory
```
verification process executes repository code under your OS account. Keep the
scratch task small so the full diff fits the 9 KiB review limit.

The opt-in live test uses the native engine with the mock provider. Set
`AB_FACTORY_TEST_REPO` to a scratch repository and load both forge tokens.
Run `mix test apps/ab_factory/test --only live`. The test uses HTTPS by default
and merges a marker into the scratch repository's default branch. To exercise
SSH, set `AB_FACTORY_TEST_REMOTE` to an unattended SSH URL for that repository.
