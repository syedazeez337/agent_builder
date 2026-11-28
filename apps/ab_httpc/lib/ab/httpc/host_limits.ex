defmodule AB.HTTPC.HostLimits do
  @moduledoc """
  Per-host concurrency limiting and ETS/atomics token-bucket rate limiting.

  ## Design

    * **ETS ownership (B3, B6):** The `leases`, `counts`, and `buckets` ETS
      tables are created and owned by `AB.HTTPC.Supervisor`, so table data
      survives worker crashes.
    * **Concurrency permits (B9, B10, W1, W8):** Every lease is tied to its
      owner process via `Process.monitor/1`. If a caller or stream crashes, the
      permit is automatically reclaimed and handed to the next queued waiter. If
      this process itself restarts, `init/1` scans the `leases` ETS table,
      reclaims permits belonging to dead processes, reconciles the `:atomics`
      in-flight counters, and re-monitors live owners.
    * **Token buckets (B6, B16, W4, W7):** Rate limiting runs lock-free using
      ETS + `:atomics` compare-and-swap on monotonic time from
      `AB.Observe.Clock`. System clock jumps never affect token refill or
      `Retry-After` penalties.
  """

  use GenServer

  alias AB.HTTPC.Telemetry
  alias AB.Observe.{Clock, Fault, Label}

  @call_timeout 5_000
  @max_heap_words 8 * 1024 * 1024
  @cas_retries 64
  @max_burst 100_000
  @max_elapsed_mask 0xFFFFFFFFFF
  @rate_scale 1_000
  @token_cost 1_000_000
  @evicted_flag Bitwise.bsl(1, 63)
  @max_spent Bitwise.bsl(1, 62)
  @sweep_interval_ms 60_000
  @bucket_idle_ttl_ms 300_000
  @stream_outcome_ttl_ms 300_000

  @type rate_limit_config :: %{
          required(:rate_per_second) => pos_integer() | float(),
          required(:burst) => pos_integer()
        }

  @type host_policy :: %{
          max_concurrency: pos_integer(),
          max_waiters: non_neg_integer(),
          rate_limit: rate_limit_config() | nil
        }

  @type tables :: %{
          leases: :ets.tid(),
          counts: :ets.tid(),
          buckets: :ets.tid()
        }

  @doc "Starts the host limits coordinator under `AB.HTTPC.Supervisor`."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    name = Keyword.fetch!(opts, :name)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Returns the current in-flight request count for `host_key` (lock-free read)."
  @spec in_flight(tables(), String.t()) :: non_neg_integer()
  def in_flight(%{counts: counts_table}, host_key) when is_binary(host_key) do
    case :ets.lookup(counts_table, host_key) do
      [{^host_key, atomic}] -> max(:atomics.get(atomic, 1), 0)
      [] -> 0
    end
  end

  @doc """
  Acquires a concurrency permit for `host_key` owned by `owner_pid`.

  Every acquire message carries an absolute monotonic `deadline_ms` on the
  configured `AB.Observe.Clock`. Waits up to `wait_timeout_ms` (capped by
  `deadline_ms`) if the host is currently at its concurrency limit.

  Options:

    * `:clock` - `AB.Observe.Clock.t()` (defaults to `Clock.system()`).
    * `:deadline_ms` - absolute monotonic deadline in milliseconds on `:clock`.
    * `:watch_pid` - optional separate caller process to monitor; aborts
      waiting immediately if it exits before a permit is granted.
  """
  @spec acquire_concurrency(
          GenServer.server(),
          String.t(),
          pid(),
          non_neg_integer(),
          keyword()
        ) ::
          {:ok, reference()}
          | {:error,
             :concurrency_limit_exceeded
             | :concurrency_queue_full
             | :concurrency_wait_timeout
             | :timeout
             | :owner_down
             | :host_limits_unavailable}
  def acquire_concurrency(
        server,
        host_key,
        owner_pid \\ self(),
        wait_timeout_ms \\ 0,
        opts \\ []
      )
      when is_binary(host_key) and is_pid(owner_pid) and is_integer(wait_timeout_ms) and
             wait_timeout_ms >= 0 and is_list(opts) do
    clock = Keyword.get(opts, :clock, Clock.system())
    watch_pid = Keyword.get(opts, :watch_pid)
    now_ms = Clock.monotonic_time(clock, :millisecond)

    {deadline_ms, remaining_ms} =
      case Keyword.get(opts, :deadline_ms) do
        dl when is_integer(dl) ->
          {dl, max(dl - now_ms, 0)}

        nil ->
          budget = wait_timeout_ms + @call_timeout
          {now_ms + budget, budget}
      end

    if remaining_ms == 0 do
      {:error, :timeout}
    else
      effective_wait_ms = min(wait_timeout_ms, remaining_ms)
      wait_deadline_ms = now_ms + effective_wait_ms

      call_timeout =
        if clock == Clock.system() do
          max(remaining_ms, 1)
        else
          @call_timeout
        end

      req_ref = make_ref()

      request =
        {:acquire, req_ref, host_key, owner_pid, deadline_ms, effective_wait_ms, wait_deadline_ms,
         watch_pid}

      try do
        case GenServer.call(server, request, call_timeout) do
          {:ok, lease_ref} ->
            {:ok, lease_ref}

          {:error, reason} = error when reason in [:owner_down, :timeout] ->
            error

          {:error, reason} = error ->
            Telemetry.emit(
              [:ab, :httpc, :host_limits, :concurrency_rejected],
              %{count: 1},
              %{host: host_key, reason: reason}
            )

            error
        end
      catch
        :exit, {:timeout, _reason} ->
          GenServer.cast(server, {:cancel_acquire, req_ref})
          {:error, :timeout}

        :exit, _reason ->
          {:error, :host_limits_unavailable}
      end
    end
  end

  @doc """
  Releases a previously acquired concurrency permit. Safe to call more than once.

  When `tables` is passed, a release racing with a `HostLimits` coordinator
  crash or stall removes the ETS lease without double-decrementing the atomic
  counter and synchronizes with any newly restarted coordinator so permits are
  never stranded.
  """
  @spec release_concurrency(GenServer.server(), reference(), tables() | nil, pos_integer()) :: :ok
  def release_concurrency(server, lease_ref, tables \\ nil, timeout \\ @call_timeout)
      when is_reference(lease_ref) and is_integer(timeout) and timeout > 0 do
    GenServer.call(server, {:release, lease_ref}, timeout)
  catch
    :exit, {:timeout, _} ->
      # Original {:release, lease_ref} is still queued on the stalled coordinator
      # and will decrement once on resume. Delete only from ETS so a crash before
      # resume cannot resurrect this lease.
      delete_lease_in_ets(tables, lease_ref)
      :ok

    :exit, _reason ->
      _ =
        Fault.point([:ab_httpc, :host_limits, :before_fallback_delete], %{
          server: server,
          lease_ref: lease_ref
        })

      delete_lease_in_ets(tables, lease_ref)
      retry_release_if_running(server, lease_ref, timeout)
      :ok
  end

  @doc false
  @spec sweep_idle(GenServer.server()) :: :ok
  def sweep_idle(server) do
    GenServer.call(server, :sweep_idle, @call_timeout)
  catch
    :exit, _reason -> :ok
  end

  @doc """
  Attempts to consume one token from `host_key`'s ETS/atomics token bucket and
  checks any active `Retry-After` block.

  Returns `:ok` or `{:error, {:rate_limited, retry_after_ms}}`.
  """
  @spec take_token(tables(), map(), String.t()) ::
          :ok | {:error, {:rate_limited, non_neg_integer()}}
  def take_token(%{buckets: buckets_table}, config, host_key) when is_binary(host_key) do
    do_take_token(buckets_table, config, host_key, @cas_retries)
  end

  @doc """
  Records a server-requested `Retry-After` backoff window for `host_key` in
  monotonic time so concurrent callers respect it without tight loops.
  """
  @spec penalize(tables(), map(), String.t(), non_neg_integer()) :: :ok
  def penalize(_tables, _config, _host_key, 0), do: :ok

  def penalize(%{buckets: buckets_table}, config, host_key, retry_after_ms)
      when is_binary(host_key) and is_integer(retry_after_ms) and retry_after_ms > 0 do
    do_penalize(buckets_table, config, host_key, retry_after_ms, @cas_retries)
  end

  @doc "Validates a rate limit configuration map or keyword list."
  @spec validate_rate_limit!(nil | keyword() | map()) :: rate_limit_config() | nil
  def validate_rate_limit!(nil), do: nil

  def validate_rate_limit!(opts) when is_list(opts) do
    opts |> Map.new() |> validate_rate_limit!()
  end

  def validate_rate_limit!(%{rate_per_second: rate, burst: burst} = map)
      when map_size(map) == 2 and
             ((is_integer(rate) and rate > 0) or (is_float(rate) and rate >= 0.01)) and
             is_integer(burst) and burst in 1..@max_burst do
    %{rate_per_second: rate, burst: burst}
  end

  def validate_rate_limit!(other) do
    raise ArgumentError, "invalid rate_limit config: #{inspect(other)}"
  end

  @doc "Returns the effective concurrency and rate limit policy for `host_key`."
  @spec host_policy(map(), String.t()) :: host_policy()
  def host_policy(config, host_key) do
    overrides = Map.get(config.host_limits, host_key, %{})

    %{
      max_concurrency: Map.get(overrides, :max_concurrency, config.max_concurrency_per_host),
      max_waiters: Map.get(overrides, :max_waiters, config.max_waiters_per_host),
      rate_limit: Map.get(overrides, :rate_limit, config.default_rate_limit)
    }
  end

  # --- GenServer callbacks ---

  @impl GenServer
  def init(opts) do
    Process.flag(:max_heap_size, %{size: @max_heap_words, kill: true, error_logger: true})
    name = Keyword.fetch!(opts, :name)
    Label.set(:httpc_host_limits, String.byte_slice(inspect(name), 0, 128))

    tables = Keyword.fetch!(opts, :tables)
    config = Keyword.fetch!(opts, :config)

    state = %{
      name: name,
      tables: tables,
      config: config,
      lease_monitors: %{},
      monitor_to_lease: %{},
      req_to_lease: %{},
      lease_to_req: %{},
      waiters: %{},
      waiter_index: %{},
      sweep_timer: schedule_sweep(config.clock)
    }

    {:ok, rebuild_from_ets(state)}
  end

  @impl GenServer
  def terminate(_reason, state) do
    if state.sweep_timer, do: Clock.cancel_timer(state.config.clock, state.sweep_timer)
    :ok
  end

  @impl GenServer
  def handle_call(
        {:acquire, req_ref, host_key, owner_pid, deadline_ms, wait_ms, wait_deadline_ms,
         watch_pid},
        {caller_pid, _tag} = from,
        state
      ) do
    now_ms = Clock.monotonic_time(state.config.clock, :millisecond)
    state = drop_expired_waiters(state, host_key, now_ms)
    policy = host_policy(state.config, host_key)
    current = current_count(state.tables.counts, host_key)

    cond do
      acquire_cancelled?(req_ref) or now_ms >= deadline_ms ->
        {:reply, {:error, :timeout}, state}

      dead_pid?(owner_pid) or dead_pid?(caller_pid) or dead_pid?(watch_pid) ->
        {:reply, {:error, :owner_down}, state}

      current < policy.max_concurrency ->
        {lease_ref, next_state} = grant_lease(state, host_key, owner_pid, req_ref)
        {:reply, {:ok, lease_ref}, next_state}

      wait_ms == 0 ->
        {:reply, {:error, :concurrency_limit_exceeded}, state}

      now_ms >= wait_deadline_ms ->
        {:reply, {:error, :concurrency_wait_timeout}, state}

      waiter_count(state, host_key) >= policy.max_waiters ->
        {:reply, {:error, :concurrency_queue_full}, state}

      true ->
        next_state =
          enqueue_waiter(
            state,
            req_ref,
            host_key,
            owner_pid,
            caller_pid,
            watch_pid,
            from,
            deadline_ms,
            wait_deadline_ms,
            now_ms
          )

        {:noreply, next_state}
    end
  end

  def handle_call({:release, lease_ref}, _from, state) do
    {:reply, :ok, release_lease(state, lease_ref)}
  end

  def handle_call(:sweep_idle, _from, state) do
    do_sweep_idle(state)
    {:reply, :ok, state}
  end

  @impl GenServer
  def handle_cast({:cancel_acquire, req_ref}, state) do
    case Map.get(state.req_to_lease, req_ref) do
      lease_ref when is_reference(lease_ref) ->
        {:noreply, release_lease(state, lease_ref)}

      nil ->
        {:noreply, drop_waiter_by_req_ref(state, req_ref)}
    end
  end

  def handle_cast(_msg, state), do: {:noreply, state}

  @impl GenServer
  def handle_info({:DOWN, mon_ref, :process, _pid, _reason}, state) do
    cond do
      Map.has_key?(state.monitor_to_lease, mon_ref) ->
        lease_ref = Map.fetch!(state.monitor_to_lease, mon_ref)
        {:noreply, release_lease(state, lease_ref)}

      Map.has_key?(state.waiter_index, mon_ref) ->
        {:noreply, drop_waiter_by_monitor(state, mon_ref)}

      true ->
        {:noreply, state}
    end
  end

  def handle_info({:wait_timeout, host_key, wait_ref}, state) do
    {:noreply, timeout_waiter(state, host_key, wait_ref)}
  end

  def handle_info(:sweep_idle, state) do
    do_sweep_idle(state)
    {:noreply, %{state | sweep_timer: schedule_sweep(state.config.clock)}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # --- Concurrency helpers ---

  defp rebuild_from_ets(state) do
    entries = :ets.tab2list(state.tables.leases)

    _ =
      Fault.point([:ab_httpc, :host_limits, :rebuild_after_snapshot], %{server: state.name})

    {live_counts, next_state} =
      Enum.reduce(entries, {%{}, state}, fn {lease_ref, host_key, owner_pid}, {counts, acc} ->
        if Process.alive?(owner_pid) do
          mon_ref = Process.monitor(owner_pid)

          acc = %{
            acc
            | lease_monitors: Map.put(acc.lease_monitors, lease_ref, {host_key, mon_ref}),
              monitor_to_lease: Map.put(acc.monitor_to_lease, mon_ref, lease_ref)
          }

          {Map.update(counts, host_key, 1, &(&1 + 1)), acc}
        else
          :ets.delete(state.tables.leases, lease_ref)
          {counts, acc}
        end
      end)

    # Reconcile every existing host atomic counter to exact live count, evicting idle hosts.
    for {host_key, atomic} <- :ets.tab2list(state.tables.counts) do
      case Map.get(live_counts, host_key, 0) do
        0 -> :ets.delete(state.tables.counts, host_key)
        count -> :atomics.put(atomic, 1, count)
      end
    end

    for {host_key, count} <- live_counts do
      atomic = ensure_count_atomic(state.tables.counts, host_key)
      :atomics.put(atomic, 1, count)
    end

    next_state
  end

  defp grant_lease(state, host_key, owner_pid, req_ref) do
    lease_ref = make_ref()
    mon_ref = Process.monitor(owner_pid)
    :ets.insert(state.tables.leases, {lease_ref, host_key, owner_pid})
    atomic = ensure_count_atomic(state.tables.counts, host_key)
    :atomics.add(atomic, 1, 1)

    next_state = %{
      state
      | lease_monitors: Map.put(state.lease_monitors, lease_ref, {host_key, mon_ref}),
        monitor_to_lease: Map.put(state.monitor_to_lease, mon_ref, lease_ref),
        req_to_lease: Map.put(state.req_to_lease, req_ref, lease_ref),
        lease_to_req: Map.put(state.lease_to_req, lease_ref, req_ref)
    }

    {lease_ref, next_state}
  end

  defp release_lease(state, lease_ref) do
    case Map.pop(state.lease_monitors, lease_ref) do
      {nil, _monitors} ->
        :ets.delete(state.tables.leases, lease_ref)
        state

      {{host_key, mon_ref}, lease_monitors} ->
        Process.demonitor(mon_ref, [:flush])
        :ets.delete(state.tables.leases, lease_ref)
        atomic = ensure_count_atomic(state.tables.counts, host_key)
        decrement_non_negative(atomic)
        {req_ref, lease_to_req} = Map.pop(state.lease_to_req, lease_ref)

        req_to_lease =
          if req_ref do
            Map.delete(state.req_to_lease, req_ref)
          else
            state.req_to_lease
          end

        next_state = %{
          state
          | lease_monitors: lease_monitors,
            monitor_to_lease: Map.delete(state.monitor_to_lease, mon_ref),
            req_to_lease: req_to_lease,
            lease_to_req: lease_to_req
        }

        next_state = wake_next_waiter(next_state, host_key)
        maybe_evict_count(next_state, host_key)
        next_state
    end
  end

  defp maybe_evict_count(state, host_key) do
    if waiter_count(state, host_key) == 0 and current_count(state.tables.counts, host_key) == 0 do
      :ets.delete(state.tables.counts, host_key)
    end

    :ok
  end

  defp delete_lease_in_ets(nil, _lease_ref), do: :ok

  defp delete_lease_in_ets(%{leases: leases_table}, lease_ref) do
    :ets.delete(leases_table, lease_ref)
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp retry_release_if_running(server, lease_ref, timeout) do
    case GenServer.whereis(server) do
      pid when is_pid(pid) ->
        try do
          GenServer.call(pid, {:release, lease_ref}, timeout)
        catch
          :exit, _reason -> :ok
        end

      nil ->
        :ok
    end
  end

  defp schedule_sweep(clock) do
    Clock.send_after(clock, self(), :sweep_idle, @sweep_interval_ms)
  end

  defp do_sweep_idle(state) do
    now_ms = Clock.monotonic_time(state.config.clock, :millisecond)

    for {host_key, epoch_ms, state_atomic, blocked_atomic} = entry <-
          :ets.tab2list(state.tables.buckets) do
      cur_state = :atomics.get(state_atomic, 1)

      if evicted?(cur_state) do
        :ets.delete_object(state.tables.buckets, entry)
      else
        elapsed_ms = clamp_elapsed(now_ms - epoch_ms)
        blocked_until = :atomics.get(blocked_atomic, 1)
        policy = host_policy(state.config, host_key)
        {full?, idle_ms} = bucket_idle_status(policy.rate_limit, cur_state, elapsed_ms)

        if elapsed_ms >= blocked_until and full? and idle_ms >= @bucket_idle_ttl_ms do
          _ =
            Fault.point([:ab_httpc, :host_limits, :before_bucket_evict], %{
              server: state.name,
              host: host_key
            })

          case :atomics.compare_exchange(
                 state_atomic,
                 1,
                 cur_state,
                 Bitwise.bor(cur_state, @evicted_flag)
               ) do
            :ok ->
              :ets.delete_object(state.tables.buckets, entry)
              final_blocked = :atomics.get(blocked_atomic, 1)

              if final_blocked > elapsed_ms do
                do_penalize(
                  state.tables.buckets,
                  state.config,
                  host_key,
                  final_blocked - elapsed_ms,
                  @cas_retries
                )
              end

            _actual ->
              :ok
          end
        end
      end
    end

    case Map.get(state.tables, :stream_outcomes) do
      nil ->
        :ok

      outcomes_table ->
        cutoff = now_ms - @stream_outcome_ttl_ms

        for {ref, _status, recorded_ms} <- :ets.tab2list(outcomes_table),
            recorded_ms <= cutoff do
          :ets.delete(outcomes_table, ref)
        end
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  defp enqueue_waiter(
         state,
         req_ref,
         host_key,
         owner_pid,
         caller_pid,
         watch_pid,
         from,
         deadline_ms,
         wait_deadline_ms,
         now_ms
       ) do
    wait_ref = make_ref()

    monitored_pids =
      [owner_pid, caller_pid, watch_pid]
      |> Enum.filter(&is_pid/1)
      |> Enum.uniq()

    mon_refs = Enum.map(monitored_pids, &Process.monitor/1)
    remaining_wait = max(wait_deadline_ms - now_ms, 0)

    timer_ref =
      Clock.send_after(
        state.config.clock,
        self(),
        {:wait_timeout, host_key, wait_ref},
        remaining_wait
      )

    waiter = %{
      wait_ref: wait_ref,
      req_ref: req_ref,
      owner_pid: owner_pid,
      caller_pid: caller_pid,
      watch_pid: watch_pid,
      from: from,
      mon_refs: mon_refs,
      deadline_ms: deadline_ms,
      wait_deadline_ms: wait_deadline_ms,
      timer_ref: timer_ref
    }

    queue = Map.get(state.waiters, host_key, :queue.new())
    next_queue = :queue.in(waiter, queue)

    waiter_index =
      Enum.reduce(mon_refs, state.waiter_index, fn mon_ref, acc ->
        Map.put(acc, mon_ref, {host_key, wait_ref})
      end)

    %{
      state
      | waiters: Map.put(state.waiters, host_key, next_queue),
        waiter_index: waiter_index
    }
  end

  defp drop_expired_waiters(state, host_key, now_ms) do
    case Map.get(state.waiters, host_key) do
      nil ->
        state

      queue ->
        {expired, live} =
          queue
          |> :queue.to_list()
          |> Enum.split_with(fn w ->
            now_ms >= w.deadline_ms or now_ms >= w.wait_deadline_ms
          end)

        if expired == [] do
          state
        else
          waiter_index =
            Enum.reduce(expired, state.waiter_index, fn waiter, idx ->
              _ = Clock.cancel_timer(state.config.clock, waiter.timer_ref)
              demonitor_waiter(waiter)
              reply_waiter_timeout(waiter, now_ms)
              drop_waiter_monitors(idx, waiter)
            end)

          %{
            state
            | waiters: put_or_delete_queue(state.waiters, host_key, :queue.from_list(live)),
              waiter_index: waiter_index
          }
        end
    end
  end

  defp wake_next_waiter(state, host_key) do
    case Map.get(state.waiters, host_key) do
      nil ->
        state

      queue ->
        now_ms = Clock.monotonic_time(state.config.clock, :millisecond)
        pop_live_waiter(state, host_key, queue, now_ms)
    end
  end

  defp pop_live_waiter(state, host_key, queue, now_ms) do
    case :queue.out(queue) do
      {:empty, _empty} ->
        %{state | waiters: Map.delete(state.waiters, host_key)}

      {{:value, waiter}, rest} ->
        _ = Clock.cancel_timer(state.config.clock, waiter.timer_ref)
        demonitor_waiter(waiter)

        next_state = %{
          state
          | waiters: put_or_delete_queue(state.waiters, host_key, rest),
            waiter_index: drop_waiter_monitors(state.waiter_index, waiter)
        }

        cond do
          acquire_cancelled?(waiter.req_ref) ->
            pop_live_waiter(next_state, host_key, rest, now_ms)

          now_ms >= waiter.deadline_ms or now_ms >= waiter.wait_deadline_ms ->
            reply_waiter_timeout(waiter, now_ms)
            pop_live_waiter(next_state, host_key, rest, now_ms)

          dead_pid?(waiter.owner_pid) or dead_pid?(waiter.caller_pid) or
              dead_pid?(waiter.watch_pid) ->
            if Process.alive?(waiter.caller_pid) do
              GenServer.reply(waiter.from, {:error, :owner_down})
            end

            pop_live_waiter(next_state, host_key, rest, now_ms)

          true ->
            {lease_ref, granted_state} =
              grant_lease(next_state, host_key, waiter.owner_pid, waiter.req_ref)

            GenServer.reply(waiter.from, {:ok, lease_ref})
            granted_state
        end
    end
  end

  defp timeout_waiter(state, host_key, wait_ref) do
    case extract_waiter(state, host_key, wait_ref) do
      {:ok, waiter, next_state} ->
        demonitor_waiter(waiter)
        now_ms = Clock.monotonic_time(state.config.clock, :millisecond)
        reply_waiter_timeout(waiter, now_ms)
        next_state

      :not_found ->
        state
    end
  end

  defp reply_waiter_timeout(waiter, now_ms) do
    reason =
      if now_ms >= waiter.deadline_ms and waiter.wait_deadline_ms >= waiter.deadline_ms do
        :timeout
      else
        :concurrency_wait_timeout
      end

    GenServer.reply(waiter.from, {:error, reason})
  end

  defp drop_waiter_by_monitor(state, mon_ref) do
    case Map.pop(state.waiter_index, mon_ref) do
      {nil, _} ->
        state

      {{host_key, wait_ref}, next_index} ->
        next_state = %{state | waiter_index: next_index}

        case extract_waiter(next_state, host_key, wait_ref) do
          {:ok, waiter, cleaned} ->
            _ = Clock.cancel_timer(state.config.clock, waiter.timer_ref)
            demonitor_waiter(waiter)

            if Process.alive?(waiter.caller_pid) do
              GenServer.reply(waiter.from, {:error, :owner_down})
            end

            cleaned

          :not_found ->
            next_state
        end
    end
  end

  defp extract_waiter(state, host_key, wait_ref) do
    case Map.get(state.waiters, host_key) do
      nil ->
        :not_found

      queue ->
        list = :queue.to_list(queue)

        case Enum.split_with(list, &(&1.wait_ref == wait_ref)) do
          {[waiter], remaining} ->
            next_waiters =
              put_or_delete_queue(state.waiters, host_key, :queue.from_list(remaining))

            next_state = %{
              state
              | waiters: next_waiters,
                waiter_index: drop_waiter_monitors(state.waiter_index, waiter)
            }

            {:ok, waiter, next_state}

          {[], _} ->
            :not_found
        end
    end
  end

  defp acquire_cancelled?(req_ref) do
    receive do
      {:"$gen_cast", {:cancel_acquire, ^req_ref}} -> true
    after
      0 -> false
    end
  end

  defp drop_waiter_by_req_ref(state, req_ref) do
    Enum.reduce(state.waiters, state, fn {host_key, queue}, acc ->
      list = :queue.to_list(queue)

      case Enum.split_with(list, &(&1.req_ref == req_ref)) do
        {[], _} ->
          acc

        {matched, remaining} ->
          waiter_index =
            Enum.reduce(matched, acc.waiter_index, fn waiter, idx ->
              _ = Clock.cancel_timer(acc.config.clock, waiter.timer_ref)
              demonitor_waiter(waiter)
              drop_waiter_monitors(idx, waiter)
            end)

          %{
            acc
            | waiters: put_or_delete_queue(acc.waiters, host_key, :queue.from_list(remaining)),
              waiter_index: waiter_index
          }
      end
    end)
  end

  defp demonitor_waiter(waiter) do
    Enum.each(waiter.mon_refs, &Process.demonitor(&1, [:flush]))
    :ok
  end

  defp drop_waiter_monitors(index, waiter) do
    Enum.reduce(waiter.mon_refs, index, &Map.delete(&2, &1))
  end

  defp dead_pid?(nil), do: false
  defp dead_pid?(pid) when is_pid(pid), do: not Process.alive?(pid)

  defp put_or_delete_queue(waiters, host_key, queue) do
    if :queue.is_empty(queue) do
      Map.delete(waiters, host_key)
    else
      Map.put(waiters, host_key, queue)
    end
  end

  defp waiter_count(state, host_key) do
    case Map.get(state.waiters, host_key) do
      nil -> 0
      queue -> :queue.len(queue)
    end
  end

  defp current_count(counts_table, host_key) do
    case :ets.lookup(counts_table, host_key) do
      [{^host_key, atomic}] -> max(:atomics.get(atomic, 1), 0)
      [] -> 0
    end
  end

  defp ensure_count_atomic(counts_table, host_key) do
    case :ets.lookup(counts_table, host_key) do
      [{^host_key, atomic}] ->
        atomic

      [] ->
        atomic = :atomics.new(1, signed: true)

        if :ets.insert_new(counts_table, {host_key, atomic}) do
          atomic
        else
          [{^host_key, existing}] = :ets.lookup(counts_table, host_key)
          existing
        end
    end
  end

  defp decrement_non_negative(atomic) do
    current = :atomics.get(atomic, 1)

    if current > 0 do
      case :atomics.compare_exchange(atomic, 1, current, current - 1) do
        :ok -> :ok
        _actual -> decrement_non_negative(atomic)
      end
    else
      :ok
    end
  end

  # --- Lock-free ETS + :atomics token bucket ---

  defp do_take_token(_buckets_table, config, host_key, 0) do
    policy = host_policy(config, host_key)

    case policy.rate_limit do
      %{rate_per_second: rate} ->
        wait_ms = max(ceil_div(@token_cost, rate_per_ms_num(rate)), 1)
        emit_rate_limited(host_key, wait_ms)
        {:error, {:rate_limited, wait_ms}}

      nil ->
        :ok
    end
  end

  defp do_take_token(buckets_table, config, host_key, retries_left) do
    now_ms = Clock.monotonic_time(config.clock, :millisecond)
    policy = host_policy(config, host_key)

    case :ets.lookup(buckets_table, host_key) do
      [{^host_key, epoch_ms, state_atomic, blocked_atomic} = entry] ->
        case check_and_take(
               host_key,
               policy.rate_limit,
               epoch_ms,
               state_atomic,
               blocked_atomic,
               now_ms
             ) do
          :evicted ->
            :ets.delete_object(buckets_table, entry)
            do_take_token(buckets_table, config, host_key, retries_left - 1)

          result ->
            result
        end

      [] ->
        case policy.rate_limit do
          nil ->
            :ok

          rate_cfg ->
            {^host_key, epoch_ms, state_atomic, blocked_atomic} =
              entry = ensure_bucket(buckets_table, host_key, now_ms)

            case check_and_take(
                   host_key,
                   rate_cfg,
                   epoch_ms,
                   state_atomic,
                   blocked_atomic,
                   now_ms
                 ) do
              :evicted ->
                :ets.delete_object(buckets_table, entry)
                do_take_token(buckets_table, config, host_key, retries_left - 1)

              result ->
                result
            end
        end
    end
  end

  defp do_penalize(_buckets_table, _config, _host_key, _retry_after_ms, 0), do: :ok

  defp do_penalize(buckets_table, config, host_key, retry_after_ms, retries_left) do
    now_ms = Clock.monotonic_time(config.clock, :millisecond)
    policy = host_policy(config, host_key)

    {^host_key, epoch_ms, state_atomic, blocked_atomic} =
      entry = ensure_bucket(buckets_table, host_key, now_ms)

    elapsed_ms = clamp_elapsed(now_ms - epoch_ms)
    target = clamp_elapsed(elapsed_ms + retry_after_ms)
    advance_atomic_max(blocked_atomic, 1, target, @cas_retries)

    case touch_bucket_state(state_atomic, policy.rate_limit, elapsed_ms, @cas_retries) do
      :ok ->
        :ok

      :evicted ->
        :ets.delete_object(buckets_table, entry)
        do_penalize(buckets_table, config, host_key, retry_after_ms, retries_left - 1)
    end
  end

  defp ensure_bucket(buckets_table, host_key, now_ms) do
    case :ets.lookup(buckets_table, host_key) do
      [{^host_key, _epoch_ms, _state_atomic, _blocked_atomic} = entry] ->
        entry

      [] ->
        state_atomic = :atomics.new(1, signed: false)
        :atomics.put(state_atomic, 1, 0)
        blocked_atomic = :atomics.new(1, signed: false)
        :atomics.put(blocked_atomic, 1, 0)
        entry = {host_key, now_ms, state_atomic, blocked_atomic}

        if :ets.insert_new(buckets_table, entry) do
          entry
        else
          ensure_bucket(buckets_table, host_key, now_ms)
        end
    end
  end

  defp check_and_take(host_key, rate_cfg, epoch_ms, state_atomic, blocked_atomic, now_ms) do
    elapsed_ms = clamp_elapsed(now_ms - epoch_ms)
    blocked_until = :atomics.get(blocked_atomic, 1)

    if elapsed_ms < blocked_until do
      wait_ms = blocked_until - elapsed_ms
      emit_rate_limited(host_key, wait_ms)
      {:error, {:rate_limited, wait_ms}}
    else
      case rate_cfg do
        nil ->
          :ok

        %{rate_per_second: rate, burst: burst} ->
          rate_num = rate_per_ms_num(rate)
          burst_cap = burst * @token_cost

          case take_from_bucket(state_atomic, elapsed_ms, rate_num, burst_cap, @cas_retries) do
            :ok ->
              :ok

            :evicted ->
              :evicted

            {:error, {:rate_limited, wait_ms}} = error ->
              emit_rate_limited(host_key, wait_ms)
              error
          end
      end
    end
  end

  defp take_from_bucket(_atomic, _elapsed_ms, rate_num, _burst_cap, 0) do
    wait_ms = max(ceil_div(@token_cost, rate_num), 1)
    {:error, {:rate_limited, wait_ms}}
  end

  defp take_from_bucket(atomic, elapsed_ms, rate_num, burst_cap, retries_left) do
    current = :atomics.get(atomic, 1)

    if evicted?(current) do
      :evicted
    else
      earned = elapsed_ms * rate_num
      effective_spent = max(current, earned)
      next_spent = effective_spent + @token_cost

      cond do
        next_spent >= @max_spent ->
          _ = :atomics.compare_exchange(atomic, 1, current, Bitwise.bor(current, @evicted_flag))
          :evicted

        next_spent <= earned + burst_cap ->
          case :atomics.compare_exchange(atomic, 1, current, next_spent) do
            :ok ->
              :ok

            _actual ->
              take_from_bucket(atomic, elapsed_ms, rate_num, burst_cap, retries_left - 1)
          end

        true ->
          deficit = next_spent - (earned + burst_cap)
          wait_ms = max(ceil_div(deficit, rate_num), 1)
          {:error, {:rate_limited, wait_ms}}
      end
    end
  end

  defp touch_bucket_state(_atomic, _rate_cfg, _elapsed_ms, 0), do: :ok

  defp touch_bucket_state(atomic, rate_cfg, elapsed_ms, retries_left) do
    current = :atomics.get(atomic, 1)

    if evicted?(current) do
      :evicted
    else
      next_val =
        case rate_cfg do
          nil ->
            max(current, elapsed_ms)

          %{rate_per_second: rate} ->
            max(current, elapsed_ms * rate_per_ms_num(rate))
        end

      cond do
        next_val >= @max_spent ->
          _ = :atomics.compare_exchange(atomic, 1, current, Bitwise.bor(current, @evicted_flag))
          :evicted

        next_val == current ->
          :ok

        true ->
          case :atomics.compare_exchange(atomic, 1, current, next_val) do
            :ok -> :ok
            _actual -> touch_bucket_state(atomic, rate_cfg, elapsed_ms, retries_left - 1)
          end
      end
    end
  end

  defp bucket_idle_status(nil, cur_state, elapsed_ms) do
    {true, max(elapsed_ms - cur_state, 0)}
  end

  defp bucket_idle_status(%{rate_per_second: rate}, cur_state, elapsed_ms) do
    rate_num = rate_per_ms_num(rate)
    earned = elapsed_ms * rate_num
    full? = cur_state <= earned
    t_full_ms = ceil_div(cur_state, rate_num)
    {full?, max(elapsed_ms - t_full_ms, 0)}
  end

  defp rate_per_ms_num(rate), do: max(round(rate * @rate_scale), 1)

  defp evicted?(value), do: Bitwise.band(value, @evicted_flag) != 0

  defp advance_atomic_max(_atomic, _idx, _target, 0), do: :ok

  defp advance_atomic_max(atomic, idx, target, retries_left) do
    current = :atomics.get(atomic, idx)

    if target > current do
      case :atomics.compare_exchange(atomic, idx, current, target) do
        :ok -> :ok
        _actual -> advance_atomic_max(atomic, idx, target, retries_left - 1)
      end
    else
      :ok
    end
  end

  defp emit_rate_limited(host_key, wait_ms) do
    Telemetry.emit(
      [:ab, :httpc, :host_limits, :rate_limited],
      %{count: 1, retry_after_ms: wait_ms},
      %{host: host_key}
    )
  end

  defp clamp_elapsed(ms) when ms < 0, do: 0
  defp clamp_elapsed(ms) when ms > @max_elapsed_mask, do: @max_elapsed_mask
  defp clamp_elapsed(ms), do: ms

  defp ceil_div(num, denom), do: div(num + denom - 1, denom)
end
