defmodule AB.Factory.Exec do
  @moduledoc false

  alias AB.Platform.Executable

  @secret_vars AB.Platform.provider_secret_env_vars() ++ AB.Platform.forge_secret_env_vars()
  @git_limit 1_048_576
  @git_trace_vars ~w(GIT_TRACE GIT_TRACE_PACKET GIT_TRACE_CURL GIT_CURL_VERBOSE
                     GIT_TRACE2 GIT_TRACE2_EVENT GIT_TRACE2_PERF)

  @spec secret_vars() :: [String.t()]
  def secret_vars, do: @secret_vars

  @spec git(String.t(), [String.t()], keyword()) :: {:ok, binary()} | {:error, term()}
  def git(dir, args, opts \\ []) do
    with {:ok, launch} <- git_launch(dir, args, Keyword.get(opts, :config, [])) do
      run_launch(launch, 30_000, Keyword.get(opts, :max_output, @git_limit))
    end
  end

  @spec git_launch(String.t(), [String.t()], [{String.t(), String.t()}]) ::
          {:ok, Executable.Launch.t()} | {:error, term()}
  def git_launch(dir, args, config) do
    null = if AB.Platform.os_family() == :windows, do: "NUL", else: "/dev/null"

    prepare(
      "git",
      [
        "--no-pager",
        "--no-replace-objects",
        "-C",
        dir,
        "-c",
        "core.hooksPath=#{null}",
        "-c",
        "core.fsmonitor=false",
        "-c",
        "core.longpaths=true",
        "-c",
        "credential.helper=",
        "-c",
        "credential.interactive=false",
        "-c",
        "protocol.allow=never",
        "-c",
        "protocol.file.allow=always",
        "-c",
        "protocol.ssh.allow=always",
        "-c",
        "protocol.https.allow=always"
      ] ++ args,
      [
        {"GIT_TERMINAL_PROMPT", "0"},
        {"GIT_CONFIG_NOSYSTEM", "1"},
        {"GIT_CONFIG_GLOBAL", null},
        {"GIT_CONFIG_SYSTEM", null},
        {"GIT_CONFIG_COUNT", Integer.to_string(length(config))},
        {"GIT_CONFIG_PARAMETERS", ""},
        {"GIT_ASKPASS", ""},
        {"GIT_SSH_COMMAND", "ssh"},
        {"GIT_SSL_NO_VERIFY", "0"},
        {"GIT_TRACE_REDACT", "1"},
        {"GIT_TRACE2_CONFIG_PARAMS", ""},
        {"GIT_TRACE2_ENV_VARS", ""},
        {"GIT_ALLOW_PROTOCOLS", if(config == [], do: "file:ssh:https", else: "https")}
      ] ++ Enum.map(@git_trace_vars, &{&1, "0"}) ++ git_config_env(config)
    )
  end

  defp git_config_env(config) do
    config
    |> Enum.with_index()
    |> Enum.flat_map(fn {{key, value}, index} ->
      [{"GIT_CONFIG_KEY_#{index}", key}, {"GIT_CONFIG_VALUE_#{index}", value}]
    end)
  end

  @spec check(String.t(), [String.t()]) :: :ok | {:error, term()}
  def check(dir, command) do
    case check_with_output(dir, command) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  @doc false
  @spec check_with_output(String.t(), [String.t()]) ::
          {:ok, %{output: binary(), duration_ms: non_neg_integer()}} | {:error, term()}
  def check_with_output(dir, ["mix" | args]) do
    started = System.monotonic_time(:millisecond)

    case run_check_helper(dir, "mix", args) do
      {:ok, output} ->
        {:ok,
         %{output: output, duration_ms: max(System.monotonic_time(:millisecond) - started, 0)}}

      {:error, _} = error ->
        error
    end
  end

  def check_with_output(dir, [command | args]) do
    started = System.monotonic_time(:millisecond)

    case Executable.resolve(command) do
      {:ok, %{kind: :batch}} ->
        case run_check_helper(dir, command, args) do
          {:ok, output} ->
            {:ok,
             %{output: output, duration_ms: max(System.monotonic_time(:millisecond) - started, 0)}}

          {:error, _} = error ->
            error
        end

      {:ok, executable} ->
        with {:ok, launch} <- prepare_resolved(executable, args, [{"SSH_AUTH_SOCK", ""}]),
             {:ok, output} <- run_launch(launch, 120_000, @git_limit, cwd: dir) do
          {:ok,
           %{output: output, duration_ms: max(System.monotonic_time(:millisecond) - started, 0)}}
        end

      {:error, reason} when reason in [:not_found, :enoent] ->
        {:error, {:command_exit, 127}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp run_check_helper(dir, command, args) do
    # On Windows, mix and .cmd/.bat shims cannot always run directly via
    # AB.Platform.Executable; run them inside a bounded erl child so AB.Process
    # still owns the full process tree without changing the factory VM cwd.
    helper = Path.join(Application.app_dir(:ab_factory, "priv"), "check.exs")
    encoded = [dir, command | args] |> JSON.encode!() |> Base.url_encode64(padding: false)
    elixir = Application.app_dir(:elixir, "ebin")
    lib = elixir |> Path.dirname() |> Path.dirname()

    argv = [
      "+S",
      "2:2",
      "+SDcpu",
      "1",
      "+SDio",
      "1",
      "-noshell",
      "-elixir_root",
      lib,
      "-pa",
      elixir,
      "-s",
      "elixir",
      "start_cli",
      "-extra",
      helper,
      encoded
    ]

    run("erl", argv, 120_000, @git_limit, [{"SSH_AUTH_SOCK", ""}], [])
  end

  defp run(program, args, timeout, max_output, env, process_opts) do
    with {:ok, launch} <- prepare(program, args, env),
         do: run_launch(launch, timeout, max_output, process_opts)
  end

  defp prepare(program, args, env) do
    with {:ok, executable} <- Executable.resolve(program),
         do: prepare_resolved(executable, args, env)
  end

  defp prepare_resolved(executable, args, env) do
    with {:ok, launch} <- Executable.prepare(executable, args, "") do
      {:ok, %{launch | env: launch.env ++ env ++ Enum.map(@secret_vars, &{&1, ""})}}
    end
  end

  defp run_launch(launch, timeout, max_output, process_opts \\ []) do
    deadline = System.monotonic_time(:millisecond) + timeout

    opts =
      Keyword.merge(
        [timeout: timeout, format: :bytes, max_output_bytes: max_output],
        process_opts
      )

    with {:ok, job} <- AB.Process.start(launch, opts) do
      collect(job, deadline, [])
    end
  end

  defp collect(job, deadline, chunks) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    case AB.Process.next(job, min(remaining, 60_000)) do
      {:ok, {:data, data}} ->
        collect(job, deadline, [data | chunks])

      {:ok, {:exit, 0}} ->
        {:ok, IO.iodata_to_binary(Enum.reverse(chunks))}

      {:ok, {:exit, code}} ->
        {:error, {:command_exit, code}}

      {:error, :receive_timeout} when remaining > 60_000 ->
        collect(job, deadline, chunks)

      {:error, reason} ->
        AB.Process.cancel(job)
        {:error, reason}
    end
  end
end
