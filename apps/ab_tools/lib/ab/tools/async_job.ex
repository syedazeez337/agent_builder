defmodule AB.Tools.AsyncJob do
  @moduledoc """
  Supervised background command execution and event-driven job control for
  `AB.Tools.Elish` (#174, v10-C).

  Each background job runs in its own supervised `GenServer` under
  `AB.Tools.SessionSupervisor`, registered in `AB.Tools.SessionRegistry` under
  `{:async_job, job_id}`, with:

    * bounded ring-buffer stdout/stderr capture (`max_heap_size` + 128 KiB ring);
    * event-driven, pattern-triggered wait (`await/4` with `:pattern` regex) that
      wakes immediately on exit, regex match, or heartbeat timeout;
    * incremental output deltas (`output_delta`, `bytes_delta`, `lines_read`) so
      agents monitor long builds, downloads, and training runs without `sleep`
      polling loops;
    * guaranteed process-group teardown on cancel, owner crash, or supervisor
      shutdown (W1, W2, W8);
    * telemetry events `[:ab, :tools, :async_job, :start | :heartbeat | :match | :exit | :kill]`.
  """

  use GenServer

  alias AB.Data.ID
  alias AB.Tools.{Context, Elish, PwshSession, UnixSession}

  @max_heap_words 8_000_000
  @default_idle_ttl_ms 300_000
  @max_waiters 8
  @max_ring_bytes 131_072

  @doc "Child spec for `DynamicSupervisor`."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      restart: :temporary,
      shutdown: 2_000
    }
  end

  @doc "Starts a supervised async job process."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    job_id = Keyword.fetch!(opts, :job_id)
    name = {:via, Registry, {AB.Tools.SessionRegistry, {:async_job, job_id}}}

    GenServer.start_link(__MODULE__, opts,
      name: name,
      spawn_opt: [max_heap_size: %{size: @max_heap_words, kill: true, error_logger: false}]
    )
  end

  @doc "Starts `command` asynchronously in `cwd` and returns `{:ok, job_id}`."
  @spec start_job(String.t(), String.t(), Context.t(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def start_job(command, cwd, %Context{} = context, opts \\ [])
      when is_binary(command) and is_binary(cwd) do
    job_id = "job_" <> String.slice(ID.new!(), 0, 12)
    session_key = Keyword.get(opts, :session_key, {:bg, job_id})
    elish_opts = Keyword.put(opts, :session_key, session_key)

    child_opts = [
      job_id: job_id,
      run_id: context.run_id,
      command: command,
      cwd: cwd,
      context: context,
      owner: Map.get(context.metadata, :agent_owner),
      session_key: session_key,
      elish_opts: elish_opts
    ]

    case DynamicSupervisor.start_child(AB.Tools.SessionSupervisor, {__MODULE__, child_opts}) do
      {:ok, _pid} -> {:ok, job_id}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Returns current job status (`running`, `completed`, `failed`, or `killed`) with live progress metrics."
  @spec status(String.t(), String.t() | nil) ::
          {:ok, map()} | {:error, :not_found | :unauthorized | :job_timeout}
  def status(job_id, run_id \\ nil) when is_binary(job_id) do
    call_job(job_id, {:status, run_id}, 5_000)
  end

  @doc """
  Waits up to `wait_ms` for `job_id` to finish, match `:pattern`, or hit the
  heartbeat timeout, returning incremental output deltas and live metrics.

  Options:
    * `:pattern` - optional regex string or `%Regex{}` to wake early when matched
      against streamed stdout/stderr.
  """
  @spec await(String.t(), pos_integer(), String.t() | nil, keyword()) ::
          {:ok, map()}
          | {:error,
             :not_found | :unauthorized | :job_timeout | :too_many_waiters | :invalid_pattern}
  def await(job_id, wait_ms \\ 30_000, run_id \\ nil, opts \\ [])
      when is_binary(job_id) and is_integer(wait_ms) and wait_ms > 0 and is_list(opts) do
    with {:ok, compiled} <- compile_pattern(Keyword.get(opts, :pattern)) do
      call_job(job_id, {:await, wait_ms, run_id, compiled}, wait_ms + 2_000)
    end
  end

  @doc "Cancels and terminates `job_id` cleanly, tearing down its OS process group."
  @spec kill_job(String.t(), String.t() | nil) ::
          {:ok, map()} | {:error, :not_found | :unauthorized | :job_timeout}
  def kill_job(job_id, run_id \\ nil) when is_binary(job_id) do
    call_job(job_id, {:kill, run_id}, 5_000)
  end

  defp compile_pattern(nil), do: {:ok, nil}
  defp compile_pattern(%Regex{} = re), do: {:ok, re}

  defp compile_pattern(str) when is_binary(str) and byte_size(str) > 0 do
    case Regex.compile(str) do
      {:ok, re} -> {:ok, re}
      {:error, _} -> {:error, :invalid_pattern}
    end
  end

  defp compile_pattern(_), do: {:error, :invalid_pattern}

  defp call_job(job_id, msg, timeout) do
    case Registry.lookup(AB.Tools.SessionRegistry, {:async_job, job_id}) do
      [{pid, _}] ->
        try do
          GenServer.call(pid, msg, timeout)
        catch
          :exit, {:timeout, _} -> {:error, :job_timeout}
          :exit, _ -> {:error, :not_found}
        end

      [] ->
        {:error, :not_found}
    end
  end

  @impl GenServer
  def init(opts) do
    Process.flag(:trap_exit, true)
    job_id = Keyword.fetch!(opts, :job_id)
    run_id = Keyword.get(opts, :run_id)
    command = Keyword.fetch!(opts, :command)
    cwd = Keyword.fetch!(opts, :cwd)
    context = Keyword.fetch!(opts, :context)
    owner = Keyword.get(opts, :owner)
    session_key = Keyword.get(opts, :session_key)
    elish_opts = Keyword.get(opts, :elish_opts, [])

    Process.set_label({:ab_async_job, job_id})
    owner_ref = if is_pid(owner), do: Process.monitor(owner), else: nil

    parent = self()

    streaming_opts =
      Keyword.put(elish_opts, :on_output, fn chunk -> send(parent, {:job_chunk, chunk}) end)

    :telemetry.execute(
      [:ab, :tools, :async_job, :start],
      %{count: 1},
      %{job_id: job_id, run_id: run_id, cwd: cwd}
    )

    {:ok, worker_pid} =
      Task.start_link(fn ->
        result = Elish.run(command, cwd, context, streaming_opts)
        send(parent, {:job_done, result})
      end)

    {:ok,
     %{
       job_id: job_id,
       run_id: run_id,
       cwd: cwd,
       session_key: session_key,
       status: :running,
       started_ms: System.monotonic_time(:millisecond),
       finished_ms: nil,
       result: nil,
       worker_pid: worker_pid,
       owner_ref: owner_ref,
       ring_buf: "",
       ring_start_offset: 0,
       bytes_read: 0,
       lines_read: 0,
       read_cursor: 0,
       waiters: []
     }}
  end

  @impl GenServer
  def handle_call({:status, req_run_id}, _from, state) do
    if authorized_run?(state.run_id, req_run_id) do
      {payload, next_state} = build_status_with_delta(state, %{})
      {:reply, {:ok, payload}, next_state}
    else
      {:reply, {:error, :unauthorized}, state}
    end
  end

  def handle_call({:await, wait_ms, req_run_id, pattern}, from, %{status: :running} = state) do
    cond do
      not authorized_run?(state.run_id, req_run_id) ->
        {:reply, {:error, :unauthorized}, state}

      length(state.waiters) >= @max_waiters ->
        {:reply, {:error, :too_many_waiters}, state}

      not is_nil(pattern) ->
        unread = unread_slice(state)

        case find_pattern_match(unread, pattern) do
          {:match, matched_text} ->
            emit_match_telemetry(state, matched_text)

            {payload, next_state} =
              build_status_with_delta(state, %{"matched" => true, "match" => matched_text})

            {:reply, {:ok, payload}, next_state}

          :nomatch ->
            ref = Process.send_after(self(), {:wait_timeout, from}, wait_ms)
            {:noreply, %{state | waiters: [{from, ref, pattern} | state.waiters]}}
        end

      true ->
        ref = Process.send_after(self(), {:wait_timeout, from}, wait_ms)
        {:noreply, %{state | waiters: [{from, ref, nil} | state.waiters]}}
    end
  end

  def handle_call({:await, _wait_ms, req_run_id, pattern}, _from, state) do
    if authorized_run?(state.run_id, req_run_id) do
      extra =
        if is_nil(pattern) do
          %{}
        else
          case find_pattern_match(state.ring_buf, pattern) do
            {:match, matched_text} -> %{"matched" => true, "match" => matched_text}
            :nomatch -> %{"matched" => false}
          end
        end

      {payload, next_state} = build_status_with_delta(state, extra)
      {:reply, {:ok, payload}, next_state}
    else
      {:reply, {:error, :unauthorized}, state}
    end
  end

  def handle_call({:kill, req_run_id}, _from, state) do
    if authorized_run?(state.run_id, req_run_id) do
      state = cancel_worker(state)
      {payload, next_state} = build_status_with_delta(state, %{})
      {:stop, :normal, {:ok, payload}, next_state}
    else
      {:reply, {:error, :unauthorized}, state}
    end
  end

  defp authorized_run?(_job_run_id, nil), do: true
  defp authorized_run?(nil, _req_run_id), do: true
  defp authorized_run?(same, same), do: true
  defp authorized_run?(_, _), do: false

  @impl GenServer
  def handle_info({:job_chunk, chunk}, %{status: :running} = state) when is_binary(chunk) do
    if byte_size(chunk) == 0 do
      {:noreply, state}
    else
      next = append_ring(state, chunk)
      next = wake_matching_waiters(next)
      {:noreply, next}
    end
  end

  def handle_info({:job_done, result}, %{status: :running} = state) do
    next_status =
      case result do
        {:ok, %{"exit_code" => 0}} -> :completed
        {:ok, %{"exit_code" => code}} when is_integer(code) -> :failed
        {:ok, _} -> :completed
        {:error, _} -> :failed
      end

    # Capture output into ring buffer if the command ran via a non-streaming tier (e.g. builtin).
    state =
      case result do
        {:ok, %{"output" => out}} when is_binary(out) and state.bytes_read == 0 and out != "" ->
          append_ring(state, out)

        _ ->
          state
      end

    now = System.monotonic_time(:millisecond)

    next = %{
      state
      | status: next_status,
        finished_ms: now,
        result: result,
        worker_pid: nil
    }

    :telemetry.execute(
      [:ab, :tools, :async_job, :exit],
      %{
        elapsed_ms: max(now - next.started_ms, 0),
        bytes_read: next.bytes_read,
        lines_read: next.lines_read
      },
      %{job_id: next.job_id, run_id: next.run_id, status: next_status}
    )

    next = reply_all_waiters(next)
    Process.send_after(self(), :ttl_expired, @default_idle_ttl_ms)
    {:noreply, %{next | waiters: []}}
  end

  def handle_info({:wait_timeout, from}, state) do
    {matched, remaining} = Enum.split_with(state.waiters, fn {f, _ref, _pat} -> f == from end)

    next =
      case matched do
        [{^from, _ref, pat} | _] ->
          extra = if is_nil(pat), do: %{}, else: %{"matched" => false}
          {payload, updated} = build_status_with_delta(state, extra)

          :telemetry.execute(
            [:ab, :tools, :async_job, :heartbeat],
            %{
              elapsed_ms: payload["elapsed_ms"],
              bytes_read: updated.bytes_read,
              bytes_delta: payload["bytes_delta"],
              lines_read: updated.lines_read
            },
            %{job_id: updated.job_id, run_id: updated.run_id, status: updated.status}
          )

          GenServer.reply(from, {:ok, payload})
          updated

        [] ->
          state
      end

    {:noreply, %{next | waiters: remaining}}
  end

  def handle_info({:EXIT, pid, reason}, %{worker_pid: pid, status: :running} = state)
      when reason != :normal do
    now = System.monotonic_time(:millisecond)

    next = %{
      state
      | status: :failed,
        finished_ms: now,
        result: {:error, {:worker_exited, reason}},
        worker_pid: nil
    }

    :telemetry.execute(
      [:ab, :tools, :async_job, :exit],
      %{elapsed_ms: max(now - next.started_ms, 0), bytes_read: next.bytes_read},
      %{job_id: next.job_id, run_id: next.run_id, status: :failed, reason: reason}
    )

    next = reply_all_waiters(next)
    Process.send_after(self(), :ttl_expired, @default_idle_ttl_ms)
    {:noreply, %{next | waiters: []}}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{owner_ref: ref} = state) do
    state = cancel_worker(state)
    {:stop, :normal, state}
  end

  def handle_info(:ttl_expired, state) do
    {:stop, :normal, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, state) do
    _ = cancel_worker(state)
    :ok
  end

  defp cancel_worker(%{worker_pid: pid} = state) when is_pid(pid) do
    if Process.alive?(pid), do: Process.exit(pid, :kill)
    stop_session_tree(state.session_key)

    now = System.monotonic_time(:millisecond)

    next = %{
      state
      | status: :killed,
        finished_ms: now,
        worker_pid: nil
    }

    :telemetry.execute(
      [:ab, :tools, :async_job, :kill],
      %{elapsed_ms: max(now - next.started_ms, 0), bytes_read: next.bytes_read},
      %{job_id: next.job_id, run_id: next.run_id}
    )

    next = reply_all_waiters(next)
    %{next | waiters: []}
  end

  defp cancel_worker(state) do
    stop_session_tree(state.session_key)
    state
  end

  defp stop_session_tree(nil), do: :ok

  defp stop_session_tree(session_key) do
    if match?({:win32, _}, :os.type()) do
      PwshSession.stop(session_key)
    else
      UnixSession.stop(session_key)
    end
  rescue
    _ -> :ok
  end

  defp append_ring(state, chunk) do
    size = byte_size(chunk)
    new_lines = count_newlines(chunk)
    combined = state.ring_buf <> chunk
    combined_size = byte_size(combined)

    {ring_buf, ring_start_offset} =
      if combined_size > @max_ring_bytes do
        drop = combined_size - @max_ring_bytes
        {binary_part(combined, drop, @max_ring_bytes), state.ring_start_offset + drop}
      else
        {combined, state.ring_start_offset}
      end

    %{
      state
      | ring_buf: ring_buf,
        ring_start_offset: ring_start_offset,
        bytes_read: state.bytes_read + size,
        lines_read: state.lines_read + new_lines
    }
  end

  defp count_newlines(bin) do
    length(:binary.matches(bin, "\n"))
  end

  defp unread_slice(state) do
    rel = max(state.read_cursor - state.ring_start_offset, 0)
    buf_len = byte_size(state.ring_buf)

    if rel >= buf_len do
      ""
    else
      binary_part(state.ring_buf, rel, buf_len - rel)
    end
  end

  defp find_pattern_match("", _pattern), do: :nomatch

  defp find_pattern_match(text, %Regex{} = pattern) do
    case Regex.run(pattern, text) do
      [match | _] -> {:match, match}
      nil -> :nomatch
    end
  end

  defp wake_matching_waiters(%{waiters: []} = state), do: state

  defp wake_matching_waiters(state) do
    unread = unread_slice(state)

    {matched, remaining} =
      Enum.split_with(state.waiters, fn {_from, _ref, pat} ->
        not is_nil(pat) and match?({:match, _}, find_pattern_match(unread, pat))
      end)

    if matched == [] do
      state
    else
      Enum.reduce(matched, %{state | waiters: remaining}, fn {from, timer_ref, pat}, acc ->
        Process.cancel_timer(timer_ref)
        {:match, matched_text} = find_pattern_match(unread, pat)
        emit_match_telemetry(acc, matched_text)

        {payload, updated} =
          build_status_with_delta(acc, %{"matched" => true, "match" => matched_text})

        GenServer.reply(from, {:ok, payload})
        updated
      end)
    end
  end

  defp emit_match_telemetry(state, matched_text) do
    :telemetry.execute(
      [:ab, :tools, :async_job, :match],
      %{
        elapsed_ms: max(System.monotonic_time(:millisecond) - state.started_ms, 0),
        bytes_read: state.bytes_read
      },
      %{job_id: state.job_id, run_id: state.run_id, match_bytes: byte_size(matched_text)}
    )
  end

  defp reply_all_waiters(state) do
    Enum.reduce(state.waiters, state, fn {from, timer_ref, pat}, acc ->
      Process.cancel_timer(timer_ref)

      extra =
        if is_nil(pat) do
          %{}
        else
          case find_pattern_match(acc.ring_buf, pat) do
            {:match, matched_text} -> %{"matched" => true, "match" => matched_text}
            :nomatch -> %{"matched" => false}
          end
        end

      {payload, updated} = build_status_with_delta(acc, extra)
      GenServer.reply(from, {:ok, payload})
      updated
    end)
  end

  defp build_status_with_delta(state, extra) do
    elapsed_ms =
      max((state.finished_ms || System.monotonic_time(:millisecond)) - state.started_ms, 0)

    delta = unread_slice(state)
    bytes_delta = max(state.bytes_read - state.read_cursor, 0)

    base =
      %{
        "job_id" => state.job_id,
        "status" => Atom.to_string(state.status),
        "elapsed_ms" => elapsed_ms,
        "cwd" => state.cwd,
        "bytes_read" => state.bytes_read,
        "bytes_delta" => bytes_delta,
        "lines_read" => state.lines_read,
        "output_delta" => delta
      }
      |> Map.merge(extra)

    payload =
      case state.result do
        {:ok, %{} = res} ->
          Map.merge(base, %{
            "exit_code" => res["exit_code"],
            "output" => res["output"] || "",
            "truncated" => res["truncated"] || false
          })

        {:error, reason} ->
          Map.put(base, "error", inspect(reason, limit: 20, printable_limit: 512))

        nil ->
          base
      end

    {payload, %{state | read_cursor: state.bytes_read}}
  end
end
