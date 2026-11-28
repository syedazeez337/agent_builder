defmodule AB.HTTP.Server.Registrar do
  @moduledoc """
  Records bound listener endpoints and ports into the server's runtime ETS
  table after all Bandit listeners start, and monitors each inner
  `ThousandIsland.Listener` process before reading port info so an inner
  socket-owner restart refreshes the Host allowlist without missing a rebind.
  """

  use GenServer

  alias AB.HTTP.Bind
  alias AB.Observe.Fault
  alias AB.Observe.Label
  alias AB.Observe.Telemetry

  @call_timeout 5_000
  @rebind_retry_ms 25
  @max_rebind_attempts 80

  @type listener_entry :: %{
          ip: Bind.ip(),
          port: 1..65_535,
          address: String.t(),
          authority: String.t(),
          url: String.t()
        }

  @type start_option ::
          {:server_id, Label.id()}
          | {:listener_names, [GenServer.name()]}
          | {:runtime_table, :ets.tid() | atom()}
          | {:runtime_key_prefix, term()}

  @doc "Starts the registrar and schedules initial listener registration."
  @spec start_link([start_option()]) :: GenServer.on_start()
  def start_link(opts) do
    server_id = Keyword.fetch!(opts, :server_id)
    name = via(server_id)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Returns the `AB.HTTP.Registry` via tuple for a server's registrar."
  @spec via(Label.id()) :: GenServer.name()
  def via(server_id), do: {:via, Registry, {AB.HTTP.Registry, {:registrar, server_id}}}

  @doc """
  Waits until the registrar finishes its initial registration and publishes
  listener info, or returns the registration failure reason.
  """
  @spec await_ready(Label.id(), pos_integer()) :: {:ok, [listener_entry()]} | {:error, term()}
  def await_ready(server_id, timeout \\ @call_timeout) do
    GenServer.call(via(server_id), :await_ready, timeout)
  catch
    :exit, {:timeout, _} -> {:error, :init_timeout}
    :exit, reason -> {:error, {:registrar_unavailable, reason}}
  end

  @doc """
  Re-queries all Bandit listeners and refreshes the runtime ETS table.
  """
  @spec refresh(Label.id()) :: {:ok, [listener_entry()]} | {:error, term()}
  def refresh(server_id) do
    GenServer.call(via(server_id), :refresh, @call_timeout)
  catch
    :exit, reason -> {:error, {:registrar_unavailable, reason}}
  end

  @impl GenServer
  def init(opts) do
    server_id = Keyword.fetch!(opts, :server_id)
    listener_names = Keyword.fetch!(opts, :listener_names)
    runtime_table = Keyword.fetch!(opts, :runtime_table)
    runtime_key_prefix = Keyword.get(opts, :runtime_key_prefix)

    Label.set(:http_registrar, server_id)

    base = %{
      server_id: server_id,
      listener_names: listener_names,
      runtime_table: runtime_table,
      runtime_key_prefix: runtime_key_prefix,
      monitors: %{},
      by_name: %{},
      refresh_timer: nil,
      status: :starting,
      listeners: nil
    }

    # Run registration in handle_continue so a stalled registration fault point
    # never blocks ListenersSupervisor, Server, or AB.HTTP.ServerSupervisor.
    {:ok, base, {:continue, :register}}
  end

  @impl GenServer
  def handle_continue(:register, state) do
    case Fault.point([:http, :server, :register], %{server_id: state.server_id}) do
      :ok ->
        case sync_listeners(state) do
          {:ok, listeners, next_state} ->
            count = length(listeners)

            Telemetry.execute([:ab, :http, :server, :started], %{listeners: count}, %{
              rung: 14,
              server_id: state.server_id
            })

            {:noreply, %{next_state | status: :ready, listeners: listeners}}

          {:error, reason} ->
            next = schedule_rebind_refresh(state, 1)
            {:noreply, %{next | status: {:failed, reason}}}
        end

      {:error, reason} ->
        {:noreply, %{state | status: {:failed, reason}}}
    end
  end

  @impl GenServer
  def handle_call(:await_ready, _from, %{status: :ready, listeners: listeners} = state) do
    {:reply, {:ok, listeners}, state}
  end

  def handle_call(:await_ready, _from, %{status: {:failed, reason}} = state) do
    {:reply, {:error, reason}, state}
  end

  def handle_call(:await_ready, _from, state) do
    case sync_listeners(state) do
      {:ok, listeners, next_state} ->
        {:reply, {:ok, listeners}, %{next_state | status: :ready, listeners: listeners}}

      {:error, reason} ->
        {:reply, {:error, reason}, %{state | status: {:failed, reason}}}
    end
  end

  def handle_call(:refresh, _from, state) do
    case sync_listeners(state) do
      {:ok, listeners, next_state} ->
        {:reply, {:ok, listeners}, %{next_state | status: :ready, listeners: listeners}}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @impl GenServer
  def handle_info({:DOWN, mon, :process, _pid, _reason}, state) do
    case Map.pop(state.monitors, mon) do
      {nil, _monitors} ->
        {:noreply, state}

      {{listener_name, pid}, monitors} ->
        by_name =
          case Map.get(state.by_name, listener_name) do
            {^pid, ^mon} -> Map.delete(state.by_name, listener_name)
            _ -> state.by_name
          end

        next = schedule_rebind_refresh(%{state | monitors: monitors, by_name: by_name}, 1)
        {:noreply, next}
    end
  end

  def handle_info({:rebind_refresh, attempt}, state) do
    state = %{state | refresh_timer: nil}

    case sync_listeners(state) do
      {:ok, listeners, next_state} ->
        if map_size(next_state.by_name) < length(next_state.listener_names) and
             attempt < @max_rebind_attempts do
          {:noreply,
           schedule_rebind_refresh(
             %{next_state | status: :ready, listeners: listeners},
             attempt + 1
           )}
        else
          Telemetry.execute([:ab, :http, :server, :started], %{listeners: length(listeners)}, %{
            rung: 14,
            server_id: next_state.server_id
          })

          {:noreply, %{next_state | status: :ready, listeners: listeners}}
        end

      {:error, _reason} when attempt < @max_rebind_attempts ->
        {:noreply, schedule_rebind_refresh(state, attempt + 1)}

      {:error, _reason} ->
        {:noreply, state}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  # Monitor inner listener PIDs BEFORE reading port info, then verify the PID
  # did not change mid-read so a rebind can never be missed.
  defp sync_listeners(state) do
    state = ensure_inner_monitors(state)
    before_pids = Map.new(state.by_name, fn {name, {pid, _mon}} -> {name, pid} end)

    with {:ok, listeners} <-
           record_listeners(state.listener_names, state.runtime_table, state.runtime_key_prefix) do
      state = ensure_inner_monitors(state)
      after_pids = Map.new(state.by_name, fn {name, {pid, _mon}} -> {name, pid} end)

      next_state =
        if before_pids != after_pids do
          schedule_rebind_refresh(state, 1)
        else
          state
        end

      {:ok, listeners, next_state}
    end
  end

  defp ensure_inner_monitors(state) do
    Enum.reduce(state.listener_names, state, fn listener_name, acc ->
      case inner_listener_pid(listener_name) do
        pid when is_pid(pid) ->
          case Map.get(acc.by_name, listener_name) do
            {^pid, _mon} ->
              acc

            {_old_pid, old_mon} ->
              Process.demonitor(old_mon, [:flush])
              mon = Process.monitor(pid)

              %{
                acc
                | monitors:
                    acc.monitors
                    |> Map.delete(old_mon)
                    |> Map.put(mon, {listener_name, pid}),
                  by_name: Map.put(acc.by_name, listener_name, {pid, mon})
              }

            nil ->
              mon = Process.monitor(pid)

              %{
                acc
                | monitors: Map.put(acc.monitors, mon, {listener_name, pid}),
                  by_name: Map.put(acc.by_name, listener_name, {pid, mon})
              }
          end

        nil ->
          acc
      end
    end)
  end

  defp schedule_rebind_refresh(%{refresh_timer: nil} = state, attempt) do
    timer = Process.send_after(self(), {:rebind_refresh, attempt}, @rebind_retry_ms)
    %{state | refresh_timer: timer}
  end

  defp schedule_rebind_refresh(state, _attempt), do: state

  defp inner_listener_pid(listener_name) do
    with sup_pid when is_pid(sup_pid) <- GenServer.whereis(listener_name),
         children when is_list(children) <- Supervisor.which_children(sup_pid),
         {:listener, pid, :worker, _mods} when is_pid(pid) <- List.keyfind(children, :listener, 0) do
      pid
    else
      _ -> nil
    end
  catch
    :exit, _reason -> nil
  end

  defp record_listeners(listener_names, runtime_table, prefix) do
    with {:ok, listeners} <- fetch_all(listener_names) do
      ports = MapSet.new(listeners, & &1.port)
      listeners_key = if is_nil(prefix), do: :listeners, else: {prefix, :listeners}
      ports_key = if is_nil(prefix), do: :ports, else: {prefix, :ports}
      :ets.insert(runtime_table, [{listeners_key, listeners}, {ports_key, ports}])
      {:ok, listeners}
    end
  rescue
    ArgumentError -> {:error, :runtime_table_unavailable}
  end

  defp fetch_all(listener_names) do
    listener_names
    |> Enum.reduce_while({:ok, []}, fn listener_name, {:ok, acc} ->
      case fetch_one(listener_name) do
        {:ok, entry} -> {:cont, {:ok, [entry | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, entries} -> {:ok, Enum.reverse(entries)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp fetch_one(listener_name) do
    case GenServer.whereis(listener_name) do
      pid when is_pid(pid) ->
        case ThousandIsland.listener_info(pid) do
          {:ok, {ip, port}} when is_integer(port) and port in 1..65_535 ->
            if Bind.loopback_ip?(ip) do
              authority = Bind.format_authority(ip, port)

              {:ok,
               %{
                 ip: ip,
                 port: port,
                 address: Bind.format_ip(ip),
                 authority: authority,
                 url: "http://#{authority}"
               }}
            else
              {:error, {:non_loopback_listener, ip}}
            end

          other ->
            {:error, {:listener_info_failed, other}}
        end

      nil ->
        {:error, :listener_not_found}
    end
  catch
    :exit, reason -> {:error, {:listener_unavailable, reason}}
  end
end
