defmodule AB.Process.WarmPool do
  @moduledoc """
  Supervised pool of pre-warmed Windows helper processes for `AB.Process` (#153).

  Each pooled helper boots `pwsh.exe` (or `powershell.exe`), parses `process.ps1`,
  emits the Win32 Job Object P/Invoke assembly, and waits for a single `ASSIGN`
  line on stdin. On checkout, ownership of the OS port is transferred to the
  requesting `AB.Process.Worker` via `Port.connect/2`, preserving full per-command
  Job Object crash isolation while eliminating cold PowerShell startup latency.
  """

  use GenServer

  alias AB.Process.Transport

  @default_size 4
  @boot_timeout_ms 15_000
  @refill_backoff_ms 500
  @max_heap_words 4_000_000

  @doc "Starts the supervised `AB.Process.WarmPool` server."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, if(name, do: [name: name], else: []))
  end

  @doc """
  Checks out a pre-warmed helper port for `owner`, assigns it to `{tcp_port, token, lease}`,
  and transfers port ownership to `owner`. Returns `:empty` if no warm helper is ready.
  """
  @spec checkout(pid(), :inet.port_number(), String.t(), String.t(), GenServer.server()) ::
          {:ok, %{id: String.t(), port: port()}} | :empty
  def checkout(owner, tcp_port, token, lease, server \\ __MODULE__)
      when is_pid(owner) and is_integer(tcp_port) and is_binary(token) and is_binary(lease) do
    if AB.Platform.os_family() == :windows do
      GenServer.call(server, {:checkout, owner, tcp_port, token, lease}, 1_000)
    else
      :empty
    end
  catch
    :exit, _reason -> :empty
  end

  @impl GenServer
  def init(opts) do
    Process.flag(:trap_exit, true)
    Process.flag(:max_heap_size, %{size: @max_heap_words, kill: true, error_logger: false})
    Process.set_label(:ab_process_warm_pool)
    Logger.metadata(rung: 2, component: :process_warm_pool)

    enabled? =
      AB.Platform.os_family() == :windows and
        Keyword.get(opts, :enabled, Application.get_env(:ab_process, :warm_pool_enabled, true))

    size =
      if enabled? do
        Keyword.get(opts, :size, Application.get_env(:ab_process, :warm_pool_size, @default_size))
      else
        0
      end

    state = %{
      enabled?: enabled?,
      size: max(size, 0),
      helper: Keyword.fetch!(opts, :helper),
      open: Keyword.get(opts, :open, &Transport.helper/4),
      ready: :queue.new(),
      booting: %{},
      refill_timer: nil
    }

    if enabled? and size > 0 do
      {:ok, state, {:continue, :refill}}
    else
      {:ok, state}
    end
  end

  @impl GenServer
  def handle_continue(:refill, state) do
    {:noreply, fill_pool(state)}
  end

  @impl GenServer
  def handle_call({:checkout, owner, tcp_port, token, lease}, _from, state) do
    case pop_alive_ready(state.ready) do
      {{:ok, %{id: pool_id, port: port}}, rest} ->
        case assign_to_owner(port, owner, tcp_port, token, lease) do
          :ok ->
            :telemetry.execute([:ab, :process, :warm_pool, :checkout], %{count: 1}, %{hit: true})
            state = %{state | ready: rest} |> schedule_refill()
            {:reply, {:ok, %{id: pool_id, port: port}}, state}

          :error ->
            close_port(port)
            :telemetry.execute([:ab, :process, :warm_pool, :checkout], %{count: 1}, %{hit: false})
            state = %{state | ready: rest} |> schedule_refill()
            {:reply, :empty, state}
        end

      {:empty, rest} ->
        :telemetry.execute([:ab, :process, :warm_pool, :checkout], %{count: 1}, %{hit: false})
        state = %{state | ready: rest} |> schedule_refill()
        {:reply, :empty, state}
    end
  end

  @impl GenServer
  def handle_info(:refill, state) do
    {:noreply, fill_pool(%{state | refill_timer: nil})}
  end

  def handle_info({port, {:data, {:eol, "WARM"}}}, state) do
    case Map.pop(state.booting, port) do
      {nil, _booting} ->
        {:noreply, state}

      {%{id: id, timer: timer}, booting} ->
        Process.cancel_timer(timer)
        ready = :queue.in(%{id: id, port: port}, state.ready)
        {:noreply, %{state | booting: booting, ready: ready}}
    end
  end

  def handle_info({port, {:exit_status, _status}}, state) do
    {:noreply, drop_port(state, port)}
  end

  def handle_info({:EXIT, port, _reason}, state) when is_port(port) do
    {:noreply, drop_port(state, port)}
  end

  def handle_info({:boot_timeout, port}, state) do
    case Map.pop(state.booting, port) do
      {nil, _booting} ->
        {:noreply, state}

      {%{timer: _timer}, booting} ->
        close_port(port)
        {:noreply, %{state | booting: booting} |> schedule_refill(@refill_backoff_ms)}
    end
  end

  def handle_info(_other, state) do
    {:noreply, state}
  end

  @impl GenServer
  def terminate(_reason, state) do
    Enum.each(Map.keys(state.booting), &close_port/1)

    state.ready
    |> :queue.to_list()
    |> Enum.each(fn %{port: port} -> close_port(port) end)

    :ok
  end

  defp fill_pool(%{enabled?: false} = state), do: state
  defp fill_pool(%{helper: {:error, _}} = state), do: state

  defp fill_pool(state) do
    current = :queue.len(state.ready) + map_size(state.booting)
    needed = max(state.size - current, 0)

    if needed == 0 do
      state
    else
      Enum.reduce_while(1..needed, state, fn _i, acc ->
        case spawn_warm(acc) do
          {:ok, next_acc} -> {:cont, next_acc}
          :error -> {:halt, schedule_refill(acc, @refill_backoff_ms)}
        end
      end)
    end
  end

  defp spawn_warm(%{helper: {:ok, helper}, open: open} = state) do
    pool_id = Transport.id()

    case open.(helper, "warm_worker", pool_id, []) do
      {:ok, port} ->
        timer = Process.send_after(self(), {:boot_timeout, port}, @boot_timeout_ms)
        booting = Map.put(state.booting, port, %{id: pool_id, timer: timer})
        {:ok, %{state | booting: booting}}

      {:error, _reason} ->
        :error
    end
  end

  defp pop_alive_ready(queue) do
    case :queue.out(queue) do
      {:empty, q} ->
        {:empty, q}

      {{:value, %{port: port} = entry}, rest} ->
        if Port.info(port, :os_pid) != nil do
          {{:ok, entry}, rest}
        else
          pop_alive_ready(rest)
        end
    end
  end

  defp assign_to_owner(port, owner, tcp_port, token, lease) do
    if Process.alive?(owner) and Port.info(port, :os_pid) != nil do
      # Transfer ownership before sending ASSIGN so any stdout/exit messages
      # produced after ASSIGN are delivered directly to the worker.
      Port.connect(port, owner)
      line = "ASSIGN #{tcp_port} #{token} #{lease}\n"
      Port.command(port, line)
      Process.unlink(port)
      :ok
    else
      :error
    end
  rescue
    ArgumentError -> :error
  end

  defp drop_port(state, port) do
    {booting, was_booting?} =
      case Map.pop(state.booting, port) do
        {nil, map} ->
          {map, false}

        {%{timer: timer}, map} ->
          Process.cancel_timer(timer)
          {map, true}
      end

    ready = :queue.filter(fn %{port: p} -> p != port end, state.ready)
    state = %{state | booting: booting, ready: ready}

    if was_booting? do
      schedule_refill(state, @refill_backoff_ms)
    else
      schedule_refill(state)
    end
  end

  defp schedule_refill(state, delay_ms \\ 0)

  defp schedule_refill(%{enabled?: false} = state, _delay_ms), do: state

  defp schedule_refill(%{refill_timer: nil} = state, delay_ms) do
    timer =
      if delay_ms <= 0 do
        send(self(), :refill)
        make_ref()
      else
        Process.send_after(self(), :refill, delay_ms)
      end

    %{state | refill_timer: timer}
  end

  defp schedule_refill(state, _delay_ms), do: state

  defp close_port(port) when is_port(port) do
    if Port.info(port) != nil, do: Port.close(port)
    :ok
  rescue
    ArgumentError -> :ok
  end
end
