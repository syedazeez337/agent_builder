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

On boot, use the unresolved listing to find recovered intents without outcomes.
The caller's checker inspects external state. If the checker cannot determine
the outcome, record and sync an ambiguous outcome to put the effect on operator
hold. Held effects have their own paged listing. Never replay an unresolved or
held effect automatically.

`AB.Journal.Memory` and `AB.Journal.StoreCase` are compiled in the test
environment. The memory backend caps each writer at 1,024 records and loses
its records when that writer stops. Use the shared case with an empty journal
per test to check another adapter.

## Not yet implemented

- Durable `:disk_log` writer, sync, boot repair and corruption recovery.
- ETS projections, durable indexes and last-applied sequence tracking.
- Boot reconciliation orchestration, checker execution and operator resolution.
- Retention, pruning and crash and power-loss fault injection.
