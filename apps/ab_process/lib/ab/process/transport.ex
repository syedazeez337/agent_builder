defmodule AB.Process.Transport do
  @moduledoc false

  alias AB.Platform.{Executable, Files, Retry}
  alias AB.Platform.Executable.Launch
  alias AB.Platform.Path, as: PlatformPath
  alias AB.Process.Launcher

  @setup_timeout 12_000
  @spec_limit 256 * 1024
  @identity_limit 8192
  @send_timeout 2_000

  def id, do: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

  def lease_path(session_dir, id) when is_binary(session_dir) and is_binary(id) do
    if byte_size(id) >= 2 and Regex.match?(~r/\A[0-9a-f]{2}/, id) do
      Path.join([session_dir, binary_part(id, 0, 2), "r-" <> id])
    else
      Path.join(session_dir, "r-" <> id)
    end
  end

  def encode(%Launch{executable: executable, args: args, env: env, stdin: input}, stdin_limit)
      when length(args) <= 4096 and length(env) <= 4096 and is_binary(input) and
             byte_size(input) <= stdin_limit do
    with true <- text?(executable) and Path.type(executable) == :absolute,
         true <- Enum.all?(args, &text?/1),
         true <- Enum.all?(env, &env_entry?/1) do
      fields =
        [executable, Integer.to_string(length(args)) | args] ++
          [Integer.to_string(length(env)) | Enum.map(env, fn {key, val} -> key <> "=" <> val end)]

      wire = Enum.intersperse(fields, <<0>>) ++ [<<0>>]

      if IO.iodata_length(wire) <= @spec_limit,
        do: {:ok, {wire, input}},
        else: {:error, :invalid_launch}
    else
      _ -> {:error, :invalid_launch}
    end
  end

  def encode(_launch, _limit), do: {:error, :invalid_launch}

  defp text?(value),
    do: is_binary(value) and String.valid?(value) and :binary.match(value, <<0>>) == :nomatch

  defp env_entry?({key, value}) do
    text?(key) and text?(value) and Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, key)
  end

  defp env_entry?(_entry), do: false

  def listen do
    :gen_tcp.listen(0,
      ip: {127, 0, 0, 1},
      mode: :binary,
      packet: :line,
      packet_size: @identity_limit,
      active: false,
      buffer: 8192,
      recbuf: 8192,
      sndbuf: 8192,
      send_timeout: @send_timeout,
      nodelay: true
    )
  end

  def state_dir(configured, temp, home) do
    case configured do
      dir when is_binary(dir) and dir != "" ->
        PlatformPath.normalize(dir)

      empty when empty in [nil, ""] and is_binary(temp) ->
        id =
          :crypto.hash(:sha256, home || "") |> Base.encode16(case: :lower) |> binary_part(0, 16)

        PlatformPath.normalize(Path.join(temp, "agent-builder-process-" <> id))

      _ ->
        {:error, :invalid_state_dir}
    end
  end

  def helper_config do
    script_dir = :ab_process |> :code.priv_dir() |> List.to_string()

    case AB.Platform.os_family() do
      :windows ->
        system = System.get_env("SystemRoot", "C:\\Windows")
        exe = Path.join(system, "System32/WindowsPowerShell/v1.0/powershell.exe")
        script = Path.join(script_dir, "process.ps1")

        args = [
          "-NoLogo",
          "-NoProfile",
          "-NonInteractive",
          "-ExecutionPolicy",
          "Bypass",
          "-File",
          script
        ]

        resolve_helper(exe, args, [])

      _ ->
        args = ["--noprofile", "--norc", Path.join(script_dir, "process.sh")]
        env = [{"BASH_ENV", false}, {"ENV", false}, {"SHELLOPTS", false}]

        case resolve_helper("/bin/bash", args, env) do
          {:ok, _} = helper -> helper
          {:error, _} -> resolve_helper("bash", args, env)
        end
    end
  end

  defp resolve_helper(program, args, env) do
    with {:ok, executable} <- Executable.resolve(program),
         {:ok, %Launch{executable: path}} <- Executable.prepare(executable, args, "") do
      {:ok, {path, args, env}}
    else
      {:error, _} -> {:error, :helper_unavailable}
    end
  end

  def helper({executable, args, defaults}, mode, id, env),
    do: open(executable, args ++ [mode, id], defaults ++ env)

  defp open(executable, args, env) do
    options = [
      :binary,
      :exit_status,
      :use_stdio,
      :hide,
      {:line, @identity_limit},
      {:args, Enum.map(args, &String.to_charlist/1)},
      {:env,
       Enum.map(env, fn {key, value} ->
         {String.to_charlist(key), if(value == false, do: false, else: String.to_charlist(value))}
       end)}
    ]

    {:ok, Port.open({:spawn_executable, String.to_charlist(executable)}, options)}
  rescue
    ErlangError -> {:error, :helper_unavailable}
    ArgumentError -> {:error, :helper_unavailable}
  end

  def register(listener, owner, token, lease_path, port_pid, id) do
    deadline = System.monotonic_time(:millisecond) + @setup_timeout
    started = System.monotonic_time()

    result =
      with {:ok, input} <- :gen_tcp.accept(listener, remaining(deadline)) do
        result = register_input(listener, input, owner, token, lease_path, port_pid, id, deadline)
        if match?({:error, _}, result), do: :gen_tcp.close(input)
        result
      end

    stage(:handshake, started, id, nil, result)
    result
  end

  def register_warm(
        listener,
        owner,
        tokens,
        path,
        id,
        warm,
        number,
        run_deadline,
        file_opts \\ []
      ) do
    deadline = min(System.monotonic_time(:millisecond) + @setup_timeout, run_deadline)
    started = System.monotonic_time()
    intent = ["warm-v1\n", warm.generation, "\n", id, "\n", warm.identity]
    result = publish_intent(path, intent, file_opts)
    stage(:intent, started, id, warm.generation, result)

    with :ok <- result,
         :ok <- registration_event(id, owner),
         started = System.monotonic_time(),
         :ok <- Launcher.launch(warm, owner, id, tokens, number, deadline),
         {:ok, input} <- :gen_tcp.accept(listener, remaining(deadline)) do
      result = register_warm_pair(listener, input, owner, tokens, deadline)
      if match?({:error, _}, result), do: :gen_tcp.close(input)
      stage(:handshake, started, id, warm.generation, result)
      result
    else
      {:error, _} = error -> error
    end
  end

  defp register_warm_pair(listener, input, owner, {token, proof}, deadline) do
    with {:ok, line} when line == token <> "\n" <- recv(input, deadline),
         :ok <- :gen_tcp.send(input, [proof, <<0>>]),
         {:ok, output} <- :gen_tcp.accept(listener, remaining(deadline)) do
      result =
        with {:ok, ^line} <- recv(output, deadline),
             :ok <- :gen_tcp.send(output, [proof, <<0>>]),
             :ok <- :inet.setopts(output, packet: :raw),
             :ok <- :gen_tcp.controlling_process(input, owner),
             :ok <- :gen_tcp.controlling_process(output, owner) do
          {:ok, {input, output}}
        else
          _ -> {:error, :registration_failed}
        end

      if match?({:error, _}, result), do: :gen_tcp.close(output)
      result
    else
      _ -> {:error, :registration_failed}
    end
  end

  defp stage(event, started, id, generation, result) do
    if generation || AB.Platform.os_family() == :windows do
      outcome = if match?({:error, _}, result), do: :error, else: :ok

      :telemetry.execute(
        [:ab, :process, event],
        %{duration: System.monotonic_time() - started},
        %{
          job_id: id,
          generation: generation,
          outcome: outcome
        }
      )
    end
  end

  defp register_input(listener, input, owner, token, path, port_pid, id, deadline) do
    with {:ok, token_line} <- recv(input, deadline),
         true <- token_line == token <> "\n",
         {:ok, pid_line} <- recv(input, deadline),
         {:ok, start_line} <- recv(input, deadline),
         {:ok, command_line} <- recv(input, deadline),
         true <- identity?(pid_line, start_line, command_line, port_pid, id),
         {:ok, output} <- :gen_tcp.accept(listener, remaining(deadline)) do
      result =
        register_pair(input, output, owner, token, path, id, deadline, [
          pid_line,
          start_line,
          command_line
        ])

      if match?({:error, _}, result), do: :gen_tcp.close(output)
      result
    else
      _ -> {:error, :registration_failed}
    end
  end

  defp register_pair(input, output, owner, token, path, id, deadline, identity) do
    with {:ok, token_line} <- recv(output, deadline),
         true <- token_line == token <> "\n",
         :ok <- :inet.setopts(output, packet: :raw),
         :ok <- registration_event(id, owner),
         true <- Process.alive?(owner),
         :ok <- publish_intent_stage(path, identity, id) do
      case :gen_tcp.controlling_process(input, owner) do
        :ok ->
          case :gen_tcp.controlling_process(output, owner) do
            :ok -> {:ok, {input, output}}
            {:error, _} -> abandon_registration(path)
          end

        {:error, _} ->
          abandon_registration(path)
      end
    else
      {:error, {:state_file, _}} = error -> error
      _ -> {:error, :registration_failed}
    end
  end

  defp publish_intent_stage(path, identity, id) do
    started = System.monotonic_time()
    result = publish_intent(path, identity)
    stage(:intent, started, id, nil, result)
    result
  end

  defp abandon_registration(path) do
    # No launch frame was sent, so there is no external effect to reconcile.
    _ = remove(path)
    prune_shard_dir(path)
    {:error, :registration_failed}
  end

  defp registration_event(id, owner) do
    :telemetry.execute([:ab, :process, :register], %{count: 1}, %{job_id: id, worker: owner})
  end

  defp publish_intent(path, identity, file_opts \\ [], attempts \\ 3) do
    parent = Path.dirname(path)

    with :ok <- File.mkdir_p(parent),
         {:ok, _path} <- Files.write_new(path, identity, file_opts) do
      :ok
    else
      {:error, :enoent} when attempts > 1 ->
        publish_intent(path, identity, file_opts, attempts - 1)

      {:error, reason} ->
        {:error, {:state_file, reason}}
    end
  end

  defp identity?(pid, started, command, port_pid, id) do
    pid_ok =
      case Integer.parse(pid) do
        {value, "\n"} when value > 1 ->
          AB.Platform.os_family() != :windows or value == port_pid

        _ ->
          false
      end

    pid_ok and byte_size(started) > 1 and byte_size(command) > 1 and
      String.ends_with?(command, "\n") and :binary.match(command, id) != :nomatch
  end

  defp recv(socket, deadline), do: :gen_tcp.recv(socket, 0, remaining(deadline))
  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  def send_initial(socket, input, stdin, deadline) do
    with :ok <- send_frame(socket, input, deadline) do
      if stdin == :close, do: write_input(socket, :close), else: :ok
    end
  end

  def send_spec(socket, wire), do: :gen_tcp.send(socket, wire)

  def send_spec(socket, wire, deadline) do
    case remaining(deadline) do
      0 ->
        {:error, :timeout}

      budget ->
        with :ok <- :inet.setopts(socket, send_timeout: min(@send_timeout, budget)),
             do: send_spec(socket, wire)
    end
  end

  def write_input(socket, data, timeout \\ @send_timeout)

  def write_input(socket, :close, _timeout), do: :gen_tcp.shutdown(socket, :write)

  def write_input(socket, data, timeout) do
    send_frame(socket, data, System.monotonic_time(:millisecond) + timeout)
  end

  defp send_frame(_socket, "", _deadline), do: :ok

  defp send_frame(socket, data, deadline) do
    header = data |> byte_size() |> Integer.to_string() |> String.pad_leading(8, "0")

    with :ok <- :inet.setopts(socket, send_timeout: remaining(deadline)),
         :ok <- :gen_tcp.send(socket, [header, data]),
         {:ok, "WRITTEN\n"} <- recv(socket, deadline) do
      :ok
    else
      {:ok, _} -> {:error, :stdin_protocol}
      {:error, _} = error -> error
    end
  end

  def outcome(path, :recorded) do
    with {:ok, receipt} <- Files.read(path <> ".done") do
      if byte_size(receipt) <= 32 and
           Regex.match?(~r/\A(?:clean|spawn_failed|not_launched|exit [0-9]+)\n\z/, receipt) do
        remove_receipt(path)
      else
        {:error, :invalid_receipt}
      end
    end
  end

  def outcome(path, result) do
    # A helper may have published proof before the Port closed.
    case outcome(path, :recorded) do
      {:error, :enoent} -> publish_receipt(path, result)
      result -> result
    end
  end

  defp publish_receipt(path, result) do
    case Files.write_new(path <> ".done", result <> "\n") do
      {:ok, _path} -> remove_receipt(path)
      {:error, :eexist} -> outcome(path, :recorded)
      {:error, reason} -> {:error, reason}
    end
  end

  defp remove_receipt(path) do
    id = String.trim_leading(Path.basename(path), "r-")
    child_stage = Path.join(Path.dirname(path), ".ab-write-" <> id <> ".child")

    with :ok <- remove(child_stage),
         :ok <- remove(path <> ".child"),
         :ok <- remove(path),
         :ok <- remove(path <> ".done") do
      prune_shard_dir(path)
    end
  end

  defp prune_shard_dir(path) do
    parent = Path.dirname(path)
    leaf = Path.basename(parent)

    if Regex.match?(~r/\A[0-9a-f]{2}\z/, leaf) do
      rmdir = fn ->
        case File.rmdir(parent) do
          :ok -> :ok
          {:error, reason} when reason in [:enoent, :eexist, :enotempty] -> :ok
          {:error, reason} -> {:error, reason}
        end
      end

      if AB.Platform.os_family() == :windows do
        _ = Retry.run(rmdir, [:eacces, :ebusy], 4, 10, &:timer.sleep/1, fn _, _, _ -> :ok end)
      else
        _ = rmdir.()
      end
    end

    :ok
  end

  defp remove(path) do
    delete = fn ->
      case File.rm(path) do
        {:error, :enoent} -> :ok
        result -> result
      end
    end

    if AB.Platform.os_family() == :windows do
      Retry.run(delete, [:eacces, :ebusy], 4, 10, &:timer.sleep/1, fn _, _, _ -> :ok end)
    else
      delete.()
    end
  end
end
