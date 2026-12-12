defmodule AB.Process do
  @moduledoc """
  Supervised, pull-based OS process streams.

  Prepare a launch with `AB.Platform.Executable`. The process that starts the
  job owns its input and output and must stay alive for the job to continue.
  Standard output and standard error share one stream. A nonzero exit status
  is an exit event.

  ## Telemetry

  Events use the prefix `[:ab, :process]`.

  * `:start`, `:register`, `:receipt` and `:cleanup_pending` measure `:count` and
    include `:job_id`. Registration also includes the `:worker` PID.
  * `:stop` measures duration in native units, output bytes and mailbox
    length. Metadata includes `:job_id`, `:outcome` and `:status` or `:reason`.
  * `:guardian` measures `:count` and `:retry_ms`. Metadata includes `:outcome`
    and the `:guardian` PID.
  """

  alias AB.Platform.Executable.Launch
  alias AB.Platform.Path, as: PlatformPath
  alias AB.Process.{Admissions, Guardian, Transport}

  @opaque job :: pid()
  @type format :: :lines | :json_lines | :bytes
  @type env_mode :: :inherit | :clean
  @type event ::
          {:line, binary()} | {:json, term()} | {:data, binary()} | {:exit, non_neg_integer()}
  @type options :: [
          timeout: pos_integer(),
          max_output_bytes: pos_integer(),
          max_line_bytes: pos_integer(),
          format: format(),
          stdin: :open | :close,
          cwd: String.t() | nil,
          env_mode: env_mode()
        ]

  @defaults [
    timeout: 30_000,
    max_output_bytes: 8 * 1024 * 1024,
    max_line_bytes: 256 * 1024,
    format: :lines,
    stdin: :close,
    cwd: nil,
    env_mode: :inherit
  ]
  @stdin_limit 1024 * 1024
  @admission_timeout 5_000

  @doc """
  Starts a job asynchronously. Read the stream for launch failures and the
  exit status. Returns `{:error, :overloaded}` when all child slots are in use,
  or `{:error, :admission_timeout}` if child admission exceeds its deadline.

  The default deadline is 30 seconds. Output is capped at 8 MiB and each
  line at 256 KiB by default. Override those bounds up to one hour, 64 MiB
  and 1 MiB respectively. Launch stdin is sent verbatim before incremental
  writes. Set `stdin: :open` to keep the input open after the initial bytes.
  Set `cwd` to an existing absolute directory path to choose the target's
  working directory, or `{:error, :invalid_cwd}` is returned before launch.
  Set `env_mode: :clean` to start the target with only the minimal platform
  allow-list plus explicit launch overrides (default `:inherit`).
  """
  @spec start(Launch.t(), options()) :: {:ok, job()} | {:error, atom()}
  def start(launch, opts \\ []) do
    with {:ok, options} <- options(opts),
         {:ok, spec} <- Transport.encode(launch, @stdin_limit, options),
         {:ok, session} <- Guardian.session() do
      admit(self(), session, spec, Map.put(options, :launch, launch))
    end
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  defp admit(caller, session, spec, options) do
    admission_timeout = min(options.timeout, @admission_timeout)
    deadline = System.monotonic_time(:millisecond) + admission_timeout
    token = make_ref()

    case Admissions.start_admission(
           caller,
           token,
           session,
           deadline,
           admission_timeout,
           Admissions,
           cwd: options.cwd
         ) do
      {:ok, pid} ->
        starter_ref = Process.monitor(pid)
        await_admission(pid, starter_ref, token, spec, options, deadline)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp await_admission(pid, starter_ref, token, spec, options, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^token, result} ->
        Process.demonitor(starter_ref, [:flush])
        complete_admission(result, token, spec, options, deadline)

      {:DOWN, ^starter_ref, :process, ^pid, _reason} ->
        receive do
          {^token, result} ->
            complete_admission(result, token, spec, options, deadline)
        after
          0 ->
            if System.monotonic_time(:millisecond) >= deadline or Admissions.cancelled?(token) do
              {:error, :admission_timeout}
            else
              {:error, :unavailable}
            end
        end
    after
      remaining ->
        Process.demonitor(starter_ref, [:flush])
        Admissions.cancel(token)

        receive do
          {^token, {:ok, job}} ->
            send(job, {:abort_admission, token})
            {:error, :admission_timeout}

          {^token, _other} ->
            {:error, :admission_timeout}
        after
          0 -> {:error, :admission_timeout}
        end
    end
  end

  defp complete_admission({:ok, job}, token, spec, options, deadline) do
    now = System.monotonic_time(:millisecond)

    if now > deadline do
      Admissions.cancel(token)
      send(job, {:abort_admission, token})
      {:error, :admission_timeout}
    else
      handshake(job, token, spec, options, deadline, max(deadline - now, 0))
    end
  end

  defp complete_admission({:error, :max_children}, _token, _spec, _options, _deadline),
    do: {:error, :overloaded}

  defp complete_admission({:error, :guardian_unavailable}, _token, _spec, _options, _deadline),
    do: {:error, :guardian_unavailable}

  defp complete_admission({:error, :invalid_cwd}, _token, _spec, _options, _deadline),
    do: {:error, :invalid_cwd}

  defp complete_admission({:error, _reason}, _token, _spec, _options, _deadline),
    do: {:error, :unavailable}

  defp complete_admission(:ignore, _token, _spec, _options, _deadline),
    do: {:error, :unavailable}

  defp handshake(job, token, spec, options, deadline, remaining) do
    case :gen_statem.call(job, {:ack_admission, token, spec, options}, remaining + 500) do
      :ok -> {:ok, job}
      {:error, reason} -> {:error, reason}
    end
  catch
    :exit, {:timeout, _} ->
      Admissions.cancel(token)
      send(job, {:abort_admission, token})
      {:error, :admission_timeout}

    :exit, _reason ->
      if System.monotonic_time(:millisecond) >= deadline do
        {:error, :admission_timeout}
      else
        {:error, :unavailable}
      end
  end

  @doc """
  Pulls one output event. A receive timeout leaves the job running. Other
  stream errors and the exit event are terminal. Lines accept LF or CRLF
  and include a final unterminated line. Some Windows programs prefix
  stdout with a UTF-8 byte-order mark. Line and JSON Lines modes remove
  one such mark at the beginning of the merged output stream. Byte mode
  preserves every byte. JSON decoding uses Elixir's JSON module and
  reports malformed records as `:invalid_json`.
  """
  @spec next(job(), non_neg_integer()) :: {:ok, event()} | {:error, atom()}
  def next(job, timeout \\ 5_000)

  def next(job, timeout) when is_integer(timeout) and timeout in 0..60_000,
    do: call(job, {:next, timeout}, timeout + 1_000)

  def next(_job, _timeout), do: {:error, :invalid_timeout}

  @doc """
  Writes up to 1 MiB of binary stdin verbatim. For nonempty data, `:ok` means
  the helper confirmed that the target's stdin pipe accepted all bytes. The
  target may still have bytes to read. Sending and confirming share a 2-second
  deadline. An error can leave bytes written. If the pipe has closed, the
  write returns `{:error, :stdin_closed}` and the output stream stays open.
  An empty write on an open input stream is a no-op.

  `:stdin_busy` means another input operation is in progress. `:overloaded`
  means no I/O task slot was available.
  """
  @spec write(job(), binary()) :: :ok | {:error, atom()}
  def write(job, data) when is_binary(data) and byte_size(data) <= @stdin_limit,
    do: call(job, {:input, data}, 4_000)

  def write(_job, _data), do: {:error, :invalid_stdin}

  @doc "Closes the input half of the stream so the child can observe EOF."
  @spec close_stdin(job()) :: :ok | {:error, atom()}
  def close_stdin(job), do: call(job, {:input, :close}, 4_000)

  @doc "Requests tree cleanup. Read the terminal event to observe cancellation."
  @spec cancel(job()) :: :ok | {:error, atom()}
  def cancel(job), do: call(job, :cancel, 2_000)

  defp call(job, request, timeout) when is_pid(job) do
    :gen_statem.call(job, request, timeout)
  catch
    :exit, {:timeout, _} -> {:error, :call_timeout}
    :exit, _reason -> {:error, :closed}
  end

  defp call(_job, _request, _timeout), do: {:error, :invalid_job}

  defp options(opts) do
    with true <- Keyword.keyword?(opts),
         {:ok, opts} <- Keyword.validate(opts, @defaults),
         options = Map.new(opts),
         true <- options.timeout in 1..3_600_000,
         true <- options.max_output_bytes in 1..(64 * 1024 * 1024),
         true <- options.max_line_bytes in 1..(1024 * 1024),
         true <- options.format in [:lines, :json_lines, :bytes],
         true <- options.stdin in [:open, :close],
         true <- options.env_mode in [:inherit, :clean],
         {:ok, cwd} <- validate_cwd(options.cwd) do
      {:ok, %{options | cwd: cwd}}
    else
      {:error, :invalid_cwd} -> {:error, :invalid_cwd}
      _ -> {:error, :invalid_options}
    end
  end

  defp validate_cwd(nil), do: {:ok, nil}

  defp validate_cwd(cwd) when is_binary(cwd) do
    with :absolute <- Path.type(cwd),
         false <- ".." in Path.split(cwd),
         {:ok, normalized} <- PlatformPath.normalize(cwd) do
      {:ok, host_cwd(normalized)}
    else
      _ -> {:error, :invalid_cwd}
    end
  end

  defp validate_cwd(_cwd), do: {:error, :invalid_cwd}

  defp host_cwd(path) do
    if AB.Platform.os_family() == :windows do
      String.replace(path, "/", "\\")
    else
      path
    end
  end
end
