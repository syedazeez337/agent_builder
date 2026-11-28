# Run journal

`AB.Journal` accepts a backend that implements `AB.Journal.Store` and
`AB.Journal.Effects`. Open it with a versioned `AB.Journal.Run` to get the
journal handle and stored run. Reopening by ID preserves the stored creation
timestamp. Every successful append returns a versioned, checksummed record
with a sequence assigned by the backend. A run has one sequence across events
and effects.
Read from an inclusive sequence with a page size of 1 to 128. Fold pages
in order, resuming at the last sequence plus one.

Use `AB.Data.ID` for run and intent IDs. Names are lowercase ASCII and take
up to 128 bytes. Payloads, arguments and details are small redacted JSON
objects with string keys. Validation caps nesting at 16, nodes at 256, and
the total of string bytes and per-value and per-key overhead at 4,096.
Use blob digests for large data. Keep credentials and other secrets out of
the journal.

Before dispatch, record the intent and call `AB.Journal.sync/1` or `sync/2`.
A successful sync on a persistent backend makes every record through the
returned sequence durable. Record and sync the outcome before advancing the
workflow. After an in-flight timeout, inspect the journal before retrying
a write. A failed sync blocks dispatch.

After reopening, call `AB.Journal.reconcile(journal, checker, timeout_ms)`
before starting other work for the run. The checker inspects external state
for one intent and returns `:succeeded`, `:failed` or `:unknown`. Pass `nil`
to place all unresolved intents on hold. A successful call syncs the outcomes
and returns the covered sequence. Held effects have their own paged listing.
Never replay an unresolved or held effect automatically.

## Disk backend

Open with `AB.Journal.open(AB.Journal.Disk, [root: directory], run, timeout_ms)`.
Use a trusted local directory with one BEAM node managing it. Each run has
one OTP internal halt log named `<run-id>.log`. A supervised writer verifies
and folds the log into private ETS indexes on each open. A complete invalid
frame, envelope, checksum or sequence returns `{:error, :corrupt}`. For a
torn tail, OTP repairs a staging copy before the journal publishes it.
Recovery does not execute effects.

Writers admit one operation at a time. Concurrent operations can return
`{:error, :overloaded}`. Up to 64 runs may be open, each with up to 50,000
records and 32 MiB of encoded record bodies. The writer reserves space for
outcomes of unresolved intents. An uncertain disk write or sync
retires the writer. Reopen and inspect the log before retrying. A timed-out
operation already in progress may finish after the caller receives its error.

To enable age-based retention, pass `retention_ms: minimum_age` as part of
the Disk configuration. Once a run has finished, supply its finish timestamp
to `AB.Journal.Disk.close_and_prune(journal, finished_at_ms, timeout_ms)`.
One call checks and removes one run. A recent run, unresolved intent or hold
prevents removal. Retention is disabled by default.

`AB.Journal.Memory` and `AB.Journal.StoreCase` are compiled in the test
environment. The memory backend caps each writer at 1,024 records and loses
its records when that writer stops. Use the shared case with an empty journal
per test to check another adapter.

Durable CubDB indexes, last-applied sequence checkpoints and operator
resolution are deferred.
