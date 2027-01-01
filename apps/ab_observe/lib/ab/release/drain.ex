defmodule AB.Release.Drain do
  @moduledoc """
  Graceful shutdown and drain coordinator for `mix release` nodes (Rung 28, B14).

  Registers drain hooks (for example stopping HTTP admission or checkpointing
  active factory/team runs) and executes them with bounded timeouts on shutdown.
  """

  use GenServer

  @default_drain_timeout_ms 5_000

  @doc "Starts the drain coordinator."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Registers a named 0-arity drain hook."
  @spec register(String.t(), (-> term()), GenServer.server()) :: :ok
  def register(id, fun, server \\ __MODULE__) when is_binary(id) and is_function(fun, 0) do
    GenServer.call(server, {:register, id, fun}, 5_000)
  end

  @doc "Executes all registered drain hooks with bounded timeout."
  @spec drain(GenServer.server(), pos_integer()) ::
          {:ok, %{drained: non_neg_integer(), errors: non_neg_integer()}}
  def drain(server \\ __MODULE__, timeout_ms \\ @default_drain_timeout_ms) do
    GenServer.call(server, {:drain, timeout_ms}, timeout_ms + 5_000)
  end

  @impl true
  def init(_opts) do
    Process.flag(:trap_exit, true)
    Process.set_label(:ab_release_drain)
    {:ok, %{hooks: %{}, order: [], drained?: false}}
  end

  @impl true
  def handle_call({:register, id, fun}, _from, state) do
    order = if id in state.order, do: state.order, else: [id | state.order]
    {:reply, :ok, %{state | hooks: Map.put(state.hooks, id, fun), order: order}}
  end

  def handle_call({:drain, timeout_ms}, _from, state) do
    {summary, next_state} = run_drain(state, timeout_ms)
    {:reply, {:ok, summary}, next_state}
  end

  @impl true
  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if not state.drained? do
      _ = run_drain(state, @default_drain_timeout_ms)
    end

    :ok
  end

  defp run_drain(state, timeout_ms) do
    started = System.monotonic_time()

    {drained, errors} =
      Enum.reduce(state.order, {0, 0}, fn id, {ok_acc, err_acc} ->
        fun = Map.fetch!(state.hooks, id)
        task = Task.async(fn -> fun.() end)

        case Task.yield(task, timeout_ms) || Task.shutdown(task, :brutal_kill) do
          {:ok, _} -> {ok_acc + 1, err_acc}
          _ -> {ok_acc, err_acc + 1}
        end
      end)

    :telemetry.execute(
      [:ab, :release, :drain],
      %{duration: System.monotonic_time() - started, drained: drained, errors: errors},
      %{rung: 28}
    )

    {%{drained: drained, errors: errors}, %{state | drained?: true}}
  end
end
