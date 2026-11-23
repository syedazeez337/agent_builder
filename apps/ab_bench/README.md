# Explorer benchmark

Run from the umbrella root.

```sh
mix ab.bench
mix ab.bench --json
mix ab.bench --adapter MyExplorer.BenchAdapter --json
```

A run exits with status 1 if a measured workload fails, times out, or
exceeds its timing target. The default report is partial. It measures the
reference source reader and all four AB.Graph layouts. Index accuracy and index
timing require an adapter. Compile the umbrella first when piping JSON so Mix
compiler output stays out of the report.

## Fixtures and accuracy

`AB.Bench.Fixtures.accuracy/0` lists baseline files, one file and symbol rename
per repository, and named queries with expected symbols before and after the
rename. The repositories exercise Elixir recursion and macro calls, Erlang
mutual recursion and preprocessor expansion, runtime dispatch in both
languages, and calls in both directions across the language boundary. The
harness materializes plain files from this data in a fresh temporary directory.
The workloads need no Git metadata or commands.

Implement `AB.Bench.Adapter` to supply full indexing, incremental refresh,
and query evaluation, or implement only `open_file/2` to measure a source
model and highlighter without an index adapter. Install the adapter in the
umbrella and pass its module name to the Mix task. Leave `open_file/2` absent
to measure the reference byte reader.

Keep all adapter scratch storage (indexes, CubDB stores, caches, blobs, and
temporary files) inside the fixture workspace directory given to `index/1`,
for example under `.ab_bench_index/`, and exclude that directory from indexing
(fixtures do not contain a `.gitignore`). Never write scratch storage outside
the workspace directory, so removing the workspace frees every adapter-created
file even if `close/1` exhausts its retries. Implement `close/1` to release
processes, ETS tables, and open file handles owned by the handle. The harness
calls `close/1` synchronously before rebuilding an index on the same root and
before removing the fixture workspace.

Every query returns canonical callable symbols (`Module.name/arity` or
`module:name/arity`, excluding enclosing module symbols) and must match the
expected set. The report lists missing and unexpected symbols and computes
micro-averaged precision and recall from symbol counts. Repeated symbols count
once, and query errors count against precision and recall so failures never
report 100%. Queries with an empty expected set check that the adapter returns
no symbols, while `:dynamic_callers` checks that unresolved dynamic calls are
recorded. After applying each rename, the harness runs the same queries
against the refreshed index and a fresh rebuild. Both must match the
expectations, including the disappearance of the old symbol, its outgoing call
edges and cross-file callers that referenced it.

## Timing targets

`AB.Bench.Targets.all/0` is the source of the workload sizes and limits.
The report records monotonic wall-clock timings in microseconds after fixture
and graph preparation. Indexing and graph rendering record one sample per
workload. File opening runs one warmup read followed by the median of 5
measured samples so a single slow read or GC pause does not
fail CI. Without an index adapter, preparation writes only `lib/open_sample.ex`
instead of all 2,000 scale files.

| Workload | Target | Rationale |
| --- | ---: | --- |
| Build a fresh index of 2,000 mixed-language source files | 15,000 ms | Initial indexing can run in the background. This gives the first index a bounded startup budget with room for Windows filesystem overhead. |
| Open a 10,000-line file | 250 ms | File selection is interactive. A quarter second budgets source reading and initial or viewport source-model and highlighting work. |
| Render a 2,000-node graph | 5,000 ms per layout | A graph of this size is a large interactive request. The ceiling leaves room for shared CI runners while bounding a visibly long operation. |

The index timing includes building the index. Separate definition probes
verify that both languages are present before the handle is closed. File
opening verifies the returned bytes after timing each sample. The graph timer
includes layout and SVG rendering, and also includes view projection for the
layered graph. The graph fixtures match the workloads from rung 22's existing
performance tests.

## CI and recovery

The existing `mix check` test matrix runs the benchmark Mix task on Windows,
macOS, and Linux. An end-to-end test adapter also exercises the 2,000-file
index workload, query scoring, incremental refresh and `close/1` teardown. Its
results verify the harness. Production index results will come from rung 20.

One run is admitted at a time through `AB.Bench.Admission` and
`AB.Bench.Registry`. `AB.Bench.Supervisor` owns the recovery ETS tables
(`:ab_bench_handles` and `:ab_bench_workspaces`) and uses `:rest_for_one`
supervision (`Cleanups`, `Registry`, `Admission`, `Watcher`, `Workers`) so a
worker-pool crash never drops an active admission lock, restarting any child
preserves recovery tables, and callers are monitored rather than linked
to the registry. Temporary supervised workers isolate workspace creation, each
accuracy fixture, each timed operation, and fixture preparation and cleanup. Workers have bounded start calls, per-stage heap
limits and deadlines, and `AB.Bench.Watcher` kills a worker promptly if its
caller exits. The harness emits `[:ab, :bench, :stage]` and `[:ab, :bench, :run]`
telemetry events with native durations and workload status metadata. Runs
create a distinct `ab-bench-*` directory in the system temporary directory. A
hard kill can leave disposable files there. A subsequent run gets a new
directory and rebuilds the fixtures from scratch.
