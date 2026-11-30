defmodule AB.Harness.Runner do
  @moduledoc false
  @behaviour :gen_statem

  alias AB.Harness.{Brief, Result}
  alias AB.Observe.Telemetry

  @heap_limit 2_000_000
  @worker_heap_limit 4_000_000

  @type phase :: :running | {:cancelling, :cancelled | :timeout}

  defstruct [
    :plugin,
    :plugin_id,
    :brief,
    :opts,
    :task,
    :cancel_fun,
    :started_at,
    :notify,
    waiters: []
  ]

  def child_spec(args) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [args]},
      restart: :temporary,
      shutdown: 5_000,
      type: :worker
    }
  end

  @spec via(String.t()) :: {:via, Registry, {AB.Harness.Registry, String.t()}}
  def via(run_id), do: {:via, Registry, {AB.Harness.Registry, run_id}}

  @spec start_link({module(), Brief.t(), keyword()}) :: {:ok, pid()} | {:error, term()}
  def start_link({_plugin, %Brief{id: id}, _opts} = args) do
    :gen_statem.start_link(
      via(id),
      __MODULE__,
      args,
      spawn_opt: [
        max_heap_size: %{size: @heap_limit, kill: true, error_logger: false},
        message_queue_data: :off_heap
      ]
    )
  end

  @impl true
  def callback_mode, do: :handle_event_function

  @impl true
  def init({plugin, %Brief{} = brief, opts}) do
    plugin_id = plugin.id()
    Process.set_label({:ab_harness, plugin_id, brief.id})
    Process.flag(:trap_exit, true)
    Logger.metadata(rung: 11, run_id: brief.id, plugin: plugin_id)

    started = System.monotonic_time()

    Telemetry.execute(
      [:ab, :harness, :run, :start],
      %{system_time: System.system_time()},
      %{plugin: plugin_id, run_id: brief.id, mode: brief.mode}
    )

    task = spawn_worker(self(), plugin, plugin_id, brief, opts)

    data = %__MODULE__{
      plugin: plugin,
      plugin_id: plugin_id,
      brief: brief,
      opts: opts,
      task: task,
      started_at: started,
      notify: Keyword.get(opts, :notify)
    }

    {:ok, :running, data, {:state_timeout, brief.timeout_ms, :deadline}}
  end

  @impl true
  def handle_event({:call, from}, :status, :running, data) do
    {:keep_state_and_data,
     {:reply, from, {:ok, %{status: :running, plugin: data.plugin_id, run_id: data.brief.id}}}}
  end

  def handle_event({:call, from}, :status, {:cancelling, _reason}, data) do
    {:keep_state_and_data,
     {:reply, from, {:ok, %{status: :cancelling, plugin: data.plugin_id, run_id: data.brief.id}}}}
  end

  def handle_event({:call, from}, :await, _phase, data) do
    {:keep_state, %{data | waiters: [from | data.waiters]}}
  end

  def handle_event({:call, from}, :cancel, :running, data) do
    invoke_cancel(data.cancel_fun)
    kill_worker(data.task)
    {:next_state, {:cancelling, :cancelled}, %{data | cancel_fun: nil}, {:reply, from, :ok}}
  end

  def handle_event({:call, from}, :cancel, {:cancelling, _}, _data) do
    {:keep_state_and_data, {:reply, from, :ok}}
  end

  def handle_event(:state_timeout, :deadline, :running, data) do
    invoke_cancel(data.cancel_fun)
    kill_worker(data.task)
    {:next_state, {:cancelling, :timeout}, %{data | cancel_fun: nil}}
  end

  def handle_event(:info, {:ab_harness_register_cancel, fun}, :running, data)
      when is_function(fun, 0) do
    {:keep_state, %{data | cancel_fun: fun}}
  end

  def handle_event(:info, {:ab_harness_register_cancel, fun}, {:cancelling, _}, _data)
      when is_function(fun, 0) do
    invoke_cancel(fun)
    :keep_state_and_data
  end

  def handle_event(:info, {ref, outcome}, :running, %{task: %Task{ref: ref}} = data) do
    Process.demonitor(ref, [:flush])
    finish(%{data | task: nil}, normalize_outcome(outcome, data))
  end

  def handle_event(
        :info,
        {ref, _outcome},
        {:cancelling, reason},
        %{task: %Task{ref: ref}} = data
      ) do
    Process.demonitor(ref, [:flush])
    finish(%{data | task: nil}, terminal_for_stop(reason, data))
  end

  def handle_event(
        :info,
        {:DOWN, ref, :process, _pid, _exit_reason},
        {:cancelling, reason},
        %{task: %Task{ref: ref}} = data
      ) do
    finish(%{data | task: nil}, terminal_for_stop(reason, data))
  end

  def handle_event(
        :info,
        {:DOWN, ref, :process, _pid, exit_reason},
        :running,
        %{task: %Task{ref: ref}} = data
      ) do
    {:ok, result} =
      Result.build(%{
        plugin: data.plugin_id,
        status: :unknown,
        run_id: data.brief.id,
        issue_id: data.brief.issue_id,
        summary: "plugin worker terminated unexpectedly",
        error: %{
          "code" => "plugin_crashed",
          "message" => "plugin worker exited: #{sanitize_exit(exit_reason)}",
          "retryable" => false
        }
      })

    finish(%{data | task: nil}, {:ok, result})
  end

  def handle_event(:info, {:EXIT, _pid, _reason}, _phase, _data), do: :keep_state_and_data
  def handle_event(:info, _msg, _phase, _data), do: :keep_state_and_data

  @impl true
  def terminate(_reason, _phase, data) do
    invoke_cancel(data.cancel_fun)
    kill_worker(data.task)
    :ok
  end

  @impl true
  def format_status(status) do
    Map.merge(status, %{data: :redacted, log: []})
  end

  defp spawn_worker(runner_pid, plugin, plugin_id, brief, opts) do
    worker_opts = Keyword.put(opts, :runner_pid, runner_pid)

    Task.Supervisor.async_nolink(AB.Harness.Tasks, fn ->
      Process.set_label({:ab_harness_worker, plugin_id, brief.id})
      Process.flag(:max_heap_size, %{size: @worker_heap_limit, kill: true, error_logger: false})
      Logger.metadata(rung: 11, run_id: brief.id, plugin: plugin_id)
      plugin.execute(brief, worker_opts)
    end)
  end

  defp invoke_cancel(fun) when is_function(fun, 0) do
    fun.()
    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp invoke_cancel(_), do: :ok

  defp kill_worker(%Task{pid: pid}) when is_pid(pid) do
    Process.exit(pid, :kill)
    :ok
  end

  defp kill_worker(_), do: :ok

  defp normalize_outcome({:ok, %Result{} = result}, _data), do: {:ok, result}

  defp normalize_outcome({:error, reason}, data) do
    Result.build(%{
      plugin: data.plugin_id,
      status: :failed,
      run_id: data.brief.id,
      issue_id: data.brief.issue_id,
      summary: "plugin execution failed",
      error: reason
    })
  end

  defp normalize_outcome(other, data) do
    Result.build(%{
      plugin: data.plugin_id,
      status: :unknown,
      run_id: data.brief.id,
      issue_id: data.brief.issue_id,
      summary: "plugin returned unexpected outcome",
      error: %{
        "code" => "invalid_plugin_return",
        "message" =>
          "unexpected plugin return: #{inspect(other, limit: 5, printable_limit: 100)}",
        "retryable" => false
      }
    })
  end

  defp terminal_for_stop(:cancelled, data) do
    Result.build(%{
      plugin: data.plugin_id,
      status: :cancelled,
      run_id: data.brief.id,
      issue_id: data.brief.issue_id,
      summary: "run cancelled",
      error: %{
        "code" => "cancelled",
        "message" => "harness run was cancelled",
        "retryable" => false
      }
    })
  end

  defp terminal_for_stop(:timeout, data) do
    Result.build(%{
      plugin: data.plugin_id,
      status: :unknown,
      run_id: data.brief.id,
      issue_id: data.brief.issue_id,
      summary: "run timed out",
      error: %{
        "code" => "timeout",
        "message" => "harness run exceeded deadline",
        "retryable" => false
      }
    })
  end

  defp finish(data, outcome) do
    status =
      case outcome do
        {:ok, %Result{status: s}} -> s
        {:error, _} -> :error
      end

    Telemetry.execute(
      [:ab, :harness, :run, :stop],
      %{duration: max(System.monotonic_time() - data.started_at, 0)},
      %{plugin: data.plugin_id, run_id: data.brief.id, status: status}
    )

    if is_pid(data.notify) do
      send(data.notify, {:ab_harness_result, data.brief.id, outcome})
    end

    replies = Enum.map(data.waiters, &{:reply, &1, outcome})
    {:stop_and_reply, :normal, replies, %{data | waiters: []}}
  end

  defp sanitize_exit({reason, _}) when is_atom(reason), do: Atom.to_string(reason)
  defp sanitize_exit(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp sanitize_exit(_), do: "exit"
end
