defmodule AB.Observe.Fault do
  @moduledoc """
  Named fault-injection points.

  Production code marks the places where the outside world can fail:

      with :ok <- AB.Observe.Fault.point([:journal, :append], %{segment: n}) do
        do_append(...)
      end

  A point costs one `:persistent_term` lookup and returns `:ok` until a test
  injects a fault there. Point names are atoms or lists of atoms chosen at
  compile time, such as `[:journal, :append]`.

  ## Injecting faults in tests

      ref = Fault.error_at([:journal, :append], :enospc)
      on_exit(fn -> Fault.clear(ref) end)

  Actions:

  * `{:error, reason}` - the point returns `{:error, reason}`.
  * `:raise` or `{:raise, exception}` - the point raises
    `AB.Observe.Fault.Error` or the given exception struct.
  * `{:delay, clock, ms}` - the point calls `AB.Observe.Clock.sleep/2`, then
    returns `:ok`. With `AB.Observe.Clock.Test` the caller blocks until the
    test advances the clock.
  * `:crash` or `{:crash, reason}` - the caller exits with
    `{:injected_fault, point}` or `reason`.
  * `:kill` - the caller is killed with the untrappable `:kill` signal.
  * `{:apply, fun}` - the point returns `fun.(metadata)`, which must be
    `:ok` or `{:error, reason}`.

  Options for every injection:

  * `:times` - fire at most this many times (default `:infinity`).
  * `:when` - a predicate on the point metadata; the fault fires only when it
    returns true.
  * `:scope` - `:owner` (default) fires only in the injecting process and in
    processes that list it in `$callers` or `$ancestors` (tasks, processes
    started by `start_supervised!/1`), so async tests do not interfere.
    `:global` fires in every process; `{:pids, pids}` fires in exactly those.

  Faults with `:owner` scope are cleared when the owner exits. The newest
  matching injection at a point wins.

  ## Telemetry

  `[:ab, :observe, :fault, :triggered]` with `%{count: 1}` and metadata
  `:point` and `:action` (`:error`, `:raise`, `:delay`, `:crash`, `:kill`
  or `:apply`), emitted before the fault acts.
  """

  alias AB.Observe.Fault.Server
  alias AB.Observe.Telemetry

  @type point_name :: atom() | [atom(), ...]
  @type action ::
          {:error, term()}
          | :raise
          | {:raise, Exception.t()}
          | {:delay, AB.Observe.Clock.t(), non_neg_integer()}
          | :crash
          | {:crash, term()}
          | :kill
          | {:apply, (map() -> :ok | {:error, term()})}
  @type scope :: :owner | :global | {:pids, [pid()]}
  @type options :: [times: pos_integer() | :infinity, when: (map() -> boolean()), scope: scope()]

  @doc """
  Marks an injection point. Returns `:ok`, or the injected
  `{:error, reason}`. May raise, exit or block when a test asks it to.
  """
  @spec point(point_name(), map()) :: :ok | {:error, term()}
  def point(name, metadata \\ %{}) do
    case :persistent_term.get({__MODULE__, name}, []) do
      [] -> :ok
      rules -> fire(name, rules, metadata)
    end
  end

  @doc """
  Runs `fun` behind a point: returns the injected error, or the result of
  `fun` when the point passes.
  """
  @spec run(point_name(), map(), (-> result)) :: result | {:error, term()} when result: var
  def run(name, metadata \\ %{}, fun) when is_function(fun, 0) do
    with :ok <- point(name, metadata), do: fun.()
  end

  @doc """
  Injects `action` at point `name` and returns a reference for `clear/1`.

  Raises `ArgumentError` for an invalid point name, action or option.
  """
  @spec inject(point_name(), action(), options()) :: reference()
  def inject(name, action, opts \\ []) do
    validate_name!(name)
    validate_action!(action)
    opts = Keyword.validate!(opts, times: :infinity, when: nil, scope: :owner)

    rule = %{
      ref: make_ref(),
      action: action,
      scope: scope!(opts[:scope]),
      times: times!(opts[:times]),
      when: predicate!(opts[:when]),
      hits: :atomics.new(1, signed: false)
    }

    Server.add(name, rule)
  end

  @doc "Makes point `name` return `{:error, reason}`."
  @spec error_at(point_name(), term(), options()) :: reference()
  def error_at(name, reason, opts \\ []), do: inject(name, {:error, reason}, opts)

  @doc "Makes point `name` raise `AB.Observe.Fault.Error` or `exception`."
  @spec raise_at(point_name(), Exception.t() | nil, options()) :: reference()
  def raise_at(name, exception \\ nil, opts \\ [])
  def raise_at(name, nil, opts), do: inject(name, :raise, opts)
  def raise_at(name, exception, opts), do: inject(name, {:raise, exception}, opts)

  @doc "Makes point `name` sleep `ms` on `clock` before returning `:ok`."
  @spec delay_at(point_name(), AB.Observe.Clock.t(), non_neg_integer(), options()) :: reference()
  def delay_at(name, clock, ms, opts \\ []), do: inject(name, {:delay, clock, ms}, opts)

  @doc """
  Makes point `name` crash the calling process: `:kill` sends an
  untrappable kill, any other reason exits with it (default
  `{:injected_fault, name}`).
  """
  @spec crash_at(point_name(), :kill | term(), options()) :: reference()
  def crash_at(name, reason \\ nil, opts \\ [])
  def crash_at(name, nil, opts), do: inject(name, :crash, opts)
  def crash_at(name, :kill, opts), do: inject(name, :kill, opts)
  def crash_at(name, reason, opts), do: inject(name, {:crash, reason}, opts)

  @doc "Removes one injection. Safe to call more than once."
  @spec clear(reference()) :: :ok
  def clear(ref) when is_reference(ref), do: Server.clear(ref)

  @doc "Removes every injection at every point."
  @spec clear_all() :: :ok
  def clear_all, do: Server.clear_all()

  @doc "Returns how many times the injection `ref` has fired."
  @spec hits(reference()) :: non_neg_integer()
  def hits(ref) when is_reference(ref), do: Server.hits(ref)

  defp fire(name, rules, metadata) do
    case Enum.find(rules, &applies?(&1, metadata)) do
      nil -> :ok
      rule -> act(name, rule.action, metadata)
    end
  end

  defp applies?(rule, metadata) do
    in_scope?(rule.scope) and matches?(rule.when, metadata) and claim(rule)
  end

  # Claimed last so a rule that does not apply never uses up a hit.
  defp claim(%{times: :infinity, hits: hits}), do: :atomics.add_get(hits, 1, 1) > 0
  defp claim(%{times: times, hits: hits}), do: :atomics.add_get(hits, 1, 1) <= times

  defp in_scope?(:global), do: true
  defp in_scope?({:pids, pids}), do: self() in pids

  defp in_scope?({:owner, owner}) do
    self() == owner or owner in Process.get(:"$callers", []) or
      owner in Process.get(:"$ancestors", [])
  end

  defp matches?(nil, _metadata), do: true
  defp matches?(fun, metadata), do: fun.(metadata) == true

  defp act(name, action, metadata) do
    Telemetry.execute([:ab, :observe, :fault, :triggered], %{count: 1}, %{
      point: name,
      action: kind(action)
    })

    case action do
      {:error, _reason} = error -> error
      :raise -> raise AB.Observe.Fault.Error, point: name
      {:raise, exception} -> raise exception
      {:delay, clock, ms} -> AB.Observe.Clock.sleep(clock, ms)
      :crash -> exit({:injected_fault, name})
      {:crash, reason} -> exit(reason)
      :kill -> Process.exit(self(), :kill)
      {:apply, fun} -> fun.(metadata)
    end
  end

  defp kind(action) when is_atom(action), do: action
  defp kind({kind, _}), do: kind
  defp kind({kind, _, _}), do: kind

  defp validate_name!(name) when is_atom(name), do: :ok

  defp validate_name!([_ | _] = name) when length(name) >= 0 do
    if Enum.all?(name, &is_atom/1), do: :ok, else: invalid!("point name", name)
  end

  defp validate_name!(name), do: invalid!("point name", name)

  defp validate_action!(action) do
    valid =
      case action do
        {:error, _} -> true
        :raise -> true
        {:raise, exception} -> is_exception(exception)
        {:delay, {module, _}, ms} -> is_atom(module) and is_integer(ms) and ms >= 0
        :crash -> true
        {:crash, _} -> true
        :kill -> true
        {:apply, fun} -> is_function(fun, 1)
        _ -> false
      end

    if valid, do: :ok, else: invalid!("action", action)
  end

  defp scope!(:owner), do: {:owner, self()}
  defp scope!(:global), do: :global

  defp scope!({:pids, pids} = scope) when length(pids) >= 0 do
    if Enum.all?(pids, &is_pid/1), do: scope, else: invalid!("scope", scope)
  end

  defp scope!(scope), do: invalid!("scope", scope)

  defp times!(:infinity), do: :infinity
  defp times!(times) when is_integer(times) and times > 0, do: times
  defp times!(times), do: invalid!(":times", times)

  defp predicate!(nil), do: nil
  defp predicate!(fun) when is_function(fun, 1), do: fun
  defp predicate!(fun), do: invalid!(":when", fun)

  defp invalid!(what, value) do
    raise ArgumentError, "invalid fault #{what}: #{inspect(value, limit: 5)}"
  end
end
