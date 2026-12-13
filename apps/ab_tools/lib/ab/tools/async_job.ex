defmodule AB.Tools.AsyncJob do
  @moduledoc """
  Supervised background command execution and job control for `AB.Tools.Elish`
  (PR 7, BEAM async execution superpower).

  Each background job runs in its own supervised `GenServer` under
  `AB.Tools.SessionSupervisor`, registered in `AB.Tools.SessionRegistry` under
  `{:async_job, job_id}`, with bounded memory (`max_heap_size`), explicit
  deadlines, and an `owner_pid` monitor so agent crashes or session teardown
  immediately kill and reap the background process tree (W1, W2, W8).
  """

  use GenServer

  alias AB.Data.ID
  alias AB.Tools.{Context, Elish}

  @max_heap_words 8_000_000
  @default_idle_ttl_ms 300_000
  @max_waiters 8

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

    child_opts = [
      job_id: job_id,
      run_id: context.run_id,
      command: command,
      cwd: cwd,
      context: context,
      owner: Map.get(context.metadata, :agent_owner),
      elish_opts: opts
    ]

    case DynamicSupervisor.start_child(AB.Tools.SessionSupervisor, {__MODULE__, child_opts}) do
      {:ok, _pid} -> {:ok, job_id}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Returns current job status (`running`, `completed`, `failed`, or `killed`)."
  @spec status(String.t(), String.t() | nil) ::
          {:ok, map()} | {:error, :not_found | :unauthorized | :job_timeout}
  def status(job_id, run_id \\ nil) when is_binary(job_id) do
    call_job(job_id, {:status, run_id}, 5_000)
  end

  @doc "Waits up to `wait_ms` for `job_id` to finish and returns its current status/result."
  @spec await(String.t(), pos_integer(), String.t() | nil) ::
          {:ok, map()} | {:error, :not_found | :unauthorized | :job_timeout | :too_many_waiters}
  def await(job_id, wait_ms \\ 30_000, run_id \\ nil)
      when is_binary(job_id) and is_integer(wait_ms) and wait_ms > 0 do
    call_job(job_id, {:await, wait_ms, run_id}, wait_ms + 2_000)
  end

  @doc "Cancels and terminates `job_id` cleanly."
  @spec kill_job(String.t(), String.t() | nil) ::
          {:ok, map()} | {:error, :not_found | :unauthorized | :job_timeout}
  def kill_job(job_id, run_id \\ nil) when is_binary(job_id) do
    call_job(job_id, {:kill, run_id}, 5_000)
  end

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
    elish_opts = Keyword.get(opts, :elish_opts, [])

    Process.set_label({:ab_async_job, job_id})
    owner_ref = if is_pid(owner), do: Process.monitor(owner), else: nil

    parent = self()

    {:ok, worker_pid} =
      Task.start_link(fn ->
        result = Elish.run(command, cwd, context, elish_opts)
        send(parent, {:job_done, result})
      end)

    {:ok,
     %{
       job_id: job_id,
       run_id: run_id,
       cwd: cwd,
       status: :running,
       started_ms: System.monotonic_time(:millisecond),
       finished_ms: nil,
       result: nil,
       worker_pid: worker_pid,
       owner_ref: owner_ref,
       waiters: []
     }}
  end

  @impl GenServer
  def handle_call({:status, req_run_id}, _from, state) do
    if authorized_run?(state.run_id, req_run_id) do
      {:reply, {:ok, build_status(state)}, state}
    else
      {:reply, {:error, :unauthorized}, state}
    end
  end

  def handle_call({:await, wait_ms, req_run_id}, from, %{status: :running} = state) do
    cond do
      not authorized_run?(state.run_id, req_run_id) ->
        {:reply, {:error, :unauthorized}, state}

      length(state.waiters) >= @max_waiters ->
        {:reply, {:error, :too_many_waiters}, state}

      true ->
        ref = Process.send_after(self(), {:wait_timeout, from}, wait_ms)
        {:noreply, %{state | waiters: [{from, ref} | state.waiters]}}
    end
  end

  def handle_call({:await, _wait_ms, req_run_id}, _from, state) do
    if authorized_run?(state.run_id, req_run_id) do
      {:reply, {:ok, build_status(state)}, state}
    else
      {:reply, {:error, :unauthorized}, state}
    end
  end

  def handle_call({:kill, req_run_id}, _from, state) do
    if authorized_run?(state.run_id, req_run_id) do
      state = cancel_worker(state)
      payload = build_status(state)
      {:stop, :normal, {:ok, payload}, state}
    else
      {:reply, {:error, :unauthorized}, state}
    end
  end

  defp authorized_run?(_job_run_id, nil), do: true
  defp authorized_run?(nil, _req_run_id), do: true
  defp authorized_run?(same, same), do: true
  defp authorized_run?(_, _), do: false

  @impl GenServer
  def handle_info({:job_done, result}, %{status: :running} = state) do
    next_status =
      case result do
        {:ok, %{"exit_code" => 0}} -> :completed
        {:ok, %{"exit_code" => code}} when is_integer(code) -> :failed
        {:ok, _} -> :completed
        {:error, _} -> :failed
      end

    next = %{
      state
      | status: next_status,
        finished_ms: System.monotonic_time(:millisecond),
        result: result,
        worker_pid: nil
    }

    reply_waiters(next)
    Process.send_after(self(), :ttl_expired, @default_idle_ttl_ms)
    {:noreply, %{next | waiters: []}}
  end

  def handle_info({:wait_timeout, from}, state) do
    {matched, remaining} = Enum.split_with(state.waiters, fn {f, _ref} -> f == from end)

    if matched != [] do
      GenServer.reply(from, {:ok, build_status(state)})
    end

    {:noreply, %{state | waiters: remaining}}
  end

  def handle_info({:EXIT, pid, reason}, %{worker_pid: pid, status: :running} = state)
      when reason != :normal do
    next = %{
      state
      | status: :failed,
        finished_ms: System.monotonic_time(:millisecond),
        result: {:error, {:worker_exited, reason}},
        worker_pid: nil
    }

    reply_waiters(next)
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

    next = %{
      state
      | status: :killed,
        finished_ms: System.monotonic_time(:millisecond),
        worker_pid: nil
    }

    reply_waiters(next)
    %{next | waiters: []}
  end

  defp cancel_worker(state), do: state

  defp reply_waiters(state) do
    payload = {:ok, build_status(state)}

    Enum.each(state.waiters, fn {from, timer_ref} ->
      Process.cancel_timer(timer_ref)
      GenServer.reply(from, payload)
    end)
  end

  defp build_status(state) do
    elapsed_ms =
      max((state.finished_ms || System.monotonic_time(:millisecond)) - state.started_ms, 0)

    base = %{
      "job_id" => state.job_id,
      "status" => Atom.to_string(state.status),
      "elapsed_ms" => elapsed_ms,
      "cwd" => state.cwd
    }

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
  end
end
