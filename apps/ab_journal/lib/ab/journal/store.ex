defmodule AB.Journal.Store do
  @moduledoc """
  Backend contract for the authoritative append-only log of one run.

  A backend serializes writes and assigns contiguous sequences starting at 1.
  Reads are inclusive and return at most one page. An append is visible to
  readers before sync. The successful sync sequence is the durable high-water
  mark of a persistent backend. Only that prefix is guaranteed on restart.

  Each operation takes a finite timeout in milliseconds. A timeout of zero
  returns `{:error, :timeout}` before starting. After an in-flight write times
  out, its result may be unknown. Inspect the journal before retrying it.
  Expected backend failures return tagged errors.
  """

  alias AB.Journal.{Record, Run}

  @typedoc "Backend-owned handle for an open run log."
  @type handle :: term()
  @typedoc "Finite BEAM call timeout in milliseconds."
  @type timeout_ms :: 0..4_294_967_295
  @typedoc "Sequence of an existing or future record."
  @type sequence :: 1..9_223_372_036_854_775_807
  @typedoc "Number of records requested in one page."
  @type limit :: 1..128
  @typedoc "Journal boundary error. Input errors identify the invalid field."
  @type error ::
          {:invalid_input, atom()}
          | {:storage, File.posix()}
          | :already_open
          | :closed
          | :corrupt
          | :overloaded
          | :run_conflict
          | :timeout
          | :unavailable
          | :unsupported_version

  @doc """
  Opens or creates a run log and returns its handle and stored run.

  Backend configuration is adapter-specific. A new log stores the supplied run.
  Reopening an existing log matches on the run ID, the sole identity field in
  version 1. The stored run keeps its original creation timestamp even if the
  request supplies a different one. If the backend resolves the request to a
  log with a conflicting identity, it returns `{:error, :run_conflict}`.
  """
  @callback open(config :: term(), Run.t(), timeout_ms()) ::
              {:ok, {handle(), Run.t()}} | {:error, error()}

  @doc "Appends a redacted JSON object. Effect kinds are reserved for AB.Journal.Effects."
  @callback append(handle(), kind :: String.t(), payload :: map(), timeout_ms()) ::
              {:ok, Record.t()} | {:error, error()}

  @doc "Flushes all records through the returned sequence. An empty run returns sequence 0."
  @callback sync(handle(), timeout_ms()) :: {:ok, non_neg_integer()} | {:error, error()}

  @doc "Reads a page in ascending sequence order, including the starting sequence if present."
  @callback read(handle(), from_sequence :: sequence(), limit(), timeout_ms()) ::
              {:ok, [Record.t()]} | {:error, error()}

  @doc "Releases the handle. Use sync separately when the final prefix must be durable."
  @callback close(handle(), timeout_ms()) :: {:ok, :closed} | {:error, error()}
end
