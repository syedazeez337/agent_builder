defmodule AB.Process.Guardian do
  @moduledoc false
  use GenServer
  require Logger

  alias AB.Process.Transport

  @boot_timeout 18_000
  @retry_min 100
  @retry_max 4_000

  def start_link(opts) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, if(name, do: [name: name], else: []))
  end

  def session(server \\ __MODULE__), do: GenServer.call(server, :session, @boot_timeout + 1_000)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    Process.set_label(:ab_process_guardian)
    Logger.metadata(rung: 2, component: :process_guardian)

    state = %{
      phase: :booting,
      port: nil,
      monitor: nil,
      timer: nil,
      waiters: [],
      dir: nil,
      retry: @retry_min,
      root: Keyword.fetch!(opts, :root),
      helper: Keyword.fetch!(opts, :helper),
      open: Keyword.get(opts, :open, &Transport.helper/4)
    }

    {:ok, state, {:continue, :start}}
  end

  @impl true
  def handle_continue(:start, %{root: {:error, reason}} = state),
    do: invalid_configuration(state, reason)

  def handle_continue(:start, %{helper: {:error, reason}} = state),
    do: invalid_configuration(state, reason)

  def handle_continue(:start, state) do
    start_attempt(state)
  end

  defp invalid_configuration(state, reason) do
    report(reason)
    {:noreply, %{state | phase: :configuration_error}}
  end

  defp start_attempt(state) do
    id = Transport.id()

    with {:ok, root} <- state.root,
         {:ok, helper} <- state.helper,
         {:ok, port} <- state.open.(helper, "guardian", id, [{"AB_PROCESS_ROOT", root}]) do
      monitor = Port.monitor(port)
      timer = Process.send_after(self(), {:boot_timeout, monitor}, @boot_timeout)

      {:noreply,
       %{
         state
         | phase: :booting,
           port: port,
           monitor: monitor,
           dir: Path.join(root, "s-" <> id),
           timer: timer
       }}
    else
      {:error, reason} -> {:noreply, retry(state, reason)}
    end
  end

  @impl true
  def handle_call(:session, _from, %{phase: :ready} = state),
    do: {:reply, {:ok, session_value(state)}, state}

  def handle_call(:session, from, %{phase: :booting, waiters: waiters} = state)
      when length(waiters) < 32,
      do: {:noreply, %{state | waiters: [from | waiters]}}

  def handle_call(:session, _from, %{phase: :booting} = state),
    do: {:reply, {:error, :overloaded}, state}

  def handle_call(:session, _from, state), do: {:reply, {:error, :guardian_unavailable}, state}

  @impl true
  def handle_info({port, {:data, {:eol, "READY"}}}, %{port: port, phase: :booting} = state) do
    Process.cancel_timer(state.timer)
    Enum.each(state.waiters, &GenServer.reply(&1, {:ok, session_value(state)}))
    report(:ready)
    {:noreply, %{state | phase: :ready, waiters: []}}
  end

  def handle_info({port, {:data, {:eol, "PENDING"}}}, %{port: port} = state) do
    report(:recovery_pending)
    {:noreply, state}
  end

  def handle_info({:boot_timeout, ref}, %{monitor: ref, phase: :booting} = state),
    do: {:noreply, retry(state, :boot_timeout)}

  def handle_info(:retry, %{phase: :backoff} = state), do: start_attempt(state)

  def handle_info({port, {:exit_status, _}}, %{port: port} = state), do: lost(state)
  def handle_info({:DOWN, ref, :port, _, _}, %{monitor: ref} = state), do: lost(state)
  def handle_info({:EXIT, port, _}, %{port: port} = state) when is_port(port), do: lost(state)
  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    close(state.port)
  end

  defp lost(%{phase: :ready} = state) do
    report(:lost)
    {:stop, :normal, state}
  end

  defp lost(%{phase: :booting} = state), do: {:noreply, retry(state, :boot_failed)}
  defp lost(state), do: {:noreply, state}

  defp retry(state, reason) do
    if state.timer, do: Process.cancel_timer(state.timer)
    if state.monitor, do: Port.demonitor(state.monitor, [:flush])
    close(state.port)
    Enum.each(state.waiters, &GenServer.reply(&1, {:error, :guardian_unavailable}))
    report(reason, state.retry)
    Process.send_after(self(), :retry, state.retry)

    %{
      state
      | phase: :backoff,
        port: nil,
        monitor: nil,
        timer: nil,
        waiters: [],
        retry: min(state.retry * 2, @retry_max)
    }
  end

  defp session_value(%{dir: dir, helper: {:ok, helper}}),
    do: %{dir: dir, helper: helper, guardian: self()}

  defp close(port) when is_port(port) do
    if Port.info(port), do: Port.close(port)
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp close(nil), do: :ok

  defp report(outcome, retry_ms \\ 0) do
    :telemetry.execute([:ab, :process, :guardian], %{count: 1, retry_ms: retry_ms}, %{
      outcome: outcome,
      guardian: self()
    })

    Logger.debug("Process guardian state changed", outcome: outcome)
  end
end
