defmodule AB.Observe.Fault.Server do
  @moduledoc """
  Serialises writes to the fault table in `:persistent_term` and removes
  owner-scoped faults when their owner exits.

  Reads never touch this process: `AB.Observe.Fault.point/2` reads
  `:persistent_term` directly. Writes go through one process so that two
  tests injecting at the same point never lose each other's rules.

  The table itself is the durable state. On restart `init/1` rebuilds the
  index and the owner monitors from it, so a crash here loses nothing.
  """

  use GenServer

  @call_timeout 5_000

  @doc "Starts the server. `AB.Observe.Application` starts the only instance."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Adds a rule at point `name` and returns its reference."
  @spec add(AB.Observe.Fault.point_name(), map()) :: reference()
  def add(name, rule), do: GenServer.call(__MODULE__, {:add, name, rule}, @call_timeout)

  @doc "Removes the rule `ref`."
  @spec clear(reference()) :: :ok
  def clear(ref), do: GenServer.call(__MODULE__, {:clear, ref}, @call_timeout)

  @doc "Removes every rule."
  @spec clear_all() :: :ok
  def clear_all, do: GenServer.call(__MODULE__, :clear_all, @call_timeout)

  @doc "Returns how many times rule `ref` fired, or 0 if it is not injected."
  @spec hits(reference()) :: non_neg_integer()
  def hits(ref) do
    case GenServer.call(__MODULE__, {:lookup, ref}, @call_timeout) do
      {:ok, %{hits: hits, times: times}} -> min(:atomics.get(hits, 1), times)
      :error -> 0
    end
  end

  @impl GenServer
  def init(nil) do
    AB.Observe.Label.set(:fault_server)

    state =
      for {{AB.Observe.Fault, name}, rules} <- :persistent_term.get(),
          rule <- rules,
          reduce: %{rules: %{}, owners: %{}} do
        state -> index(state, name, rule)
      end

    {:ok, state}
  end

  @impl GenServer
  def handle_call({:add, name, rule}, _from, state) do
    write(name, [rule | read(name)])
    {:reply, rule.ref, index(state, name, rule)}
  end

  def handle_call({:clear, ref}, _from, state), do: {:reply, :ok, remove(state, ref)}

  def handle_call(:clear_all, _from, state) do
    points = MapSet.new(state.rules, fn {_ref, {name, _rule}} -> name end)
    Enum.each(points, &write(&1, []))

    Enum.each(state.owners, fn {_owner, {monitor, _refs}} ->
      Process.demonitor(monitor, [:flush])
    end)

    {:reply, :ok, %{rules: %{}, owners: %{}}}
  end

  def handle_call({:lookup, ref}, _from, state) do
    reply =
      case state.rules do
        %{^ref => {_name, rule}} -> {:ok, rule}
        _ -> :error
      end

    {:reply, reply, state}
  end

  @impl GenServer
  def handle_info({:DOWN, monitor, :process, owner, _reason}, state) do
    case state.owners do
      %{^owner => {^monitor, refs}} ->
        state = Enum.reduce(refs, state, &remove(&2, &1))
        {:noreply, %{state | owners: Map.delete(state.owners, owner)}}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp index(state, name, rule) do
    state = put_in(state.rules[rule.ref], {name, rule})

    case rule.scope do
      {:owner, owner} -> track_owner(state, owner, rule.ref)
      _ -> state
    end
  end

  defp track_owner(state, owner, ref) do
    case state.owners do
      %{^owner => {monitor, refs}} ->
        put_in(state.owners[owner], {monitor, MapSet.put(refs, ref)})

      _ ->
        put_in(state.owners[owner], {Process.monitor(owner), MapSet.new([ref])})
    end
  end

  defp remove(state, ref) do
    case Map.pop(state.rules, ref) do
      {nil, _rules} ->
        state

      {{name, rule}, rules} ->
        write(name, Enum.reject(read(name), &(&1.ref == ref)))
        untrack_owner(%{state | rules: rules}, rule.scope, ref)
    end
  end

  defp untrack_owner(state, {:owner, owner}, ref) do
    case state.owners do
      %{^owner => {monitor, refs}} ->
        refs = MapSet.delete(refs, ref)

        if MapSet.size(refs) == 0 do
          Process.demonitor(monitor, [:flush])
          %{state | owners: Map.delete(state.owners, owner)}
        else
          put_in(state.owners[owner], {monitor, refs})
        end

      _ ->
        state
    end
  end

  defp untrack_owner(state, _scope, _ref), do: state

  defp read(name), do: :persistent_term.get({AB.Observe.Fault, name}, [])

  defp write(name, []), do: :persistent_term.erase({AB.Observe.Fault, name})
  defp write(name, rules), do: :persistent_term.put({AB.Observe.Fault, name}, rules)
end
