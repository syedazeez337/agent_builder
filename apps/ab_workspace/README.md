# Workspace

Open a Git repository with `AB.Workspace.open/2`. Supply a dedicated workspace
root outside all checkouts. Create a worktree with an issue ID and an exact base
commit. Each issue path is derived from its ID. The worktree stays detached at
that commit. Reopening with the same root retains the original base pins.

Stage the changes you want in the issue worktree and call
`AB.Workspace.make_candidate/4` with a durable journal and a fresh
`AB.Data.ID`. The returned hash identifies a commit whose only parent is the
base. The worktree remains editable. Verify the candidate commit in isolation,
then record the checks and result with `AB.Workspace.Receipt.new/3`.

Publish a verified hash with `AB.Workspace.publish/7`. Supply the existing
branch hash as the expected value. Use `{:local, "refs/heads/delivery"}` for a
branch that is absent from every checkout. Use
`{:remote, endpoint, "refs/heads/delivery"}` for a credential-free HTTPS or SSH
URL or an absolute path to a bare local repository. Git performs the ref
comparison as part of the update or push.

The journal intent is synced before a candidate or publish can take effect.
If an operation is interrupted, reopen the journal and pass
`&AB.Workspace.check_effect(workspace, &1, endpoints)` to
`AB.Journal.reconcile/3`. The checker reads the current ref. The journal holds
an effect when the observed state cannot establish success.
`AB.Workspace.candidate_commit/2` recovers an anchored hash by effect ID.

Worktree removal requires a clean tree, including ignored files. An
interrupted creation can fill missing files using the pinned index. Existing
files are preserved and a dirty incomplete worktree requires operator action.

## Operating limits

- Use trusted repository configuration and an owner-controlled workspace root.
  The root itself and its administrative directories must be real directories.
  The registry serializes operations per repository within one BEAM node.
  Coordinate external modifications of managed worktrees, their indexes, and
  branch checkout associations with workspace calls.
- Git system and global configuration are disabled. Repository configuration
  still applies. Use direct remote endpoints without repository URL rewrites.
  The process runner supports environment overrides. The wrapper rejects
  inherited Git variables it cannot neutralize safely.
- Git commands have a 1 MiB output cap and a 30-second default deadline.
  Worktree removal shares that deadline across its commands and metadata
  cleanup. Cancellation allows a separate 15-second wait for the process
  runner's terminal event. The journal has a five-second per-call deadline.
- On Windows, removal retries transient filesystem sharing errors on marker
  files and empty directories up to three times. An error from Git removal
  leaves the state available for a later call to inspect before proceeding.
- Windows Git limits both the checkout path and the administrative path
  under `worktrees/`. New issue directories use compact names, and existing
  pins retain their directory names. Use a shorter repository path or
  workspace root if creation reports `:worktree_path_too_long`.
- Git exit errors include up to 1 KiB of redacted diagnostics. The process
  runner merges stdout and stderr, so the excerpt uses Git diagnostic lines
  and preserves known messages without emitting paths, URLs, or credentials.
- Git-native lock files that survive a process crash may require operator
  inspection. The workspace leaves those locks and dirty files in place.
  Candidate refs retain objects for the life of the repository.
