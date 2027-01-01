defmodule AB.Tools.StallWatchdog do
  @moduledoc """
  BEAM-supervised output-liveness and CPU-activity stall watchdog (#172).

  Watches a running command and interrupts dead/blocked stalls (zero output and
  ~0% CPU for the configured grace window, or a child blocked on tty/stdin read)
  while never falsely killing CPU-active silent workloads such as C++ compiles,
  `make`, or model training.

  Emits `[:ab, :tools, :exec, :stall_detected]` telemetry before notifying the
  owner process with `{:stall_detected, ref, info}`.
  """

  use GenServer

  @max_heap_words 2_000_000
  @default_grace_ms 120_000
  @min_poll_ms 50
  @max_poll_ms 2_000
  @max_snippet_bytes 512
  @max_tree_depth 16
  @max_tree_pids 256

  @type probe_status :: :active | :idle | :blocked_on_input | :unknown
  @type probe_result :: probe_status() | {probe_status(), term()}
  @type probe_fun :: (pos_integer() | nil, term() -> probe_result())

  @type stall_info :: %{
          elapsed_ms: non_neg_integer(),
          idle_ms: non_neg_integer(),
          bytes_read: non_neg_integer(),
          last_output: String.t(),
          reason: :no_output_no_cpu | :blocked_on_input,
          hint: String.t()
        }

  @doc "Child spec for `DynamicSupervisor`."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      restart: :temporary,
      shutdown: 1_000
    }
  end

  @doc "Starts a supervised stall watchdog process."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts,
      spawn_opt: [max_heap_size: %{size: @max_heap_words, kill: true, error_logger: false}]
    )
  end

  @doc """
  Starts a watchdog under `AB.Tools.SessionSupervisor` (if running) or linked to
  the caller. Returns `{:ok, pid, ref}`.

  Options:
    * `:owner` - pid to notify with `{:stall_detected, ref, info}` (default `self()`)
    * `:os_pid` - OS PID of the monitored child or session (optional)
    * `:grace_ms` - idle/no-output grace window in ms (default `15_000`)
    * `:poll_interval_ms` - check interval in ms (defaults to `clamp(grace_ms / 4, 50, 2000)`)
    * `:probe` - 2-arity `(os_pid, prev_sample) -> probe_result()` (defaults to OS probe)
    * `:command` - optional command label for diagnostics/telemetry
  """
  @spec start(keyword()) :: {:ok, pid(), reference()} | {:error, term()}
  def start(opts \\ []) when is_list(opts) do
    ref = make_ref()
    owner = Keyword.get(opts, :owner, self())
    full_opts = opts |> Keyword.put(:owner, owner) |> Keyword.put(:ref, ref)

    res =
      if Process.whereis(AB.Tools.SessionSupervisor) != nil do
        DynamicSupervisor.start_child(AB.Tools.SessionSupervisor, {__MODULE__, full_opts})
      else
        start_link(full_opts)
      end

    case res do
      {:ok, pid} -> {:ok, pid, ref}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Records stdout/stderr output progress, resetting the stall grace window."
  @spec report_output(pid() | nil, binary()) :: :ok
  def report_output(nil, _chunk), do: :ok

  def report_output(pid, chunk) when is_pid(pid) and is_binary(chunk) do
    if byte_size(chunk) > 0 do
      GenServer.cast(pid, {:output, byte_size(chunk), tail_snippet(chunk)})
    end

    :ok
  end

  @doc "Updates the OS PID being monitored (e.g. once resolved after spawn)."
  @spec set_os_pid(pid() | nil, pos_integer() | nil) :: :ok
  def set_os_pid(nil, _os_pid), do: :ok

  def set_os_pid(pid, os_pid) when is_pid(pid) do
    GenServer.cast(pid, {:set_os_pid, os_pid})
    :ok
  end

  @doc "Stops the watchdog cleanly."
  @spec stop(pid() | nil) :: :ok
  def stop(nil), do: :ok

  def stop(pid) when is_pid(pid) do
    if Process.alive?(pid) do
      GenServer.stop(pid, :normal, 1_000)
    end

    :ok
  catch
    :exit, _ -> :ok
  end

  @doc """
  Default cross-OS process activity probe.

  On Linux, reads `/proc/<pid>/stat` (and descendants matching `ppid`/`pgrp`)
  directly via `File.read/1` with zero OS process spawns, returning `:active`
  whenever cumulative CPU ticks advance, `:blocked_on_input` if `wchan` is
  blocked on tty read, or `:idle` when ticks do not advance.

  On macOS and Windows, returns `:unknown` unless a platform probe is supplied,
  falling back to pure output-liveness grace checks only when explicitly
  configured.
  """
  @spec default_probe(pos_integer() | nil, term()) :: {probe_status(), term()}
  def default_probe(nil, prev), do: {:unknown, prev}

  def default_probe(os_pid, prev) when is_integer(os_pid) and os_pid > 0 do
    case :os.type() do
      {:unix, :linux} -> linux_proc_probe(os_pid, prev)
      _ -> {:unknown, prev}
    end
  end

  # --- GenServer callbacks ---

  @impl GenServer
  def init(opts) do
    owner = Keyword.fetch!(opts, :owner)
    ref = Keyword.fetch!(opts, :ref)
    grace_ms = max(Keyword.get(opts, :grace_ms, @default_grace_ms), 50)

    default_poll =
      grace_ms
      |> div(4)
      |> max(@min_poll_ms)
      |> min(@max_poll_ms)

    poll_ms = max(Keyword.get(opts, :poll_interval_ms, default_poll), 20)
    probe = Keyword.get(opts, :probe, &__MODULE__.default_probe/2)
    os_pid = Keyword.get(opts, :os_pid)
    command = Keyword.get(opts, :command)

    Process.set_label({:ab_stall_watchdog, ref})
    owner_mon = Process.monitor(owner)
    now = System.monotonic_time(:millisecond)

    state = %{
      owner: owner,
      owner_mon: owner_mon,
      ref: ref,
      os_pid: os_pid,
      command: command,
      grace_ms: grace_ms,
      poll_ms: poll_ms,
      probe: probe,
      probe_sample: nil,
      started_ms: now,
      last_activity_ms: now,
      bytes_read: 0,
      last_output: "",
      triggered?: false
    }

    schedule_tick(poll_ms)
    {:ok, state}
  end

  @impl GenServer
  def handle_cast({:output, byte_count, snippet}, state) do
    now = System.monotonic_time(:millisecond)
    merged = tail_snippet(state.last_output <> snippet)

    {:noreply,
     %{
       state
       | last_activity_ms: now,
         bytes_read: state.bytes_read + byte_count,
         last_output: merged
     }}
  end

  def handle_cast({:set_os_pid, os_pid}, state) do
    {:noreply, %{state | os_pid: os_pid, probe_sample: nil}}
  end

  @impl GenServer
  def handle_info(:tick, %{triggered?: true} = state) do
    {:stop, :normal, state}
  end

  def handle_info(:tick, state) do
    now = System.monotonic_time(:millisecond)
    idle_ms = max(now - state.last_activity_ms, 0)
    {status, next_sample} = run_probe(state.probe, state.os_pid, state.probe_sample)

    cond do
      status == :blocked_on_input ->
        trigger_stall(%{state | probe_sample: next_sample}, now, idle_ms, :blocked_on_input)

      status == :active ->
        # Active silent workload (CPU or I/O advancing): reset grace window.
        schedule_tick(state.poll_ms)
        {:noreply, %{state | last_activity_ms: now, probe_sample: next_sample}}

      status == :idle and idle_ms >= state.grace_ms ->
        trigger_stall(%{state | probe_sample: next_sample}, now, idle_ms, :no_output_no_cpu)

      true ->
        # :unknown (first sample or unreadable /proc) or still within grace window: never false-kill.
        schedule_tick(state.poll_ms)
        {:noreply, %{state | probe_sample: next_sample}}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{owner_mon: ref} = state) do
    {:stop, :normal, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp trigger_stall(state, now, idle_ms, reason) do
    elapsed_ms = max(now - state.started_ms, 0)

    hint =
      case reason do
        :blocked_on_input ->
          "Command appears blocked waiting for interactive stdin/TTY input. " <>
            "Pass non-interactive flags (e.g., -y, --batch, DEBIAN_FRONTEND=noninteractive) or redirect </dev/null."

        :no_output_no_cpu ->
          "Command produced no output and showed no CPU activity for #{idle_ms}ms. " <>
            "It may be hung on an interactive prompt, pager, or network/lock wait; " <>
            "use non-interactive flags or run long-lived jobs asynchronously."
      end

    info = %{
      elapsed_ms: elapsed_ms,
      idle_ms: idle_ms,
      bytes_read: state.bytes_read,
      last_output: state.last_output,
      reason: reason,
      hint: hint
    }

    :telemetry.execute(
      [:ab, :tools, :exec, :stall_detected],
      %{elapsed_ms: elapsed_ms, idle_ms: idle_ms, bytes_read: state.bytes_read},
      %{os_pid: state.os_pid, reason: reason, command: state.command}
    )

    send(state.owner, {:stall_detected, state.ref, info})
    {:stop, :normal, %{state | triggered?: true}}
  end

  defp run_probe(probe, os_pid, prev) when is_function(probe, 2) do
    case probe.(os_pid, prev) do
      {status, next} when status in [:active, :idle, :blocked_on_input, :unknown] ->
        {status, next}

      status when status in [:active, :idle, :blocked_on_input, :unknown] ->
        {status, prev}

      _ ->
        {:unknown, prev}
    end
  rescue
    _ -> {:unknown, prev}
  end

  defp schedule_tick(poll_ms) do
    Process.send_after(self(), :tick, poll_ms)
  end

  defp tail_snippet(bin) when byte_size(bin) <= @max_snippet_bytes, do: bin

  defp tail_snippet(bin) do
    binary_part(bin, byte_size(bin) - @max_snippet_bytes, @max_snippet_bytes)
  end

  # --- Pure-Elixir Linux /proc 3-signal probe (zero OS spawns) ---

  defp linux_proc_probe(root_pid, prev_sample) do
    pids = collect_linux_descendants(root_pid)

    if Enum.any?(pids, &linux_tty_blocked?/1) do
      {:blocked_on_input, prev_sample}
    else
      {cpu_ticks, io_bytes, readable_count} =
        Enum.reduce(pids, {0, 0, 0}, fn pid, {cpu_acc, io_acc, ok_acc} ->
          cpu = read_linux_cpu_ticks(pid)
          io = read_linux_io_bytes(pid)

          case {cpu, io} do
            {{:ok, c}, {:ok, i}} -> {cpu_acc + c, io_acc + i, ok_acc + 1}
            {{:ok, c}, :error} -> {cpu_acc + c, io_acc, ok_acc + 1}
            {:error, {:ok, i}} -> {cpu_acc, io_acc + i, ok_acc + 1}
            {:error, :error} -> {cpu_acc, io_acc, ok_acc}
          end
        end)

      sample = %{cpu: cpu_ticks, io: io_bytes}

      cond do
        readable_count == 0 ->
          {:unknown, prev_sample}

        is_nil(prev_sample) ->
          {:unknown, sample}

        sample.cpu > prev_sample.cpu or sample.io > prev_sample.io ->
          {:active, sample}

        true ->
          {:idle, sample}
      end
    end
  end

  defp collect_linux_descendants(root_pid) do
    do_collect_descendants([{root_pid, 0}], MapSet.new([root_pid]))
    |> MapSet.to_list()
  end

  defp do_collect_descendants([], visited), do: visited

  defp do_collect_descendants([{pid, level} | rest], visited) do
    if level >= @max_tree_depth or MapSet.size(visited) >= @max_tree_pids do
      do_collect_descendants(rest, visited)
    else
      children =
        pid
        |> read_linux_children()
        |> Enum.reject(&MapSet.member?(visited, &1))
        |> Enum.take(max(@max_tree_pids - MapSet.size(visited), 0))

      next_visited = Enum.reduce(children, visited, &MapSet.put(&2, &1))
      next_queue = rest ++ Enum.map(children, &{&1, level + 1})
      do_collect_descendants(next_queue, next_visited)
    end
  end

  defp read_linux_children(pid) do
    task_dir = "/proc/#{pid}/task"

    case File.ls(task_dir) do
      {:ok, tids} ->
        Enum.flat_map(tids, fn tid ->
          case File.read("#{task_dir}/#{tid}/children") do
            {:ok, content} ->
              content
              |> String.split(~r/\s+/, trim: true)
              |> Enum.flat_map(fn s ->
                case Integer.parse(s) do
                  {n, ""} -> [n]
                  _ -> []
                end
              end)

            _ ->
              []
          end
        end)

      _ ->
        []
    end
  end

  defp read_linux_cpu_ticks(pid) do
    case File.read("/proc/#{pid}/stat") do
      {:ok, content} ->
        # Comm field is wrapped in parentheses and may contain spaces; split after last ')'.
        case :binary.matches(content, ")") do
          [] ->
            :error

          matches ->
            {pos, 1} = List.last(matches)
            rest = binary_part(content, pos + 1, byte_size(content) - pos - 1)
            fields = String.split(rest, " ", trim: true)

            # After ')', index 0 is state (field 3):
            # 11=utime (f14), 12=stime (f15), 13=cutime (f16), 14=cstime (f17).
            utime = parse_field_int(Enum.at(fields, 11))
            stime = parse_field_int(Enum.at(fields, 12))
            cutime = parse_field_int(Enum.at(fields, 13))
            cstime = parse_field_int(Enum.at(fields, 14))
            {:ok, utime + stime + cutime + cstime}
        end

      _ ->
        :error
    end
  end

  defp read_linux_io_bytes(pid) do
    case File.read("/proc/#{pid}/io") do
      {:ok, content} ->
        {rchar, wchar} =
          content
          |> String.split("\n", trim: true)
          |> Enum.reduce({0, 0}, fn line, {r, w} ->
            case String.split(line, ":", parts: 2) do
              ["rchar", val] -> {r + parse_field_int(String.trim(val)), w}
              ["wchar", val] -> {r, w + parse_field_int(String.trim(val))}
              _ -> {r, w}
            end
          end)

        {:ok, rchar + wchar}

      _ ->
        :error
    end
  end

  defp linux_tty_blocked?(pid) do
    case File.read("/proc/#{pid}/wchan") do
      {:ok, wchan} ->
        trimmed = String.trim(wchan)
        trimmed in ["n_tty_read", "tty_read"]

      _ ->
        false
    end
  end

  defp parse_field_int(nil), do: 0

  defp parse_field_int(str) do
    case Integer.parse(str) do
      {n, ""} -> n
      _ -> 0
    end
  end
end
