defmodule AB.Journal.Disk do
  @moduledoc """
  Persistent journal for a trusted local directory owned by one BEAM node.

  Open with `root: directory`. Optional configuration includes `retention_ms`
  (minimum age since the caller finished the run, disabled by default) and
  an `AB.Observe.Clock` for retention and filesystem retry delays.

  Writers are temporary supervised children. After a crash, reopen the run
  to recover it and obtain a fresh handle. One operation per run is admitted
  at a time. Concurrent calls that cannot acquire the slot return
  `{:error, :overloaded}`.
  """

  @behaviour AB.Journal.Store
  @behaviour AB.Journal.Effects

  alias AB.Journal.{Children, EffectIntent, EffectOutcome, Effects, Input, Record, Run, Store}
  alias AB.Journal.Disk.Writer
  alias AB.Observe.Clock
  alias AB.Platform.Path, as: PlatformPath

  @type config :: [root: String.t(), retention_ms: non_neg_integer(), clock: Clock.t()]
  @opaque handle :: {pid(), :atomics.atomics_ref()}
  @typep timeout_ms :: Store.timeout_ms()

  @impl Store
  @doc "Opens a run and recovers its projections before returning a handle."
  @spec open(config(), Run.t(), timeout_ms()) ::
          {:ok, {handle(), Run.t()}} | {:error, Store.error()}
  def open(config, run, timeout) do
    with {:ok, deadline} <- deadline(timeout),
         :ok <- Run.validate(run),
         {:ok, options} <- configure(config, run),
         {:ok, pid} <- start_writer(options, deadline) do
      open_writer(pid, deadline)
    end
  end

  @impl Store
  @doc "Appends a redacted event."
  @spec append(handle(), String.t(), map(), timeout_ms()) ::
          {:ok, Record.t()} | {:error, Store.error()}
  def append(handle, kind, payload, timeout) do
    with {:ok, deadline} <- deadline(timeout),
         :ok <- event(kind, payload) do
      request(handle, {:append, kind, payload}, deadline)
    end
  end

  @impl Store
  @doc "Syncs the log and returns the covered sequence."
  @spec sync(handle(), timeout_ms()) :: {:ok, non_neg_integer()} | {:error, Store.error()}
  def sync(handle, timeout), do: operation(handle, :sync, timeout)

  @impl Store
  @doc "Reads a page in sequence order."
  @spec read(handle(), Store.sequence(), Store.limit(), timeout_ms()) ::
          {:ok, [Record.t()]} | {:error, Store.error()}
  def read(handle, sequence, limit, timeout), do: page(handle, :record, sequence, limit, timeout)

  @impl Store
  @doc "Closes the log and invalidates the handle."
  @spec close(handle(), timeout_ms()) :: {:ok, :closed} | {:error, Store.error()}
  def close(handle, timeout), do: operation(handle, :close, timeout)

  @impl Effects
  @doc "Records an intent before dispatch."
  @spec record_intent(handle(), EffectIntent.t(), timeout_ms()) ::
          {:ok, Record.t()} | {:error, Effects.error()}
  def record_intent(handle, intent, timeout) do
    with {:ok, deadline} <- deadline(timeout),
         :ok <- EffectIntent.validate(intent) do
      request(handle, {:append, "effect_intent", intent}, deadline)
    end
  end

  @impl Effects
  @doc "Records the observed outcome of an intent."
  @spec record_outcome(handle(), EffectOutcome.t(), timeout_ms()) ::
          {:ok, Record.t()} | {:error, Effects.error()}
  def record_outcome(handle, outcome, timeout) do
    with {:ok, deadline} <- deadline(timeout),
         :ok <- EffectOutcome.validate(outcome) do
      request(handle, {:append, "effect_outcome", outcome}, deadline)
    end
  end

  @impl Effects
  @doc "Lists a page of intents with no observed outcome."
  @spec list_unresolved(handle(), Store.sequence(), Store.limit(), timeout_ms()) ::
          {:ok, [Effects.unresolved_entry()]} | {:error, Effects.error()}
  def list_unresolved(handle, sequence, limit, timeout),
    do: page(handle, :unresolved, sequence, limit, timeout)

  @impl Effects
  @doc "Lists a page of operator holds."
  @spec list_operator_holds(handle(), Store.sequence(), Store.limit(), timeout_ms()) ::
          {:ok, [Effects.hold_entry()]} | {:error, Effects.error()}
  def list_operator_holds(handle, sequence, limit, timeout),
    do: page(handle, :hold, sequence, limit, timeout)

  @doc """
  Closes and removes one eligible run. The caller asserts that the workflow has
  finished and supplies its completion timestamp in Unix milliseconds.
  A disabled policy, recent completion, unresolved intent or operator hold
  prevents removal and leaves the handle open. A deletion error after close
  leaves the log available to reopen for a later attempt.
  """
  @spec close_and_prune(AB.Journal.t(), non_neg_integer(), timeout_ms()) ::
          {:ok, :pruned} | {:error, Store.error() | :retained | :unresolved_effects}
  def close_and_prune(journal, finished_at_ms, timeout)

  def close_and_prune(%AB.Journal{backend: __MODULE__, handle: handle}, finished_at_ms, timeout)
      when is_integer(finished_at_ms) and finished_at_ms >= 0 do
    operation(handle, {:prune, finished_at_ms}, timeout)
  end

  def close_and_prune(%AB.Journal{backend: __MODULE__}, _finished_at_ms, _timeout),
    do: {:error, {:invalid_input, :finished_at_ms}}

  def close_and_prune(_journal, _finished_at_ms, _timeout),
    do: {:error, {:invalid_input, :handle}}

  defp configure(config, run) do
    with true <- Keyword.keyword?(config),
         {:ok, config} <-
           Keyword.validate(config, [:root, retention_ms: nil, clock: Clock.system()]),
         {:ok, root} <- PlatformPath.normalize(config[:root]),
         {:ok, path} <- PlatformPath.resolve_within(root, run.id <> ".log"),
         {:ok, key} <- registry_key(path),
         retention when is_nil(retention) or (is_integer(retention) and retention >= 0) <-
           config[:retention_ms],
         {module, _state} = clock when is_atom(module) <- config[:clock],
         true <-
           Code.ensure_loaded?(module) and function_exported?(module, :system_time, 2) and
             function_exported?(module, :sleep, 2) do
      {:ok, %{root: root, path: path, key: key, run: run, retention: retention, clock: clock}}
    else
      _ -> {:error, {:invalid_input, :config}}
    end
  end

  defp registry_key(path) do
    case AB.Platform.os_family() do
      :windows ->
        {:ok, :string.casefold(path) |> IO.iodata_to_binary()}

      :macos ->
        # PlatformPath.equal?/3 does not expose a key. Use its Unicode
        # comparison order before normalizing the registry path.
        path
        |> String.normalize(:nfd)
        |> :string.casefold()
        |> String.normalize(:nfc)
        |> PlatformPath.normalize()

      _other ->
        {:ok, path}
    end
  end

  defp start_writer(options, deadline) do
    Children.start(
      AB.Journal.Writers,
      {Writer, :start_link, [options, self(), deadline]},
      deadline
    )
  end

  defp open_writer(pid, deadline) do
    case call(pid, :open, deadline) do
      {:error, :timeout} = error ->
        Process.exit(pid, :kill)
        error

      result ->
        result
    end
  end

  defp event(kind, payload) do
    cond do
      not Input.name(kind) or kind in ["effect_intent", "effect_outcome"] ->
        {:error, {:invalid_input, :kind}}

      not Input.payload(payload) ->
        {:error, {:invalid_input, :payload}}

      true ->
        :ok
    end
  end

  defp page(handle, type, sequence, limit, timeout) do
    with {:ok, deadline} <- deadline(timeout) do
      cond do
        not Input.sequence(sequence) -> {:error, {:invalid_input, :sequence}}
        not Input.limit(limit) -> {:error, {:invalid_input, :limit}}
        true -> request(handle, {:page, type, sequence, limit}, deadline)
      end
    end
  end

  defp operation(handle, message, timeout) do
    with {:ok, deadline} <- deadline(timeout), do: request(handle, message, deadline)
  end

  defp request({pid, slot}, message, deadline)
       when is_pid(pid) and node(pid) == node() and is_reference(slot) do
    cond do
      :atomics.get(slot, 1) == 2 -> {:error, :closed}
      not Process.alive?(pid) -> {:error, :unavailable}
      remaining(deadline) == 0 -> {:error, :timeout}
      true -> admit(pid, slot, message, deadline)
    end
  rescue
    ArgumentError -> {:error, {:invalid_input, :handle}}
  end

  defp request(_handle, _message, _deadline), do: {:error, {:invalid_input, :handle}}

  defp admit(pid, slot, message, deadline) do
    case :atomics.compare_exchange(slot, 1, 0, 1) do
      :ok -> call(pid, message, deadline)
      1 -> {:error, :overloaded}
      2 -> {:error, :closed}
    end
  end

  defp call(pid, message, deadline) do
    GenServer.call(pid, {message, deadline}, remaining(deadline))
  catch
    :exit, {:timeout, _call} -> {:error, :timeout}
    :exit, _reason -> {:error, :unavailable}
  end

  defp deadline(timeout) do
    cond do
      not Input.timeout(timeout) -> {:error, {:invalid_input, :timeout}}
      timeout == 0 -> {:error, :timeout}
      true -> {:ok, Clock.monotonic_time(Clock.system()) + timeout}
    end
  end

  defp remaining(deadline), do: Clock.remaining(Clock.system(), deadline)
end
