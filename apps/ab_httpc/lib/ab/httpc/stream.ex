defmodule AB.HTTPC.Stream do
  @moduledoc """
  Supervised per-stream worker for HTTP chunk and Server-Sent Events (SSE)
  streaming.

  Each open stream runs in its own temporary `GenServer` under the client's
  `StreamSupervisor` (B1, B2) with:

    * Bounded process memory (`max_heap_size`) and `:off_heap` message queue
      (B11).
    * A process label (`{:ab, :httpc_stream, id}`) and inherited Logger context
      (B13).
    * A supervised upstream `Finch.stream_while/5` reader under
      `StreamReaderSupervisor` (`Task.Supervisor` with `max_children`)
      providing 1-chunk-at-a-time HTTP/1.1 passive-socket back-pressure by
      withholding the reply until the consumer drains the previous chunk, and
      immediate socket closure on `close/1` or consumer crash (B1, B9, B10,
      W8).
    * Manual bounded redirect handling that strips cross-origin credentials and
      re-runs full per-destination admission checks on every hop.
    * Explicit per-chunk idle timeouts, stream open/request deadlines, and
      draining idle timeouts driven by `AB.Observe.Clock` (B8, B16, W4, W7).
    * Supervisor-owned ETS outcome tracking so crashed streams never silently
      report `:done` on subsequent `next/2` calls (W1, W3).
    * Incremental SSE parsing (`AB.HTTPC.SSE.Parser`), detection of SSE error
      events after HTTP 200, and mid-stream connection drop detection (W3, W9).
  """

  use GenServer

  alias AB.HTTPC.{
    CircuitBreaker,
    Compression,
    Error,
    HostLimits,
    Redirect,
    Request,
    Retry,
    Telemetry
  }

  alias AB.HTTPC.SSE.{Event, Parser}
  alias AB.Observe.{Clock, Fault, Label, Log}

  @max_heap_words 16 * 1024 * 1024
  @default_max_buffered_items 256
  @default_max_buffered_bytes 4 * 1024 * 1024
  @default_max_error_body_bytes 65_536
  @close_timeout 5_000
  @worker_call_timeout 5_000

  @type mode :: :sse | :raw

  @type t :: %__MODULE__{
          pid: pid(),
          ref: reference(),
          status: pos_integer(),
          headers: %{optional(String.t()) => [String.t()]},
          host_key: String.t(),
          mode: mode(),
          outcomes_table: :ets.tid() | nil,
          clock: Clock.t() | nil,
          request_deadline_ms: integer() | nil
        }

  @type next_result ::
          {:event, Event.t()}
          | {:chunk, binary()}
          | :done
          | {:error, Error.t()}

  @enforce_keys [:pid, :ref, :status, :headers, :host_key, :mode]
  defstruct [
    :pid,
    :ref,
    :status,
    :headers,
    :host_key,
    :mode,
    :outcomes_table,
    :clock,
    :request_deadline_ms
  ]

  @doc "Returns a temporary child spec so crashed streams are never blindly re-sent."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) when is_list(opts) do
    %{
      id: {__MODULE__, make_ref()},
      start: {__MODULE__, :start_link, [opts]},
      restart: :temporary,
      shutdown: 5_000,
      type: :worker
    }
  end

  @doc "Starts a stream worker process. Called via `AB.HTTPC.stream/2` or `stream_sse/2`."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @doc """
  Opens a supervised HTTP stream (`:sse` or `:raw` mode) for `request` against
  `client_config`.
  """
  @spec open(map(), Request.t(), mode(), keyword()) :: {:ok, t()} | {:error, Error.t()}
  def open(client_config, %Request{} = request, mode, opts \\ [])
      when mode in [:sse, :raw] and is_list(opts) do
    with {:ok, stream_opts} <- validate_stream_opts(opts) do
      open_ref = make_ref()
      owner = self()
      callers = [owner | Process.get(:"$callers", [])]
      log_context = Log.context()
      clock = client_config.clock
      started_ms = Clock.monotonic_time(clock, :millisecond)
      open_timeout = effective_open_timeout(request, client_config, stream_opts)
      request_timeout = request.request_timeout || client_config.request_timeout
      request_deadline_ms = started_ms + request_timeout
      open_deadline_ms = min(started_ms + open_timeout, request_deadline_ms)

      worker_opts = [
        owner: owner,
        open_ref: open_ref,
        callers: callers,
        log_context: log_context,
        config: client_config,
        request: request,
        mode: mode,
        stream_opts: stream_opts,
        open_deadline_ms: open_deadline_ms,
        request_deadline_ms: request_deadline_ms
      ]

      case DynamicSupervisor.start_child(client_config.stream_sup, {__MODULE__, worker_opts}) do
        {:ok, pid} ->
          await_open(
            pid,
            open_ref,
            request,
            client_config,
            mode,
            open_deadline_ms,
            request_deadline_ms
          )

        {:error, reason} ->
          {:error,
           Error.new(:overload, {:stream_start_failed, reason},
             host: request.host_key,
             retryable?: false
           )}
      end
    end
  end

  @doc """
  Pulls the next SSE event or raw binary chunk from `stream`.

  Returns `{:event, %AB.HTTPC.SSE.Event{}}` in `:sse` mode, `{:chunk, binary}`
  in `:raw` mode, `:done` on clean completion, or `{:error, %AB.HTTPC.Error{}}`.
  """
  @spec next(t(), pos_integer()) :: next_result()
  def next(
        %__MODULE__{
          pid: pid,
          ref: open_ref,
          host_key: host_key,
          outcomes_table: outcomes_table,
          clock: stream_clock,
          request_deadline_ms: request_deadline_ms
        },
        timeout \\ 30_000
      )
      when is_integer(timeout) and timeout > 0 do
    clock = stream_clock || Clock.system()
    now_ms = Clock.monotonic_time(clock, :millisecond)

    if is_integer(request_deadline_ms) and now_ms >= request_deadline_ms do
      {:error,
       Error.new(:timeout, :timeout,
         host: host_key,
         retryable?: false,
         message: "Stream request deadline exceeded for #{host_key}"
       )}
    else
      req_ref = make_ref()

      deadline_ms =
        if is_integer(request_deadline_ms) do
          min(now_ms + timeout, request_deadline_ms)
        else
          now_ms + timeout
        end

      effective_timeout = max(deadline_ms - now_ms, 1)

      call_timeout =
        if clock == Clock.system() do
          effective_timeout
        else
          max(effective_timeout, @worker_call_timeout)
        end

      try do
        GenServer.call(pid, {:next, req_ref, deadline_ms}, call_timeout)
      catch
        :exit, {:noproc, _} ->
          if cleanly_finished?(outcomes_table, open_ref) do
            :done
          else
            {:error,
             Error.new(:stream, {:stream_exited, :noproc},
               host: host_key,
               retryable?: false,
               message: "Stream process exited unexpectedly for #{host_key}"
             )}
          end

        :exit, {:normal, _} ->
          if cleanly_finished?(outcomes_table, open_ref) do
            :done
          else
            {:error,
             Error.new(:stream, {:stream_exited, :normal},
               host: host_key,
               retryable?: false,
               message: "Stream process exited unexpectedly for #{host_key}"
             )}
          end

        :exit, {:timeout, _} ->
          GenServer.cast(pid, {:cancel_next, req_ref})

          if is_integer(request_deadline_ms) and
               Clock.monotonic_time(clock, :millisecond) >= request_deadline_ms do
            {:error,
             Error.new(:timeout, :timeout,
               host: host_key,
               retryable?: false,
               message: "Stream request deadline exceeded for #{host_key}"
             )}
          else
            {:error,
             Error.new(:timeout, :consumer_timeout,
               host: host_key,
               retryable?: false,
               message: "Timed out waiting #{timeout} ms for next stream item from #{host_key}"
             )}
          end

        :exit, {reason, _} ->
          {:error,
           Error.new(:stream, {:stream_exited, reason},
             host: host_key,
             retryable?: false,
             message: "Stream process exited for #{host_key}: #{inspect(reason)}"
           )}
      end
    end
  end

  @doc "Cancels and closes `stream`, releasing its connection and host concurrency slot."
  @spec close(t()) :: :ok
  def close(%__MODULE__{pid: pid}) do
    GenServer.call(pid, :close, @close_timeout)
  catch
    :exit, _reason -> :ok
  end

  @doc """
  Returns a lazy `Enumerable` wrapping `stream` that closes the stream on
  completion or early halt.

  Elements emitted are `{:event, event}`, `{:chunk, binary}`, or `{:error, error}`
  (after which the stream halts).
  """
  @spec to_enum(t(), pos_integer()) :: Enumerable.t()
  def to_enum(%__MODULE__{} = stream, timeout \\ 30_000)
      when is_integer(timeout) and timeout > 0 do
    Elixir.Stream.resource(
      fn -> {:open, stream} end,
      fn
        {:halted, s} ->
          {:halt, {:halted, s}}

        {:open, s} ->
          case next(s, timeout) do
            :done -> {:halt, {:halted, s}}
            {:error, _error} = err -> {[err], {:halted, s}}
            item -> {[item], {:open, s}}
          end
      end,
      fn {_status, s} -> close(s) end
    )
  end

  @doc """
  Drains `stream` into a list of events (in `:sse` mode) or binary chunks (in
  `:raw` mode).

  Returns `{:ok, items}` on clean completion, or `{:error, error, partial_items}`
  if an error or mid-stream drop occurred.
  """
  @spec collect(t(), pos_integer()) ::
          {:ok, [Event.t() | binary()]}
          | {:error, Error.t(), [Event.t() | binary()]}
  def collect(%__MODULE__{} = stream, timeout \\ 30_000)
      when is_integer(timeout) and timeout > 0 do
    collect_loop(stream, timeout, [])
  end

  defp collect_loop(stream, timeout, acc) do
    case next(stream, timeout) do
      {:event, event} -> collect_loop(stream, timeout, [event | acc])
      {:chunk, chunk} -> collect_loop(stream, timeout, [chunk | acc])
      :done -> {:ok, Enum.reverse(acc)}
      {:error, %Error{} = error} -> {:error, error, Enum.reverse(acc)}
    end
  end

  # --- GenServer callbacks ---

  @impl GenServer
  def init(opts) do
    Process.flag(:trap_exit, true)
    Process.flag(:max_heap_size, %{size: @max_heap_words, kill: true, error_logger: true})
    Process.flag(:message_queue_data, :off_heap)

    owner = Keyword.fetch!(opts, :owner)
    open_ref = Keyword.fetch!(opts, :open_ref)
    callers = Keyword.fetch!(opts, :callers)
    log_context = Keyword.fetch!(opts, :log_context)
    config = Keyword.fetch!(opts, :config)
    request = Keyword.fetch!(opts, :request)
    mode = Keyword.fetch!(opts, :mode)
    stream_opts = Keyword.fetch!(opts, :stream_opts)
    open_deadline_ms = Keyword.fetch!(opts, :open_deadline_ms)
    request_deadline_ms = Keyword.get(opts, :request_deadline_ms)

    Process.put(:"$callers", callers)
    Log.put_context(log_context)
    stream_id = "#{request.host_key}:#{System.unique_integer([:positive])}"
    Label.set(:httpc_stream, String.byte_slice(stream_id, 0, 128))

    owner_mon = Process.monitor(owner)

    sse_parser =
      if mode == :sse do
        Parser.new(
          max_line_bytes: stream_opts[:max_line_bytes],
          max_event_bytes: stream_opts[:max_event_bytes],
          validate_utf8: stream_opts[:validate_utf8]
        )
      else
        nil
      end

    state = %{
      phase: :opening,
      owner: owner,
      owner_mon: owner_mon,
      open_ref: open_ref,
      open_deadline_ms: open_deadline_ms,
      request_deadline_ms: request_deadline_ms,
      request_timer: nil,
      config: config,
      request: request,
      host_key: request.host_key,
      mode: mode,
      stream_opts: stream_opts,
      started_native: System.monotonic_time(),
      breaker_pid: nil,
      probe_token: nil,
      lease_ref: nil,
      upstream_pid: nil,
      upstream_mon: nil,
      pending_upstream: nil,
      backpressure_timer: nil,
      backpressure_seq: 0,
      hops_left: Redirect.max_redirects(),
      status: nil,
      headers: %{},
      trailers: %{},
      sse_parser: sse_parser,
      chunk_timer: nil,
      chunk_seq: 0,
      drain_timer: nil,
      queue: :queue.new(),
      queue_len: 0,
      queue_bytes: 0,
      waiter: nil,
      upstream_done?: false,
      outcome_recorded?: false,
      bytes_received: 0,
      events_emitted: 0
    }

    {:ok, state, {:continue, :open}}
  end

  @impl GenServer
  def handle_continue(:open, state) do
    if not Process.alive?(state.owner) do
      {:stop, :normal, %{state | phase: :closed}}
    else
      Telemetry.emit(
        [:ab, :httpc, :stream, :start],
        %{system_time: System.system_time(), monotonic_time: state.started_native},
        %{host: state.host_key, method: state.request.method, mode: state.mode}
      )

      open_current_hop(state)
    end
  end

  def handle_continue(:open_redirect, state) do
    open_current_hop(state)
  end

  defp open_current_hop(state) do
    with :ok <- check_owner_alive(state),
         :ok <- check_fault(state),
         {:ok, state} <- acquire_concurrency(state),
         :ok <- check_owner_alive(state),
         :ok <- check_open_deadline(state),
         :ok <- check_rate_limit(state),
         {:ok, state} <- acquire_breaker(state, 2),
         :ok <- check_owner_alive(state) do
      start_upstream_reader(state)
    else
      {:stop_owner_down, next_state} ->
        cleaned = cleanup_resources(next_state, :owner_down)
        {:stop, :normal, cleaned}

      {:error, %Error{} = error, next_state} ->
        fail_open(next_state, error)
    end
  end

  @impl GenServer
  def format_status(status) when is_map(status) do
    Map.update(status, :state, nil, &redact_status_state/1)
  end

  @impl GenServer
  def handle_call({:next, req_ref, deadline_ms}, from, state) do
    state = drop_expired_waiter(state)

    cond do
      request_deadline_expired?(state) ->
        error = request_deadline_error(state)
        cleaned = cleanup_resources(state, :request_timeout)
        {:stop, :normal, {:error, error}, cleaned}

      caller_expired?(state.config.clock, from, req_ref, deadline_ms) ->
        error =
          Error.new(:timeout, :consumer_timeout,
            host: state.host_key,
            retryable?: false,
            message: "Timed out waiting for next stream item from #{state.host_key}"
          )

        {:reply, {:error, error}, state}

      state.waiter != nil ->
        error =
          Error.new(:stream, :concurrent_next_not_allowed,
            host: state.host_key,
            retryable?: false,
            message: "Only one consumer may await Stream.next/2 at a time"
          )

        {:reply, {:error, error}, state}

      true ->
        case pop_queue(state) do
          {:item, item, next_state} ->
            next_state = maybe_resume_upstream(next_state)
            maybe_stop_after_reply(item, next_state)

          :empty ->
            if state.upstream_done? do
              record_clean_done(state)
              {:stop, :normal, :done, state}
            else
              waiter = %{from: from, ref: req_ref, deadline_ms: deadline_ms}
              {:noreply, %{state | waiter: waiter}}
            end
        end
    end
  end

  def handle_call(:close, _from, state) do
    record_clean_done(state)
    cleaned = cleanup_resources(state, :cancelled)
    {:stop, :normal, :ok, cleaned}
  end

  # Synchronous calls from the supervised Finch.stream_while/5 reader task.
  def handle_call({:upstream_open, status, headers}, from, %{phase: :opening} = state) do
    if request_deadline_expired?(state) do
      GenServer.reply(from, :stop)
      fail_open(state, request_deadline_error(state))
    else
      send(
        state.owner,
        {:ab_httpc_stream_open, state.open_ref, {:ok, status, headers, state.host_key}}
      )

      streaming_state =
        %{state | phase: :streaming, status: status, headers: headers}
        |> schedule_chunk_timer()
        |> schedule_request_timer()

      {:reply, :ok, streaming_state}
    end
  end

  def handle_call({:upstream_redirect, status, headers}, from, %{phase: :opening} = state) do
    state = record_breaker_once(state, :success)
    state = release_lease_once(state)
    state = stop_upstream(state)

    case Redirect.next_request(state.request, status, headers, state.hops_left) do
      {:redirect, next_req} ->
        next_state = %{
          state
          | request: next_req,
            host_key: next_req.host_key,
            hops_left: state.hops_left - 1,
            breaker_pid: nil,
            probe_token: nil,
            outcome_recorded?: false
        }

        {:reply, :stop, next_state, {:continue, :open_redirect}}

      {:error, %Error{} = error} ->
        GenServer.reply(from, :stop)
        fail_open(%{state | status: status, headers: headers}, error)

      :no_redirect ->
        GenServer.reply(from, :stop)

        error =
          Error.new(:http_status, {:http_status, status},
            host: state.host_key,
            status: status,
            headers: headers,
            body: "",
            retryable?: false,
            attempts: 1
          )

        fail_open(%{state | status: status, headers: headers}, error)
    end
  end

  def handle_call({:upstream_http_error, status, headers, body}, from, %{phase: :opening} = state) do
    GenServer.reply(from, :stop)
    retry_after_ms = maybe_penalize_retry_after(state, status, headers)

    outcome = if status >= 500, do: :failure, else: :success
    state = record_breaker_once(state, outcome)

    error =
      Error.new(:http_status, {:http_status, status},
        host: state.host_key,
        status: status,
        headers: headers,
        body: body,
        retry_after_ms: retry_after_ms,
        retryable?: Retry.retryable_status?(status),
        attempts: 1
      )

    fail_open(%{state | status: status, headers: headers}, error)
  end

  def handle_call({:upstream_chunk, chunk}, from, %{phase: :streaming} = state) do
    if request_deadline_expired?(state) do
      GenServer.reply(from, :stop)
      finish_stream_with_error(state, request_deadline_error(state), :failure)
    else
      state = reset_chunk_timer(state)

      case reduce_parts([{:data, chunk}], state) do
        {:continue, next_state} ->
          delivered = deliver_to_waiter(next_state)

          if delivered.queue_len == 0 do
            GenServer.reply(from, :ok)
            {:noreply, delivered}
          else
            # Real back-pressure: withhold the reply so Finch does not read the
            # next chunk from the socket until the consumer drains this one.
            paused =
              delivered
              |> cancel_chunk_timer()
              |> schedule_backpressure_timer()
              |> Map.put(:pending_upstream, from)

            {:noreply, paused}
          end

        {:terminal_error, next_state, %Error{} = error, breaker_outcome} ->
          GenServer.reply(from, :stop)
          finish_stream_with_error(next_state, error, breaker_outcome)
      end
    end
  end

  def handle_call({:upstream_trailers, trailers}, _from, %{phase: :streaming} = state) do
    merged = Map.merge(state.trailers, Map.new(trailers))
    {:reply, :ok, %{state | trailers: merged}}
  end

  def handle_call(:upstream_done, from, %{phase: :streaming} = state) do
    GenServer.reply(from, :ok)

    case reduce_parts([:done], state) do
      {:terminal_done, next_state} ->
        next_state = cancel_chunk_timer(next_state)
        next_state = cancel_request_timer(next_state)

        if is_reference(next_state.upstream_mon) do
          Process.demonitor(next_state.upstream_mon, [:flush])
        end

        next_state = record_breaker_once(next_state, :success)
        next_state = release_lease_once(next_state)
        emit_stop(next_state, :ok, nil)

        draining =
          %{
            next_state
            | phase: :draining,
              upstream_pid: nil,
              upstream_mon: nil,
              upstream_done?: true
          }
          |> schedule_drain_timer()

        deliver_if_waiting(draining)

      {:terminal_error, next_state, %Error{} = error, breaker_outcome} ->
        finish_stream_with_error(next_state, error, breaker_outcome)
    end
  end

  def handle_call(
        {:upstream_error, reason, status, headers_map},
        from,
        %{phase: :opening} = state
      ) do
    GenServer.reply(from, :stop)
    maybe_penalize_retry_after(state, status, headers_map)
    error = Error.from_transport(reason, state.host_key, 1)
    state = record_breaker_once(state, :failure)
    fail_open(state, error)
  end

  def handle_call(
        {:upstream_error, reason, _status, _headers},
        from,
        %{phase: :streaming} = state
      ) do
    GenServer.reply(from, :stop)

    error =
      Error.new(:stream, {:stream_interrupted, normalize_transport_reason(reason)},
        host: state.host_key,
        status: state.status,
        retryable?: false,
        message: "Stream interrupted for #{state.host_key}"
      )

    finish_stream_with_error(state, error, :failure)
  end

  def handle_call(:upstream_owner_down, from, state) do
    GenServer.reply(from, :stop)
    cleaned = cleanup_resources(state, :owner_down)
    {:stop, :normal, cleaned}
  end

  def handle_call(_stale_upstream_msg, _from, state) do
    {:reply, :stop, state}
  end

  @impl GenServer
  def handle_cast({:cancel_next, req_ref}, %{waiter: %{ref: req_ref}} = state) do
    {:noreply, %{state | waiter: nil}}
  end

  def handle_cast({:cancel_next, _other_ref}, state) do
    {:noreply, state}
  end

  @impl GenServer
  def handle_info({:DOWN, mon_ref, :process, _pid, _reason}, %{owner_mon: mon_ref} = state) do
    cleaned = cleanup_resources(state, :owner_down)
    {:stop, :normal, cleaned}
  end

  def handle_info({:DOWN, mon_ref, :process, _pid, :normal}, %{upstream_mon: mon_ref} = state) do
    next_state = %{state | upstream_pid: nil, upstream_mon: nil}

    if next_state.phase == :streaming and not next_state.upstream_done? do
      next_state = cancel_backpressure_timer(next_state)

      error =
        if next_state.pending_upstream != nil do
          consumer_timeout_error(next_state)
        else
          Error.new(:stream, {:stream_interrupted, :closed},
            host: next_state.host_key,
            status: next_state.status,
            retryable?: false,
            message: "Stream reader stopped unexpectedly for #{next_state.host_key}"
          )
        end

      finish_stream_with_error(%{next_state | pending_upstream: nil}, error, :success)
    else
      {:noreply, next_state}
    end
  end

  def handle_info(
        {:DOWN, mon_ref, :process, _pid, reason},
        %{upstream_mon: mon_ref, phase: :opening} = state
      ) do
    error = Error.from_transport(reason, state.host_key, 1)
    state = record_breaker_once(%{state | upstream_pid: nil, upstream_mon: nil}, :failure)
    fail_open(state, error)
  end

  def handle_info(
        {:DOWN, mon_ref, :process, _pid, reason},
        %{upstream_mon: mon_ref, phase: :streaming} = state
      ) do
    error =
      Error.new(:stream, {:stream_interrupted, normalize_transport_reason(reason)},
        host: state.host_key,
        status: state.status,
        retryable?: false,
        message: "Stream reader exited unexpectedly for #{state.host_key}"
      )

    finish_stream_with_error(%{state | upstream_pid: nil, upstream_mon: nil}, error, :failure)
  end

  def handle_info({:EXIT, _other_pid, _reason}, state) do
    {:noreply, state}
  end

  def handle_info(
        {:consumer_timeout, seq},
        %{phase: :streaming, backpressure_seq: seq, pending_upstream: from} = state
      )
      when not is_nil(from) do
    finish_stream_with_error(
      %{state | backpressure_timer: nil},
      consumer_timeout_error(state),
      :success
    )
  end

  def handle_info({:consumer_timeout, _stale_seq}, state), do: {:noreply, state}

  def handle_info(:request_timeout, %{phase: :streaming} = state) do
    finish_stream_with_error(
      %{state | request_timer: nil},
      request_deadline_error(state),
      :failure
    )
  end

  def handle_info({:chunk_timeout, seq}, %{phase: :streaming, chunk_seq: seq} = state) do
    timeout_ms = effective_chunk_timeout(state)

    error =
      Error.new(:timeout, :chunk_timeout,
        host: state.host_key,
        status: state.status,
        retryable?: false,
        message: "Stream chunk timeout after #{timeout_ms} ms from #{state.host_key}"
      )

    finish_stream_with_error(%{state | chunk_timer: nil}, error, :failure)
  end

  def handle_info({:chunk_timeout, _stale_seq}, state) do
    {:noreply, state}
  end

  def handle_info(:drain_timeout, %{phase: :draining} = state) do
    cleaned = cleanup_resources(%{state | drain_timer: nil}, :drain_timeout)
    {:stop, :normal, cleaned}
  end

  def handle_info(_message, state) do
    {:noreply, state}
  end

  @impl GenServer
  def terminate(_reason, state) do
    _ = cleanup_resources(state, :terminate)
    :ok
  end

  # --- Opening ---

  defp await_open(pid, open_ref, request, config, mode, open_deadline_ms, request_deadline_ms) do
    mon = Process.monitor(pid)
    clock = config.clock
    outcomes_table = Map.get(config.tables, :stream_outcomes)
    wait_ms = Clock.remaining(clock, open_deadline_ms)
    timer_ref = Clock.send_after(clock, self(), {:ab_httpc_open_timeout, open_ref}, wait_ms)

    receive do
      {:ab_httpc_stream_open, ^open_ref, {:ok, status, headers, final_host_key}} ->
        _ = Clock.cancel_timer(clock, timer_ref)
        Process.demonitor(mon, [:flush])

        {:ok,
         %__MODULE__{
           pid: pid,
           ref: open_ref,
           status: status,
           headers: headers,
           host_key: final_host_key,
           mode: mode,
           outcomes_table: outcomes_table,
           clock: clock,
           request_deadline_ms: request_deadline_ms
         }}

      {:ab_httpc_stream_open, ^open_ref, {:error, %Error{} = error}} ->
        _ = Clock.cancel_timer(clock, timer_ref)
        Process.demonitor(mon, [:flush])
        {:error, error}

      {:DOWN, ^mon, :process, ^pid, reason} ->
        _ = Clock.cancel_timer(clock, timer_ref)
        msg = "Stream process crashed while opening #{request.host_key}: #{inspect(reason)}"

        {:error,
         Error.new(:stream, {:stream_open_crashed, reason},
           host: request.host_key,
           retryable?: false,
           message: msg
         )}

      {:ab_httpc_open_timeout, ^open_ref} ->
        # Kill immediately so the linked supervised reader, socket, lease, and
        # half-open probe are torn down without waiting on a blocked worker.
        Process.exit(pid, :kill)

        receive do
          {:DOWN, ^mon, :process, ^pid, _reason} -> :ok
        after
          1_000 -> Process.demonitor(mon, [:flush])
        end

        {:error,
         Error.new(:timeout, :timeout,
           host: request.host_key,
           retryable?: false,
           message: "Timed out opening stream to #{request.host_key}"
         )}
    end
  end

  defp check_owner_alive(%{owner: owner, owner_mon: mon_ref} = state) do
    receive do
      {:DOWN, ^mon_ref, :process, ^owner, _reason} ->
        {:stop_owner_down, state}
    after
      0 ->
        if Process.alive?(owner), do: :ok, else: {:stop_owner_down, state}
    end
  end

  defp check_open_deadline(state) do
    if Clock.remaining(state.config.clock, state.open_deadline_ms) == 0 do
      {:error,
       Error.new(:timeout, :timeout,
         host: state.host_key,
         retryable?: false,
         message: "Stream open deadline exceeded for #{state.host_key}"
       ), state}
    else
      :ok
    end
  end

  defp check_fault(state) do
    meta = %{host: state.host_key, method: state.request.method, mode: state.mode}

    case Fault.point([:ab_httpc, :stream, :open], meta) do
      :ok -> :ok
      {:error, reason} -> {:error, Error.from_transport(reason, state.host_key, 1), state}
    end
  end

  defp acquire_concurrency(state) do
    remaining_ms = Clock.remaining(state.config.clock, state.open_deadline_ms)

    if remaining_ms == 0 do
      {:error,
       Error.new(:timeout, :timeout,
         host: state.host_key,
         retryable?: false,
         message: "Stream open deadline exceeded for #{state.host_key}"
       ), state}
    else
      configured_wait =
        state.request.concurrency_wait_timeout || state.config.concurrency_wait_timeout

      wait_ms = min(configured_wait, remaining_ms)

      case HostLimits.acquire_concurrency(
             state.config.host_limits_server,
             state.host_key,
             self(),
             wait_ms,
             clock: state.config.clock,
             deadline_ms: state.open_deadline_ms,
             watch_pid: state.owner
           ) do
        {:ok, lease_ref} ->
          {:ok, %{state | lease_ref: lease_ref}}

        {:error, :owner_down} ->
          {:stop_owner_down, state}

        {:error, :timeout} ->
          {:error,
           Error.new(:timeout, :timeout,
             host: state.host_key,
             retryable?: false,
             message: "Stream open deadline exceeded for #{state.host_key}"
           ), state}

        {:error, reason} ->
          {:error,
           Error.new(:overload, reason,
             host: state.host_key,
             retryable?: false
           ), state}
      end
    end
  end

  defp check_rate_limit(state) do
    case HostLimits.take_token(state.config.tables, state.config, state.host_key) do
      :ok ->
        :ok

      {:error, {:rate_limited, wait_ms}} ->
        {:error,
         Error.new(:rate_limited, :rate_limited,
           host: state.host_key,
           retry_after_ms: wait_ms,
           retryable?: false
         ), state}
    end
  end

  defp acquire_breaker(state, attempts_left) do
    case CircuitBreaker.ensure_started(state.config, state.host_key) do
      {:ok, breaker_pid} ->
        case CircuitBreaker.allow(breaker_pid, self()) do
          {:ok, token} ->
            {:ok, %{state | breaker_pid: breaker_pid, probe_token: token}}

          {:error, {:circuit_open, remaining_ms}} ->
            {:error,
             Error.new(:circuit_open, :circuit_open,
               host: state.host_key,
               retry_after_ms: remaining_ms,
               retryable?: false
             ), state}

          {:error, {:circuit_half_open, 0}} ->
            {:error,
             Error.new(:circuit_open, :circuit_half_open,
               host: state.host_key,
               retry_after_ms: 0,
               retryable?: false
             ), state}

          {:error, :breaker_unavailable} when attempts_left > 1 ->
            acquire_breaker(state, attempts_left - 1)

          {:error, :breaker_unavailable} ->
            {:error, Error.new(:overload, {:breaker_unavailable, :noproc}, host: state.host_key),
             state}
        end

      {:error, reason} ->
        {:error, Error.new(:overload, {:breaker_unavailable, reason}, host: state.host_key),
         state}
    end
  end

  defp start_upstream_reader(state) do
    worker_pid = self()
    req = state.request
    cfg = state.config
    remaining_open = Clock.remaining(cfg.clock, state.open_deadline_ms)

    if remaining_open == 0 do
      fail_open(
        state,
        Error.new(:timeout, :timeout,
          host: state.host_key,
          retryable?: false,
          message: "Stream open deadline exceeded for #{state.host_key}"
        )
      )
    else
      base_pool_timeout = req.pool_timeout || cfg.pool_timeout
      receive_timeout = req.receive_timeout || cfg.receive_timeout
      chunk_timeout = effective_chunk_timeout(state)

      system_clock? = cfg.clock == Clock.system()

      pool_timeout =
        if system_clock? do
          max(min(base_pool_timeout, remaining_open), 1)
        else
          max(base_pool_timeout, 1)
        end

      socket_receive_timeout = max(receive_timeout, chunk_timeout)

      finch_request_timeout =
        case state.request_deadline_ms do
          dl when is_integer(dl) and system_clock? ->
            max(Clock.remaining(cfg.clock, dl), 1)

          _ ->
            :infinity
        end

      chunk_call_timeout =
        case state.request_deadline_ms do
          dl when is_integer(dl) ->
            max(min(chunk_timeout, max(Clock.remaining(cfg.clock, dl), 1)), 1)

          nil ->
            max(chunk_timeout, 1)
        end

      headers = build_stream_headers(req, state.mode)
      max_error_bytes = state.stream_opts[:max_error_body_bytes]
      max_chunk_inflate = state.stream_opts[:max_buffered_bytes]

      case Task.Supervisor.start_child(cfg.stream_reader_sup, fn ->
             Process.link(worker_pid)
             Label.set(:httpc_stream_reader, String.byte_slice(state.host_key, 0, 128))

             Process.flag(:max_heap_size, %{size: @max_heap_words, kill: true, error_logger: true})

             run_finch_stream(
               worker_pid,
               cfg,
               req,
               headers,
               pool_timeout,
               socket_receive_timeout,
               finch_request_timeout,
               chunk_call_timeout,
               max_error_bytes,
               max_chunk_inflate
             )
           end) do
        {:ok, reader_pid} ->
          reader_mon = Process.monitor(reader_pid)
          {:noreply, %{state | upstream_pid: reader_pid, upstream_mon: reader_mon}}

        {:error, reason} ->
          error =
            Error.new(:overload, {:stream_reader_start_failed, reason},
              host: state.host_key,
              retryable?: false
            )

          fail_open(state, error)
      end
    end
  end

  defp run_finch_stream(
         worker_pid,
         config,
         req,
         headers,
         pool_timeout,
         receive_timeout,
         request_timeout,
         chunk_call_timeout,
         max_error_bytes,
         max_chunk_inflate
       ) do
    init_acc = %{
      phase: :await_status,
      status: nil,
      headers_list: [],
      headers_map: %{},
      inflater: :identity,
      error_chunks: [],
      error_bytes: 0,
      notified?: false
    }

    stream_fun = fn part, acc ->
      handle_stream_part(
        part,
        acc,
        worker_pid,
        req,
        chunk_call_timeout,
        max_error_bytes,
        max_chunk_inflate
      )
    end

    finch_req = Finch.build(req.method, req.url, headers, req.body)

    opts = [
      receive_timeout: max(receive_timeout, 1),
      pool_timeout: max(pool_timeout, 1),
      request_timeout: request_timeout
    ]

    result =
      try do
        Finch.stream_while(finch_req, config.finch, init_acc, stream_fun, opts)
      rescue
        e in RuntimeError ->
          if String.contains?(e.message, "Finch was unable to provide a connection") do
            {:error, %Mint.TransportError{reason: :checkout_timeout}, init_acc}
          else
            {:error, e, init_acc}
          end

        e ->
          {:error, e, init_acc}
      catch
        :exit, {:timeout, _} ->
          {:error, %Mint.TransportError{reason: :checkout_timeout}, init_acc}

        :exit, reason ->
          {:error, {:pool_exit, reason}, init_acc}
      end

    case result do
      {:ok, %{phase: :streaming} = acc} ->
        case Compression.finish_stream(acc.inflater) do
          :ok ->
            safe_worker_call(worker_pid, :upstream_done, @worker_call_timeout)

          {:error, :invalid_compressed_body} ->
            safe_worker_call(
              worker_pid,
              {:upstream_error, :invalid_compressed_body, nil, %{}},
              @worker_call_timeout
            )
        end

      {:ok, %{phase: :await_headers, status: status, headers_list: hlist}} ->
        headers_map = normalize_headers_map(hlist)
        dispatch_headers_complete(worker_pid, req, status, headers_map, true)

      {:ok, %{phase: :error_body, status: status, headers_map: headers_map, error_chunks: chunks}} ->
        body = chunks |> Enum.reverse() |> IO.iodata_to_binary()

        safe_worker_call(
          worker_pid,
          {:upstream_http_error, status, headers_map, body},
          @worker_call_timeout
        )

      {:ok, %{phase: :halted, inflater: inflater}} ->
        Compression.close_stream(inflater)
        :ok

      {:ok, %{phase: :redirect, status: status, headers_map: headers_map}} ->
        safe_worker_call(
          worker_pid,
          {:upstream_redirect, status, headers_map},
          @worker_call_timeout
        )

      {:ok, _other} ->
        safe_worker_call(worker_pid, {:upstream_error, :closed, nil, %{}}, @worker_call_timeout)

      {:error, reason, acc} ->
        Compression.close_stream(Map.get(acc, :inflater))

        safe_worker_call(
          worker_pid,
          {:upstream_error, reason, acc.status, acc.headers_map},
          @worker_call_timeout
        )
    end
  end

  # Ignore 1xx informational responses (e.g. 103 Early Hints) and await the final response.
  defp handle_stream_part({:status, status}, acc, _worker, _req, _ct, _max_err, _max_inf)
       when status in 100..199 do
    {:cont, %{acc | phase: :informational, status: status, headers_list: []}}
  end

  defp handle_stream_part(
         {:headers, _headers},
         %{phase: :informational} = acc,
         _w,
         _r,
         _ct,
         _me,
         _mi
       ) do
    {:cont, %{acc | phase: :await_status, status: nil, headers_list: []}}
  end

  defp handle_stream_part({:status, status}, acc, _worker, _req, _ct, _max_err, _max_inf) do
    {:cont, %{acc | phase: :await_headers, status: status, headers_list: []}}
  end

  defp handle_stream_part(
         {:headers, headers},
         %{phase: :await_headers, status: status} = acc,
         worker_pid,
         req,
         _chunk_timeout,
         _max_err,
         _max_inf
       ) do
    headers_map = normalize_headers_map(headers)

    cond do
      status in 200..299 ->
        inflater =
          if req.compressed do
            case Compression.content_encoding(headers_map) do
              enc when enc in [:identity, :gzip, :deflate] ->
                {:ok, z} = Compression.init_stream(enc)
                z

              {:unsupported, _} ->
                :identity
            end
          else
            :identity
          end

        case safe_worker_call(
               worker_pid,
               {:upstream_open, status, headers_map},
               @worker_call_timeout
             ) do
          :ok ->
            {:cont,
             %{
               acc
               | phase: :streaming,
                 headers_map: headers_map,
                 inflater: inflater,
                 notified?: true
             }}

          _ ->
            Compression.close_stream(inflater)
            {:halt, %{acc | phase: :halted, inflater: :identity}}
        end

      req.redirect and Redirect.redirect_status?(status) ->
        {:halt, %{acc | phase: :redirect, headers_map: headers_map}}

      true ->
        {:cont, %{acc | phase: :error_body, headers_map: headers_map}}
    end
  end

  defp handle_stream_part(
         {:data, chunk},
         %{phase: :streaming} = acc,
         worker_pid,
         _req,
         chunk_call_timeout,
         _max_err,
         max_inflate
       ) do
    case Compression.feed_stream(acc.inflater, chunk, max_inflate) do
      {:ok, <<>>} ->
        {:cont, acc}

      {:ok, decoded} ->
        case safe_worker_call(worker_pid, {:upstream_chunk, decoded}, chunk_call_timeout) do
          :ok ->
            {:cont, acc}

          _ ->
            Compression.close_stream(acc.inflater)
            {:halt, %{acc | phase: :halted, inflater: :identity}}
        end

      {:error, reason} ->
        Compression.close_stream(acc.inflater)

        safe_worker_call(
          worker_pid,
          {:upstream_error, reason, acc.status, acc.headers_map},
          @worker_call_timeout
        )

        {:halt, %{acc | phase: :halted, inflater: :identity}}
    end
  end

  defp handle_stream_part(
         {:data, chunk},
         %{phase: :error_body, error_bytes: bytes, error_chunks: chunks} = acc,
         _worker,
         _req,
         _ct,
         max_error_bytes,
         _max_inf
       ) do
    remaining = max(max_error_bytes - bytes, 0)

    if remaining == 0 do
      {:halt, acc}
    else
      piece =
        if byte_size(chunk) <= remaining do
          chunk
        else
          binary_part(chunk, 0, remaining)
        end

      next_bytes = bytes + byte_size(piece)
      next_acc = %{acc | error_bytes: next_bytes, error_chunks: [piece | chunks]}
      if next_bytes >= max_error_bytes, do: {:halt, next_acc}, else: {:cont, next_acc}
    end
  end

  defp handle_stream_part(
         {:trailers, trailers},
         %{phase: :streaming} = acc,
         worker_pid,
         _,
         _,
         _,
         _
       ) do
    _ = safe_worker_call(worker_pid, {:upstream_trailers, trailers}, @worker_call_timeout)
    {:cont, acc}
  end

  defp handle_stream_part(_other, acc, _worker, _req, _ct, _me, _mi), do: {:cont, acc}

  defp dispatch_headers_complete(worker_pid, req, status, headers_map, true) do
    cond do
      status in 200..299 ->
        if safe_worker_call(
             worker_pid,
             {:upstream_open, status, headers_map},
             @worker_call_timeout
           ) == :ok do
          safe_worker_call(worker_pid, :upstream_done, @worker_call_timeout)
        end

      req.redirect and Redirect.redirect_status?(status) ->
        safe_worker_call(
          worker_pid,
          {:upstream_redirect, status, headers_map},
          @worker_call_timeout
        )

      true ->
        safe_worker_call(
          worker_pid,
          {:upstream_http_error, status, headers_map, ""},
          @worker_call_timeout
        )
    end
  end

  defp safe_worker_call(worker_pid, msg, timeout_ms) do
    GenServer.call(worker_pid, msg, max(timeout_ms, 1))
  catch
    :exit, _reason -> :stop
  end

  defp build_stream_headers(req, mode) do
    headers = req.headers

    headers =
      if mode == :sse and not has_header?(headers, "accept") do
        headers ++ [{"accept", "text/event-stream"}]
      else
        headers
      end

    if req.compressed and not has_header?(headers, "accept-encoding") do
      headers ++ [{"accept-encoding", "gzip, deflate"}]
    else
      headers
    end
  end

  defp normalize_headers_map(headers_list) do
    Enum.reduce(headers_list, %{}, fn {name, value}, acc ->
      key = String.downcase(to_string(name))
      Map.update(acc, key, [value], &(&1 ++ [value]))
    end)
  end

  defp has_header?(headers, target) do
    Enum.any?(headers, fn {name, _val} -> name == target end)
  end

  defp fail_open(state, %Error{} = error) do
    state = stop_upstream(state)
    state = release_lease_once(state)
    emit_stop(state, :error, error)
    send(state.owner, {:ab_httpc_stream_open, state.open_ref, {:error, error}})
    {:stop, :normal, %{state | phase: :closed}}
  end

  # --- Streaming part handling ---

  defp reduce_parts([], state), do: {:continue, state}

  defp reduce_parts([{:data, chunk} | rest], state) when is_binary(chunk) do
    meta = %{host: state.host_key, mode: state.mode}

    case Fault.point([:ab_httpc, :stream, :chunk], meta) do
      {:error, reason} ->
        error =
          Error.new(:stream, {:stream_interrupted, reason},
            host: state.host_key,
            status: state.status,
            retryable?: false
          )

        {:terminal_error, state, error, :failure}

      :ok ->
        bytes = byte_size(chunk)
        Telemetry.emit([:ab, :httpc, :stream, :chunk], %{bytes: bytes}, meta)
        state = %{state | bytes_received: state.bytes_received + bytes}

        case process_chunk(chunk, state) do
          {:ok, next_state} ->
            reduce_parts(rest, next_state)

          {:error, next_state, error, breaker_outcome} ->
            {:terminal_error, next_state, error, breaker_outcome}
        end
    end
  end

  defp reduce_parts([:done | _rest], state) do
    case state.mode do
      :sse ->
        {:ok, _events, next_parser} = Parser.finish(state.sse_parser)
        {:terminal_done, %{state | sse_parser: next_parser}}

      :raw ->
        {:terminal_done, state}
    end
  end

  defp process_chunk(chunk, %{mode: :raw} = state) do
    enqueue_item(state, {:chunk, chunk}, byte_size(chunk))
  end

  defp process_chunk(chunk, %{mode: :sse} = state) do
    case Parser.feed_partial(state.sse_parser, chunk) do
      {:ok, events, next_parser} ->
        enqueue_sse_events(events, %{state | sse_parser: next_parser})

      {:error, parse_reason, partial_events} ->
        error =
          Error.new(:sse_parse, parse_reason,
            host: state.host_key,
            status: state.status,
            retryable?: false,
            message: "Malformed SSE stream from #{state.host_key}: #{inspect(parse_reason)}"
          )

        # Deliver any valid events that preceded the malformed line in the same chunk.
        case enqueue_sse_events(partial_events, state) do
          {:ok, next_state} -> {:error, next_state, error, :success}
          {:error, _, _, _} = earlier_err -> earlier_err
        end
    end
  end

  defp enqueue_sse_events([], state), do: {:ok, state}

  defp enqueue_sse_events([%Event{} = event | rest], state) do
    is_err? = Event.error?(event)
    event_bytes = sse_event_bytes(event)

    Telemetry.emit(
      [:ab, :httpc, :stream, :event],
      %{bytes: event_bytes},
      %{host: state.host_key, event_type: event.event, error_event: is_err?}
    )

    state = %{state | events_emitted: state.events_emitted + 1}

    cond do
      is_err? and state.stream_opts[:fail_on_error_event] ->
        error = Error.from_sse_error_event(event, state.host_key, state.status || 200)
        {:error, state, error, :failure}

      is_err? ->
        # The provider still reported an outage even when error events are returned as data.
        state = record_breaker_once(state, :failure)

        case enqueue_item(state, {:event, event}, event_bytes) do
          {:ok, next_state} -> enqueue_sse_events(rest, next_state)
          {:error, _, _, _} = err -> err
        end

      true ->
        case enqueue_item(state, {:event, event}, event_bytes) do
          {:ok, next_state} -> enqueue_sse_events(rest, next_state)
          {:error, _, _, _} = err -> err
        end
    end
  end

  defp sse_event_bytes(%Event{event: event_name, data: data, id: id}) do
    id_bytes = if is_binary(id), do: byte_size(id), else: 0
    byte_size(event_name) + byte_size(data) + id_bytes
  end

  defp enqueue_item(state, item, bytes) do
    next_len = state.queue_len + 1
    next_bytes = state.queue_bytes + bytes
    max_items = state.stream_opts[:max_buffered_items]
    max_bytes = state.stream_opts[:max_buffered_bytes]

    if next_len > max_items or next_bytes > max_bytes do
      error =
        Error.new(:overload, :stream_buffer_overflow,
          host: state.host_key,
          status: state.status,
          retryable?: false,
          message: "Stream buffer overflow for #{state.host_key} (slow consumer)"
        )

      {:error, state, error, :success}
    else
      {:ok,
       %{
         state
         | queue: :queue.in({item, bytes}, state.queue),
           queue_len: next_len,
           queue_bytes: next_bytes
       }}
    end
  end

  defp finish_stream_with_error(state, %Error{} = error, breaker_outcome) do
    state = reply_pending_upstream_stop(state)
    state = cancel_chunk_timer(state)
    state = cancel_backpressure_timer(state)
    state = cancel_request_timer(state)
    state = stop_upstream(state)
    state = record_breaker_once(state, breaker_outcome)
    state = release_lease_once(state)
    emit_stop(state, :error, error)

    next_state =
      %{
        state
        | phase: :draining,
          upstream_done?: true,
          queue: :queue.in({{:error, error}, 0}, state.queue),
          queue_len: state.queue_len + 1
      }
      |> schedule_drain_timer()

    deliver_if_waiting(next_state)
  end

  defp deliver_to_waiter(state) do
    state = drop_expired_waiter(state)

    case state.waiter do
      nil ->
        state

      %{from: from} ->
        case pop_queue(state) do
          {:item, item, next_state} ->
            GenServer.reply(from, item)
            %{next_state | waiter: nil}

          :empty ->
            state
        end
    end
  end

  defp maybe_resume_upstream(%{queue_len: 0, pending_upstream: from} = state)
       when not is_nil(from) do
    next_state =
      %{state | pending_upstream: nil, backpressure_seq: state.backpressure_seq + 1}
      |> cancel_backpressure_timer()
      |> schedule_chunk_timer()

    GenServer.reply(from, :ok)
    next_state
  end

  defp maybe_resume_upstream(state), do: state

  defp reply_pending_upstream_stop(%{pending_upstream: nil} = state), do: state

  defp reply_pending_upstream_stop(%{pending_upstream: from} = state) do
    GenServer.reply(from, :stop)
    %{state | pending_upstream: nil}
  end

  defp deliver_if_waiting(state) do
    state = drop_expired_waiter(state)

    case state.waiter do
      nil ->
        {:noreply, state}

      %{from: from} ->
        case pop_queue(state) do
          {:item, item, next_state} ->
            GenServer.reply(from, item)
            cleared = %{next_state | waiter: nil}

            if cleared.upstream_done? and cleared.queue_len == 0 do
              record_clean_done(cleared)
              {:stop, :normal, cleared}
            else
              {:noreply, cleared}
            end

          :empty ->
            if state.upstream_done? do
              record_clean_done(state)
              GenServer.reply(from, :done)
              {:stop, :normal, %{state | waiter: nil}}
            else
              {:noreply, state}
            end
        end
    end
  end

  defp drop_expired_waiter(
         %{waiter: %{from: from, ref: req_ref, deadline_ms: deadline_ms}} = state
       ) do
    if caller_expired?(state.config.clock, from, req_ref, deadline_ms) do
      %{state | waiter: nil}
    else
      state
    end
  end

  defp drop_expired_waiter(state), do: state

  defp caller_expired?(clock, {caller_pid, _tag}, req_ref, deadline_ms) do
    cond do
      not Process.alive?(caller_pid) ->
        true

      Clock.monotonic_time(clock, :millisecond) >= deadline_ms ->
        true

      true ->
        receive do
          {:"$gen_cast", {:cancel_next, ^req_ref}} -> true
        after
          0 -> false
        end
    end
  end

  defp maybe_penalize_retry_after(state, status, headers)
       when status in [429, 503] and is_map(headers) do
    retry_after_ms = Retry.parse_retry_after(headers, state.config.clock)

    if is_integer(retry_after_ms) and retry_after_ms > 0 do
      HostLimits.penalize(state.config.tables, state.config, state.host_key, retry_after_ms)
    end

    retry_after_ms
  end

  defp maybe_penalize_retry_after(state, _status, headers) when is_map(headers) do
    Retry.parse_retry_after(headers, state.config.clock)
  end

  defp maybe_penalize_retry_after(_state, _status, _headers), do: nil

  defp maybe_stop_after_reply(item, next_state) do
    if next_state.upstream_done? and next_state.queue_len == 0 do
      record_clean_done(next_state)
      {:stop, :normal, item, next_state}
    else
      {:reply, item, next_state}
    end
  end

  defp pop_queue(%{queue_len: 0}), do: :empty

  defp pop_queue(state) do
    {{:value, {item, bytes}}, rest} = :queue.out(state.queue)

    next_state = %{
      state
      | queue: rest,
        queue_len: state.queue_len - 1,
        queue_bytes: max(state.queue_bytes - bytes, 0)
    }

    {:item, item, next_state}
  end

  # --- Outcome & Cleanup helpers ---

  defp record_clean_done(%{config: %{clock: clock, tables: tables}, open_ref: open_ref}) do
    case Map.get(tables, :stream_outcomes) do
      nil ->
        :ok

      outcomes_table ->
        now_ms = Clock.monotonic_time(clock, :millisecond)
        :ets.insert(outcomes_table, {open_ref, :done, now_ms})
        :ok
    end
  rescue
    ArgumentError -> :ok
  end

  defp cleanly_finished?(nil, _open_ref), do: false

  defp cleanly_finished?(outcomes_table, open_ref) do
    case :ets.lookup(outcomes_table, open_ref) do
      [{^open_ref, :done, _ts}] -> true
      _ -> false
    end
  rescue
    ArgumentError -> false
  end

  defp cleanup_resources(state, reason) do
    state = reply_pending_upstream_stop(state)
    state = cancel_chunk_timer(state)
    state = cancel_backpressure_timer(state)
    state = cancel_request_timer(state)
    state = cancel_drain_timer(state)
    state = stop_upstream(state)
    state = cancel_probe_if_held(state)
    state = release_lease_once(state)

    if state.phase in [:opening, :streaming] do
      emit_stop(state, :cancelled, Error.new(:stream, reason, host: state.host_key))
    end

    %{state | phase: :closed}
  end

  defp stop_upstream(%{upstream_pid: nil, upstream_mon: nil} = state), do: state

  defp stop_upstream(%{upstream_pid: pid, upstream_mon: mon} = state) do
    if is_reference(mon), do: Process.demonitor(mon, [:flush])

    if is_pid(pid) do
      _ =
        try do
          Task.Supervisor.terminate_child(state.config.stream_reader_sup, pid)
        catch
          :exit, _reason -> :ok
        end

      receive do
        {:EXIT, ^pid, _reason} -> :ok
      after
        200 -> :ok
      end
    end

    %{state | upstream_pid: nil, upstream_mon: nil}
  end

  defp record_breaker_once(%{outcome_recorded?: true} = state, _outcome), do: state
  defp record_breaker_once(%{breaker_pid: nil} = state, _outcome), do: state

  defp record_breaker_once(%{breaker_pid: pid, probe_token: token} = state, :success) do
    CircuitBreaker.record_success(pid, token)
    %{state | outcome_recorded?: true, probe_token: nil}
  end

  defp record_breaker_once(%{breaker_pid: pid, probe_token: token} = state, :failure) do
    CircuitBreaker.record_failure(pid, token)
    %{state | outcome_recorded?: true, probe_token: nil}
  end

  defp cancel_probe_if_held(%{breaker_pid: pid, probe_token: token, outcome_recorded?: false} = s)
       when is_pid(pid) and not is_nil(token) do
    CircuitBreaker.cancel_probe(pid, token)
    %{s | probe_token: nil}
  end

  defp cancel_probe_if_held(state), do: state

  defp release_lease_once(%{lease_ref: nil} = state), do: state

  defp release_lease_once(%{lease_ref: ref, config: config} = state) do
    HostLimits.release_concurrency(config.host_limits_server, ref, config.tables)
    %{state | lease_ref: nil}
  end

  defp schedule_chunk_timer(state) do
    seq = state.chunk_seq + 1
    timeout_ms = effective_chunk_timeout(state)
    timer = Clock.send_after(state.config.clock, self(), {:chunk_timeout, seq}, timeout_ms)
    %{state | chunk_timer: timer, chunk_seq: seq}
  end

  defp reset_chunk_timer(state) do
    state |> cancel_chunk_timer() |> schedule_chunk_timer()
  end

  defp cancel_chunk_timer(%{chunk_timer: nil} = state), do: state

  defp cancel_chunk_timer(%{chunk_timer: ref, config: config} = state) do
    _ = Clock.cancel_timer(config.clock, ref)
    %{state | chunk_timer: nil}
  end

  defp schedule_drain_timer(state) do
    state = cancel_drain_timer(state)
    timeout_ms = effective_chunk_timeout(state)
    timer = Clock.send_after(state.config.clock, self(), :drain_timeout, timeout_ms)
    %{state | drain_timer: timer}
  end

  defp cancel_drain_timer(%{drain_timer: nil} = state), do: state

  defp cancel_drain_timer(%{drain_timer: ref, config: config} = state) do
    _ = Clock.cancel_timer(config.clock, ref)
    %{state | drain_timer: nil}
  end

  defp schedule_request_timer(%{request_deadline_ms: nil} = state), do: state

  defp schedule_request_timer(%{request_deadline_ms: dl, config: config} = state) do
    state = cancel_request_timer(state)
    remaining = Clock.remaining(config.clock, dl)
    timer = Clock.send_after(config.clock, self(), :request_timeout, remaining)
    %{state | request_timer: timer}
  end

  defp cancel_request_timer(%{request_timer: nil} = state), do: state

  defp cancel_request_timer(%{request_timer: ref, config: config} = state) do
    _ = Clock.cancel_timer(config.clock, ref)
    %{state | request_timer: nil}
  end

  defp request_deadline_expired?(%{request_deadline_ms: nil}), do: false

  defp request_deadline_expired?(%{request_deadline_ms: dl, config: config}) do
    Clock.remaining(config.clock, dl) == 0
  end

  defp schedule_backpressure_timer(state) do
    state = cancel_backpressure_timer(state)
    seq = state.backpressure_seq + 1
    timeout_ms = effective_chunk_timeout(state)
    timer = Clock.send_after(state.config.clock, self(), {:consumer_timeout, seq}, timeout_ms)
    %{state | backpressure_timer: timer, backpressure_seq: seq}
  end

  defp cancel_backpressure_timer(%{backpressure_timer: nil} = state), do: state

  defp cancel_backpressure_timer(%{backpressure_timer: ref, config: config} = state) do
    _ = Clock.cancel_timer(config.clock, ref)
    %{state | backpressure_timer: nil}
  end

  defp consumer_timeout_error(state) do
    Error.new(:timeout, :consumer_timeout,
      host: state.host_key,
      status: state.status,
      retryable?: false,
      message: "Stream consumer did not drain buffered chunk in time for #{state.host_key}"
    )
  end

  defp redact_status_state(%{request: %Request{} = req} = state) do
    redacted_headers =
      req.headers
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Telemetry.redact_headers()

    safe_url =
      case URI.parse(req.url) do
        %URI{userinfo: nil, query: nil} -> req.url
        %URI{} = uri -> URI.to_string(%{uri | userinfo: nil, query: nil})
      end

    safe_req = %{
      req
      | url: safe_url,
        headers: redacted_headers,
        body: if(req.body != nil, do: "[REDACTED]", else: nil)
    }

    %{
      state
      | request: safe_req,
        headers: Telemetry.redact_headers(state.headers || %{})
    }
  end

  defp redact_status_state(other), do: other

  defp request_deadline_error(state) do
    Error.new(:timeout, :timeout,
      host: state.host_key,
      status: state.status,
      retryable?: false,
      message: "Stream request deadline exceeded for #{state.host_key}"
    )
  end

  defp effective_chunk_timeout(state) do
    state.request.chunk_timeout || state.config.chunk_timeout
  end

  defp effective_open_timeout(request, config, stream_opts) do
    stream_opts[:open_timeout] ||
      request.receive_timeout ||
      config.receive_timeout
  end

  defp emit_stop(state, outcome, error) do
    Telemetry.emit(
      [:ab, :httpc, :stream, :stop],
      %{
        duration: Telemetry.duration_since(state.started_native),
        bytes: state.bytes_received,
        events: state.events_emitted
      },
      %{
        host: state.host_key,
        method: state.request.method,
        mode: state.mode,
        outcome: outcome,
        status: state.status,
        error_type: error && error.type,
        reason: error && Telemetry.error_tag(error.reason)
      }
    )
  end

  defp normalize_transport_reason(%Mint.TransportError{reason: reason}), do: reason
  defp normalize_transport_reason(%Mint.HTTPError{reason: reason}), do: sanitize_reason(reason)
  defp normalize_transport_reason(%Finch.TransportError{reason: reason}), do: reason
  defp normalize_transport_reason(%Finch.HTTPError{reason: reason}), do: sanitize_reason(reason)
  defp normalize_transport_reason(%Finch.Error{reason: reason}), do: reason
  defp normalize_transport_reason(reason) when is_atom(reason), do: reason
  defp normalize_transport_reason({tag, _}) when is_atom(tag), do: tag
  defp normalize_transport_reason(_other), do: :stream_interrupted

  defp sanitize_reason(atom) when is_atom(atom), do: atom
  defp sanitize_reason({tag, _}) when is_atom(tag), do: tag
  defp sanitize_reason(_), do: :http_error

  defp validate_stream_opts(opts) do
    defaults = [
      fail_on_error_event: true,
      max_line_bytes: 256 * 1024,
      max_event_bytes: 1024 * 1024,
      validate_utf8: true,
      max_buffered_items: @default_max_buffered_items,
      max_buffered_bytes: @default_max_buffered_bytes,
      max_error_body_bytes: @default_max_error_body_bytes,
      open_timeout: nil
    ]

    case Keyword.validate(opts, defaults) do
      {:ok, validated} ->
        if valid_stream_opts?(validated) do
          {:ok, validated}
        else
          {:error, Error.new(:invalid_request, :invalid_stream_options, retryable?: false)}
        end

      {:error, invalid_keys} ->
        {:error,
         Error.new(:invalid_request, {:unknown_stream_options, invalid_keys}, retryable?: false)}
    end
  end

  defp valid_stream_opts?(opts) do
    is_boolean(opts[:fail_on_error_event]) and
      is_boolean(opts[:validate_utf8]) and
      pos_int?(opts[:max_line_bytes]) and
      pos_int?(opts[:max_event_bytes]) and
      pos_int?(opts[:max_buffered_items]) and
      pos_int?(opts[:max_buffered_bytes]) and
      pos_int?(opts[:max_error_body_bytes]) and
      (is_nil(opts[:open_timeout]) or pos_int?(opts[:open_timeout]))
  end

  defp pos_int?(n), do: is_integer(n) and n > 0
end
