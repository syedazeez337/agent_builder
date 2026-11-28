defmodule AB.HTTPC.CircuitBreaker do
  @moduledoc """
  Per-host circuit breaker implemented as a `:gen_statem` state machine.

  ## States and transitions

    * `:closed` - requests pass. Failures within `:failure_window_ms` are
      counted; reaching `:failure_threshold` transitions to `:open`.
    * `:open` - requests are rejected immediately with
      `{:error, {:circuit_open, remaining_ms}}`. After `:open_timeout_ms` of
      monotonic clock time, transitions to `:half_open`.
    * `:half_open` - allows up to `:half_open_max_probes` monitored probe
      requests. Reaching `:half_open_success_threshold` transitions back to
      `:closed`; any probe failure or probe process crash immediately re-opens
      the circuit.

  Breaker state snapshots are written to the Supervisor-owned ETS table so a
  process crash and restart preserves an open circuit (B3, W1, W3). All timers
  use `AB.Observe.Clock` monotonic time so wall-clock jumps never trip or
  prematurely close a breaker (B16, W7).
  """

  @behaviour :gen_statem

  alias AB.HTTPC.Telemetry
  alias AB.Observe.{Clock, Label}

  @call_timeout 5_000
  @max_heap_words 4 * 1024 * 1024

  @default_failure_threshold 5
  @default_failure_window_ms 30_000
  @default_open_timeout_ms 15_000
  @default_half_open_max_probes 1
  @default_half_open_success_threshold 1
  @default_idle_ttl_ms 300_000

  @type state_name :: :closed | :open | :half_open
  @type probe_token :: :pass | reference()

  @type config :: %{
          failure_threshold: pos_integer(),
          failure_window_ms: pos_integer(),
          open_timeout_ms: pos_integer(),
          half_open_max_probes: pos_integer(),
          half_open_success_threshold: pos_integer(),
          idle_ttl_ms: pos_integer()
        }

  @doc "Validates and builds a circuit breaker configuration map."
  @spec config(keyword() | map()) :: config()
  def config(opts \\ [])

  def config(opts) when is_map(opts), do: opts |> Map.to_list() |> config()

  def config(opts) when is_list(opts) do
    opts =
      Keyword.validate!(opts,
        failure_threshold: @default_failure_threshold,
        failure_window_ms: @default_failure_window_ms,
        open_timeout_ms: @default_open_timeout_ms,
        half_open_max_probes: @default_half_open_max_probes,
        half_open_success_threshold: @default_half_open_success_threshold,
        idle_ttl_ms: @default_idle_ttl_ms
      )

    for key <- [
          :failure_threshold,
          :failure_window_ms,
          :open_timeout_ms,
          :half_open_max_probes,
          :half_open_success_threshold,
          :idle_ttl_ms
        ] do
      val = opts[key]

      unless is_integer(val) and val > 0 do
        raise ArgumentError, "invalid circuit breaker option #{inspect(key)}: #{inspect(val)}"
      end
    end

    Map.new(opts)
  end

  @doc "Returns a supervision child specification for a host circuit breaker."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) when is_list(opts) do
    host = Keyword.fetch!(opts, :host)

    %{
      id: {__MODULE__, host},
      start: {__MODULE__, :start_link, [opts]},
      restart: :transient,
      shutdown: 5_000,
      type: :worker
    }
  end

  @doc "Starts and registers a circuit breaker process for a single host."
  @spec start_link(keyword()) :: :gen_statem.start_ret()
  def start_link(opts) when is_list(opts) do
    registry = Keyword.fetch!(opts, :registry)
    host = Keyword.fetch!(opts, :host)
    via = {:via, Registry, {registry, {:breaker, host}}}
    :gen_statem.start_link(via, __MODULE__, opts, [])
  end

  @doc """
  Looks up or lazily starts the supervised circuit breaker for `host` under
  `breaker_sup`.
  """
  @spec ensure_started(map(), String.t()) :: {:ok, pid()} | {:error, term()}
  def ensure_started(client_config, host) when is_binary(host) do
    case Registry.lookup(client_config.registry, {:breaker, host}) do
      [{pid, _value}] ->
        {:ok, pid}

      [] ->
        opts = [
          registry: client_config.registry,
          host: host,
          clock: client_config.clock,
          table: client_config.tables.breakers,
          config: client_config.circuit_breaker
        ]

        case DynamicSupervisor.start_child(client_config.breaker_sup, {__MODULE__, opts}) do
          {:ok, pid} -> {:ok, pid}
          {:error, {:already_started, pid}} -> {:ok, pid}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  @doc """
  Checks whether a request for `owner_pid` may proceed through the breaker.

  Returns `{:ok, :pass}` when closed, `{:ok, probe_ref}` when granted a
  half-open probe slot, or `{:error, {:circuit_open, remaining_ms}}` /
  `{:error, {:circuit_half_open, 0}}` when rejected.
  """
  @spec allow(pid(), pid(), pos_integer()) ::
          {:ok, probe_token()}
          | {:error,
             {:circuit_open, non_neg_integer()} | {:circuit_half_open, 0} | :breaker_unavailable}
  def allow(pid, owner_pid \\ self(), timeout \\ @call_timeout)
      when is_pid(pid) and is_pid(owner_pid) and is_integer(timeout) and timeout > 0 do
    req_ref = make_ref()

    try do
      :gen_statem.call(pid, {:allow, req_ref, owner_pid}, timeout)
    catch
      :exit, {:timeout, _reason} ->
        :gen_statem.cast(pid, {:cancel_allow, req_ref})
        {:error, :breaker_unavailable}

      :exit, _reason ->
        {:error, :breaker_unavailable}
    end
  end

  @doc "Records a successful request outcome."
  @spec record_success(pid(), probe_token(), pos_integer()) :: :ok
  def record_success(pid, token \\ :pass, timeout \\ @call_timeout)
      when is_pid(pid) and is_integer(timeout) and timeout > 0 do
    :gen_statem.call(pid, {:record, :success, token}, timeout)
  catch
    :exit, _reason -> :ok
  end

  @doc "Records a failed request outcome (transport, timeout, TLS, or 5xx)."
  @spec record_failure(pid(), probe_token(), pos_integer()) :: :ok
  def record_failure(pid, token \\ :pass, timeout \\ @call_timeout)
      when is_pid(pid) and is_integer(timeout) and timeout > 0 do
    :gen_statem.call(pid, {:record, :failure, token}, timeout)
  catch
    :exit, _reason -> :ok
  end

  @doc "Releases a half-open probe slot without counting it as a failure."
  @spec cancel_probe(pid(), probe_token(), pos_integer()) :: :ok
  def cancel_probe(pid, token, timeout \\ @call_timeout)
  def cancel_probe(_pid, :pass, _timeout), do: :ok

  def cancel_probe(pid, probe_ref, timeout)
      when is_pid(pid) and is_reference(probe_ref) and is_integer(timeout) and timeout > 0 do
    :gen_statem.call(pid, {:cancel_probe, probe_ref}, timeout)
  catch
    :exit, _reason -> :ok
  end

  @doc "Returns the current circuit state (`:closed`, `:open`, or `:half_open`)."
  @spec state(pid()) :: state_name()
  def state(pid) when is_pid(pid) do
    :gen_statem.call(pid, :state, @call_timeout)
  end

  @doc "Resets the circuit breaker to `:closed` and clears recorded failures."
  @spec reset(pid()) :: :ok
  def reset(pid) when is_pid(pid) do
    :gen_statem.call(pid, :reset, @call_timeout)
  end

  # --- :gen_statem callbacks ---

  @impl :gen_statem
  def callback_mode, do: :state_functions

  @impl :gen_statem
  def init(opts) do
    Process.flag(:max_heap_size, %{size: @max_heap_words, kill: true, error_logger: true})
    host = Keyword.fetch!(opts, :host)
    Label.set(:httpc_breaker, String.byte_slice(host, 0, 128))

    registry = Keyword.fetch!(opts, :registry)
    clock = Keyword.fetch!(opts, :clock)
    table = Keyword.fetch!(opts, :table)
    cfg = Keyword.fetch!(opts, :config)

    base = %{
      registry: registry,
      host: host,
      clock: clock,
      table: table,
      config: cfg,
      failures: [],
      open_until_ms: nil,
      timer_ref: nil,
      timer_gen: 0,
      idle_timer_ref: nil,
      idle_gen: 0,
      probes: %{},
      probe_monitors: %{},
      req_to_probe: %{},
      probe_to_req: %{},
      probe_successes: 0
    }

    restore_from_ets(base)
  end

  @impl :gen_statem
  def terminate(_reason, _state, data) do
    cancel_open_timer(data)
    cancel_idle_timer(data)
    demonitor_all_probes(data)
    :ok
  end

  # --- State: :closed ---

  @doc false
  def closed({:call, from}, :state, data) do
    {:keep_state, data, [{:reply, from, :closed}]}
  end

  def closed({:call, from}, {:allow, _req_ref, _owner_pid}, data) do
    next_data = refresh_idle_timer(data)
    {:keep_state, next_data, [{:reply, from, {:ok, :pass}}]}
  end

  def closed({:call, from}, {:record, :success, _token}, data) do
    next_data = %{data | failures: []} |> refresh_idle_timer()
    persist(next_data, {:closed, []})
    {:keep_state, next_data, [{:reply, from, :ok}]}
  end

  def closed({:call, from}, {:record, :failure, _token}, data) do
    now_ms = now(data)
    cutoff = now_ms - data.config.failure_window_ms
    failures = [now_ms | Enum.filter(data.failures, &(&1 >= cutoff))]

    if length(failures) >= data.config.failure_threshold do
      next_data = enter_open(data, now_ms, :closed)
      {:next_state, :open, next_data, [{:reply, from, :ok}]}
    else
      next_data = %{data | failures: failures} |> refresh_idle_timer()
      persist(next_data, {:closed, failures})
      {:keep_state, next_data, [{:reply, from, :ok}]}
    end
  end

  def closed({:call, from}, {:cancel_probe, _ref}, data) do
    {:keep_state, data, [{:reply, from, :ok}]}
  end

  def closed({:call, from}, :reset, data) do
    next_data = %{data | failures: []} |> refresh_idle_timer()
    persist(next_data, {:closed, []})
    {:keep_state, next_data, [{:reply, from, :ok}]}
  end

  def closed(:info, {:idle_timeout, gen}, %{idle_gen: gen} = data) do
    now_ms = now(data)
    cutoff = now_ms - data.config.failure_window_ms
    recent = Enum.filter(data.failures, &(&1 >= cutoff))

    if recent == [] do
      Registry.unregister(data.registry, {:breaker, data.host})
      :ets.delete(data.table, data.host)
      {:stop, :normal, %{data | idle_timer_ref: nil, failures: []}}
    else
      next_data = %{data | failures: recent, idle_timer_ref: nil} |> refresh_idle_timer()
      persist(next_data, {:closed, recent})
      {:keep_state, next_data}
    end
  end

  def closed(:cast, _msg, data), do: {:keep_state, data}
  def closed(:info, _msg, data), do: {:keep_state, data}

  # --- State: :open ---

  @doc false
  def open({:call, from}, :state, data) do
    now_ms = now(data)

    if now_ms >= data.open_until_ms do
      next_data = enter_half_open(data, :open)
      {:next_state, :half_open, next_data, [{:reply, from, :half_open}]}
    else
      {:keep_state, data, [{:reply, from, :open}]}
    end
  end

  def open({:call, from}, {:allow, req_ref, owner_pid}, data) do
    now_ms = now(data)

    if now_ms >= data.open_until_ms do
      half_open_data = enter_half_open(data, :open)
      {probe_ref, next_data} = register_probe(half_open_data, owner_pid, req_ref)
      {:next_state, :half_open, next_data, [{:reply, from, {:ok, probe_ref}}]}
    else
      remaining_ms = data.open_until_ms - now_ms
      emit_rejected(data.host, :open, remaining_ms)
      {:keep_state, data, [{:reply, from, {:error, {:circuit_open, remaining_ms}}}]}
    end
  end

  def open({:call, from}, {:record, _outcome, _token}, data) do
    {:keep_state, data, [{:reply, from, :ok}]}
  end

  def open({:call, from}, {:cancel_probe, _ref}, data) do
    {:keep_state, data, [{:reply, from, :ok}]}
  end

  def open({:call, from}, :reset, data) do
    next_data = enter_closed(data, :open)
    {:next_state, :closed, next_data, [{:reply, from, :ok}]}
  end

  def open(:info, {:cooldown_expired, gen}, %{timer_gen: gen} = data) do
    if now(data) >= data.open_until_ms do
      next_data = enter_half_open(%{data | timer_ref: nil}, :open)
      {:next_state, :half_open, next_data}
    else
      {:keep_state, data}
    end
  end

  def open(:cast, _msg, data), do: {:keep_state, data}
  def open(:info, _msg, data), do: {:keep_state, data}

  # --- State: :half_open ---

  @doc false
  def half_open({:call, from}, :state, data) do
    {:keep_state, data, [{:reply, from, :half_open}]}
  end

  def half_open({:call, from}, {:allow, req_ref, owner_pid}, data) do
    if map_size(data.probes) < data.config.half_open_max_probes do
      {probe_ref, next_data} = register_probe(data, owner_pid, req_ref)
      {:keep_state, refresh_idle_timer(next_data), [{:reply, from, {:ok, probe_ref}}]}
    else
      emit_rejected(data.host, :half_open, 0)
      next_data = refresh_idle_timer(data)
      {:keep_state, next_data, [{:reply, from, {:error, {:circuit_half_open, 0}}}]}
    end
  end

  def half_open({:call, from}, {:record, :success, token}, data) do
    if is_reference(token) and Map.has_key?(data.probes, token) do
      next_data = drop_probe(data, token)
      successes = next_data.probe_successes + 1

      if successes >= data.config.half_open_success_threshold do
        closed_data = enter_closed(next_data, :half_open)
        {:next_state, :closed, closed_data, [{:reply, from, :ok}]}
      else
        updated = %{next_data | probe_successes: successes} |> refresh_idle_timer()
        {:keep_state, updated, [{:reply, from, :ok}]}
      end
    else
      # Ignore stale :pass or unknown tokens from pre-open requests.
      {:keep_state, data, [{:reply, from, :ok}]}
    end
  end

  def half_open({:call, from}, {:record, :failure, token}, data) do
    if is_reference(token) and Map.has_key?(data.probes, token) do
      cleaned = drop_probe(data, token)
      next_data = enter_open(cleaned, now(cleaned), :half_open)
      {:next_state, :open, next_data, [{:reply, from, :ok}]}
    else
      {:keep_state, data, [{:reply, from, :ok}]}
    end
  end

  def half_open({:call, from}, {:cancel_probe, probe_ref}, data) do
    next_data = data |> drop_probe(probe_ref) |> refresh_idle_timer()
    {:keep_state, next_data, [{:reply, from, :ok}]}
  end

  def half_open({:call, from}, :reset, data) do
    next_data = enter_closed(data, :half_open)
    {:next_state, :closed, next_data, [{:reply, from, :ok}]}
  end

  def half_open(:info, {:idle_timeout, gen}, %{idle_gen: gen} = data) do
    if map_size(data.probes) == 0 do
      Registry.unregister(data.registry, {:breaker, data.host})
      :ets.delete(data.table, data.host)
      {:stop, :normal, %{data | idle_timer_ref: nil}}
    else
      {:keep_state, refresh_idle_timer(%{data | idle_timer_ref: nil})}
    end
  end

  def half_open(:info, {:DOWN, mon_ref, :process, _pid, _reason}, data) do
    case Map.pop(data.probe_monitors, mon_ref) do
      {nil, _} ->
        {:keep_state, data}

      {probe_ref, next_monitors} ->
        cleaned = %{
          data
          | probes: Map.delete(data.probes, probe_ref),
            probe_monitors: next_monitors
        }

        next_data = enter_open(cleaned, now(cleaned), :half_open)
        {:next_state, :open, next_data}
    end
  end

  def half_open(:cast, {:cancel_allow, req_ref}, data) do
    case Map.get(data.req_to_probe, req_ref) do
      probe_ref when is_reference(probe_ref) ->
        {:keep_state, data |> drop_probe(probe_ref) |> refresh_idle_timer()}

      nil ->
        {:keep_state, data}
    end
  end

  def half_open(:cast, _msg, data), do: {:keep_state, data}
  def half_open(:info, _msg, data), do: {:keep_state, data}

  # --- Internal helpers ---

  defp restore_from_ets(data) do
    now_ms = now(data)

    case :ets.lookup(data.table, data.host) do
      [{_, {:open, open_until_ms}}] when open_until_ms > now_ms ->
        gen = data.timer_gen + 1

        timer_ref =
          Clock.send_after(
            data.clock,
            self(),
            {:cooldown_expired, gen},
            open_until_ms - now_ms
          )

        restored = %{
          data
          | open_until_ms: open_until_ms,
            timer_ref: timer_ref,
            timer_gen: gen
        }

        {:ok, :open, restored}

      [{_, {:open, _expired}}] ->
        persist(data, :half_open)
        {:ok, :half_open, refresh_idle_timer(data)}

      [{_, :half_open}] ->
        {:ok, :half_open, refresh_idle_timer(data)}

      [{_, {:closed, failures}}] when is_list(failures) ->
        cutoff = now_ms - data.config.failure_window_ms
        recent = Enum.filter(failures, &(&1 >= cutoff))
        {:ok, :closed, %{data | failures: recent} |> refresh_idle_timer()}

      _ ->
        {:ok, :closed, refresh_idle_timer(data)}
    end
  end

  defp enter_open(data, now_ms, from_state) do
    cancel_open_timer(data)
    cancel_idle_timer(data)
    demonitor_all_probes(data)
    open_until_ms = now_ms + data.config.open_timeout_ms
    gen = data.timer_gen + 1

    timer_ref =
      Clock.send_after(
        data.clock,
        self(),
        {:cooldown_expired, gen},
        data.config.open_timeout_ms
      )

    next_data = %{
      data
      | failures: [],
        open_until_ms: open_until_ms,
        timer_ref: timer_ref,
        timer_gen: gen,
        idle_timer_ref: nil,
        probes: %{},
        probe_monitors: %{},
        req_to_probe: %{},
        probe_to_req: %{},
        probe_successes: 0
    }

    persist(next_data, {:open, open_until_ms})
    emit_transition(data.host, from_state, :open)
    next_data
  end

  defp enter_half_open(data, from_state) do
    cancel_open_timer(data)

    next_data =
      %{
        data
        | failures: [],
          open_until_ms: nil,
          timer_ref: nil,
          probes: %{},
          probe_monitors: %{},
          req_to_probe: %{},
          probe_to_req: %{},
          probe_successes: 0
      }
      |> refresh_idle_timer()

    persist(next_data, :half_open)
    emit_transition(data.host, from_state, :half_open)
    next_data
  end

  defp enter_closed(data, from_state) do
    cancel_open_timer(data)
    demonitor_all_probes(data)

    next_data =
      %{
        data
        | failures: [],
          open_until_ms: nil,
          timer_ref: nil,
          probes: %{},
          probe_monitors: %{},
          req_to_probe: %{},
          probe_to_req: %{},
          probe_successes: 0
      }
      |> refresh_idle_timer()

    persist(next_data, {:closed, []})
    emit_transition(data.host, from_state, :closed)
    next_data
  end

  defp refresh_idle_timer(data) do
    cancel_idle_timer(data)
    gen = data.idle_gen + 1

    timer_ref =
      Clock.send_after(data.clock, self(), {:idle_timeout, gen}, data.config.idle_ttl_ms)

    %{data | idle_timer_ref: timer_ref, idle_gen: gen}
  end

  defp cancel_idle_timer(%{idle_timer_ref: nil}), do: :ok

  defp cancel_idle_timer(%{clock: clock, idle_timer_ref: ref}) do
    _ = Clock.cancel_timer(clock, ref)
    :ok
  end

  defp register_probe(data, owner_pid, req_ref) do
    probe_ref = make_ref()
    mon_ref = Process.monitor(owner_pid)

    next_data = %{
      data
      | probes: Map.put(data.probes, probe_ref, mon_ref),
        probe_monitors: Map.put(data.probe_monitors, mon_ref, probe_ref),
        req_to_probe: Map.put(data.req_to_probe, req_ref, probe_ref),
        probe_to_req: Map.put(data.probe_to_req, probe_ref, req_ref)
    }

    {probe_ref, next_data}
  end

  defp drop_probe(data, :pass), do: data

  defp drop_probe(data, probe_ref) do
    case Map.pop(data.probes, probe_ref) do
      {nil, _} ->
        data

      {mon_ref, next_probes} ->
        Process.demonitor(mon_ref, [:flush])
        {req_ref, probe_to_req} = Map.pop(data.probe_to_req, probe_ref)

        req_to_probe =
          if req_ref do
            Map.delete(data.req_to_probe, req_ref)
          else
            data.req_to_probe
          end

        %{
          data
          | probes: next_probes,
            probe_monitors: Map.delete(data.probe_monitors, mon_ref),
            req_to_probe: req_to_probe,
            probe_to_req: probe_to_req
        }
    end
  end

  defp cancel_open_timer(%{timer_ref: nil}), do: :ok

  defp cancel_open_timer(%{clock: clock, timer_ref: ref}) do
    _ = Clock.cancel_timer(clock, ref)
    :ok
  end

  defp demonitor_all_probes(%{probes: probes}) do
    Enum.each(probes, fn {_probe_ref, mon_ref} ->
      Process.demonitor(mon_ref, [:flush])
    end)
  end

  defp persist(%{table: table, host: host}, snapshot) do
    :ets.insert(table, {host, snapshot})
    :ok
  end

  defp now(%{clock: clock}), do: Clock.monotonic_time(clock, :millisecond)

  defp emit_transition(host, from, to) do
    Telemetry.emit(
      [:ab, :httpc, :circuit_breaker, :transition],
      %{count: 1},
      %{host: host, from: from, to: to}
    )
  end

  defp emit_rejected(host, state_name, remaining_ms) do
    Telemetry.emit(
      [:ab, :httpc, :circuit_breaker, :rejected],
      %{count: 1, remaining_ms: remaining_ms},
      %{host: host, state: state_name}
    )
  end
end
