defmodule AB.Bench.Adapter do
  @moduledoc """
  Supplies the explorer operations measured by the benchmark.

  An adapter may implement the index callbacks (`index/1`, `query/2`,
  `refresh/2`, and optionally `close/1`), only `open_file/2`, or both.

  All calls for an accuracy fixture run sequentially in one supervised worker.
  The index handle belongs to that worker. Keep all adapter scratch storage
  (indexes, CubDB databases, caches, blob stores, and temporary files) inside
  the fixture workspace directory given to `index/1`, for example under
  `.ab_bench_index/`, and exclude that directory from indexing (fixtures do
  not include a `.gitignore`). Never write scratch storage outside the
  workspace directory, so deleting the workspace always reclaims every
  adapter-created file even if `close/1` exhausts its retries.

  Implement `close/1` whenever an index handle owns processes, ETS tables, or
  open file handles. The harness calls `close/1` synchronously before calling
  `index/1` again on the same root and before removing the fixture workspace.
  If a stage times out or the worker is forcefully cancelled, the harness
  teardown supervisor invokes `close/1` on the last registered handle from a
  separate cleanup process before removing the workspace, so `close/1` must be
  idempotent and safe to call from any process. A successful `refresh/2`
  transfers handle ownership to the returned handle. If `refresh/2` fails, the
  harness closes the original handle. Each `index/1` call must build a fresh
  index from disk.

  Resources acquired inside `index/1` or `refresh/2` before returning
  `{:ok, handle}` are owned by the calling worker process. Before returning
  `{:error, reason}`, adapters must release any in-flight resources themselves,
  especially open file handles, unlinked processes, or linked processes that
  trap exits. Adapters should also link in-flight helper processes (without
  trapping exits, or shutting down on `:shutdown`), tie temporary ETS tables to
  the calling worker, and keep all scratch files inside the fixture's
  `.ab_bench_index/` directory. The harness exits each stage worker with
  `:shutdown` when a stage finishes and with `:kill` on timeout or
  cancellation, so ordinary linked processes and worker-owned ETS tables are
  cleaned up automatically if a callback fails or is terminated before
  returning `{:ok, handle}`.

  With `mix ab.bench --json`, the harness redirects stdout from benchmark
  workers and their child processes to stderr so stdout stays a single JSON
  object. Keeping stdout quiet in processes the adapter started outside the
  benchmark (such as its own GenServers) is the adapter's responsibility.
  """

  @type index :: term()
  @type symbol :: String.t()
  @type query :: %{
          kind: :definition | :callees | :dynamic_callers | :search,
          input: String.t()
        }
  @type change :: %{kind: :renamed, from: Path.t(), to: Path.t()}

  @doc """
  Builds a fresh index for the absolute path of the fixture repository.

  Keep all scratch storage (indexes, caches, and temporary files) inside `root`
  (for example under `.ab_bench_index/`) and exclude it from indexing.
  """
  @callback index(root :: Path.t()) :: {:ok, index()} | {:error, term()}

  @doc """
  Resolves the named operation to a list of canonical callable symbols. Use
  `Module.name/arity` for Elixir functions and macros and `module:name/arity`
  for Erlang functions. Never return enclosing module symbols.

  * `:definition` accepts a canonical symbol and returns `[symbol]` when
    defined in the fixture, or `[]` when absent.
  * `:callees` accepts a canonical symbol and returns direct callees defined in
    the fixture, including macro calls. Omit unresolved dynamic targets.
  * `:dynamic_callers` accepts a module name (`Module` for Elixir, `module` for
    Erlang) and returns callable symbols in that module that perform unresolved
    dynamic calls (such as `apply/3` or invoking a fun variable).
  * `:search` accepts a text term and returns callable symbols whose own
    definition source or attached docs match, excluding enclosing module
    symbols.
  """
  @callback query(index(), query()) :: {:ok, [symbol()]} | {:error, term()}

  @doc """
  Refreshes an index after changes on disk. Paths use forward slashes and are
  relative to the fixture root. A rename can also change the file contents.
  Keep any scratch storage created during refresh inside the fixture root.
  """
  @callback refresh(index(), [change()]) :: {:ok, index()} | {:error, term()}

  @doc """
  Releases processes, ETS tables, and open file handles owned by an index
  handle, and may remove scratch files stored inside the fixture workspace.

  Called synchronously before rebuilding an index on the same root and before
  removing the fixture workspace.
  """
  @callback close(index()) :: :ok | {:error, term()}

  @doc """
  Opens source relative to the supplied absolute root. Return the original
  bytes when ready for display. An implementation may include source model
  and initial or viewport highlighting work before returning the bytes.
  """
  @callback open_file(root :: Path.t(), relative_path :: Path.t()) ::
              {:ok, binary()} | {:error, term()}

  @optional_callbacks index: 1, query: 2, refresh: 2, close: 1, open_file: 2
end
