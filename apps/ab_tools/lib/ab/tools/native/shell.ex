defmodule AB.Tools.Native.Shell do
  @moduledoc """
  Native `shell` tool for running an executable directly inside the authorized
  worktree.

  Executes `command` with explicit `args` via `AB.Platform.Executable` and
  `AB.Process` without invoking a shell (`/bin/sh -c` or `cmd /c`). Launches
  every child with:

    * an explicit, symlink-verified `cwd` inside the actor's path scopes;
    * `env_mode: :clean` so inherited proxy, git selector, and credential
      variables never reach the child;
    * strict pre-launch credential rejection across `command`, `args`, `stdin`,
      and `env` overrides;
    * bounded output and explicit deadlines;
    * confirmed exit status reporting, or `{:error, {:unknown_effect, reason}}`
      whenever the child is interrupted, times out, or exceeds the process
      output ceiling before an exit status is confirmed.
  """

  @behaviour AB.Tools.Tool

  alias AB.Observe.Clock
  alias AB.Platform.Executable
  alias AB.Tools.{Context, Redact}
  alias AB.Tools.Native.PathGuard

  @default_max_output_bytes 64 * 1024
  @max_output_bytes_limit 256 * 1024
  @hard_process_output_bytes 1024 * 1024
  @max_timeout_ms 86_400_000
  @poll_slice_ms 5_000

  @valid_env_key ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/

  @blocked_env_names MapSet.new([
                       "http_proxy",
                       "https_proxy",
                       "all_proxy",
                       "no_proxy",
                       "ftp_proxy",
                       "bash_env",
                       "prompt_command",
                       "ifs",
                       "env",
                       "zdotdir"
                     ])

  @blocked_env_prefixes ["git_", "ld_", "dyld_"]

  @sensitive_substrings [
    "token",
    "secret",
    "password",
    "passwd",
    "api_key",
    "apikey",
    "access_key",
    "private_key",
    "_key",
    "authorization",
    "credential",
    "cookie",
    "auth",
    "proxy"
  ]

  @doc "Returns the registered tool name (`\"shell\"`)."
  @spec name() :: String.t()
  @impl AB.Tools.Tool
  def name, do: "shell"

  @doc "Returns the model-facing description of `shell`."
  @spec description() :: String.t()
  @impl AB.Tools.Tool
  def description do
    "Run an executable directly with explicit argv inside a directory in the worktree. " <>
      "Uses a clean environment and bounded output without a shell interpreter. " <>
      "Optional output_mode (\"head\", \"tail\", \"head_tail\") and filter (case-insensitive substring) bound noisy output."
  end

  @doc "Returns the Draft 2020-12 input JSON Schema for `shell`."
  @spec input_schema() :: AB.Data.Schema.raw_schema()
  @impl AB.Tools.Tool
  def input_schema do
    %{
      "type" => "object",
      "required" => ["command", "cwd"],
      "additionalProperties" => false,
      "properties" => %{
        "command" => %{"type" => "string", "minLength" => 1, "maxLength" => 512},
        "args" => %{
          "type" => "array",
          "items" => %{"type" => "string", "maxLength" => 16_384},
          "maxItems" => 256
        },
        "cwd" => %{"type" => "string", "minLength" => 1},
        "stdin" => %{"type" => "string", "maxLength" => 65_536},
        "env" => %{
          "type" => "object",
          "additionalProperties" => %{"type" => "string", "maxLength" => 4_096},
          "maxProperties" => 64
        },
        "timeout_ms" => %{
          "type" => "integer",
          "minimum" => 100,
          "maximum" => @max_timeout_ms
        },
        "max_output_bytes" => %{
          "type" => "integer",
          "minimum" => 64,
          "maximum" => @max_output_bytes_limit
        },
        "output_mode" => %{
          "type" => "string",
          "enum" => ["head", "tail", "head_tail"]
        },
        "filter" => %{
          "type" => "string",
          "minLength" => 1,
          "maxLength" => 256
        }
      }
    }
  end

  @doc "Returns `:shell` effect class."
  @spec effect_class() :: :shell
  @impl AB.Tools.Tool
  def effect_class, do: :shell

  @doc "Declares `\"cwd\"` as a path field enforced by `AB.Tools.Policy`."
  @spec path_fields() :: [String.t()]
  @impl AB.Tools.Tool
  def path_fields, do: ["cwd"]

  @doc "Process output is untrusted external data."
  @spec untrusted_output?() :: true
  @impl AB.Tools.Tool
  def untrusted_output?, do: true

  @doc """
  Executes `command` directly with `args` inside the verified `cwd` using a
  clean environment and bounded output.
  """
  @spec call(map(), Context.t(), AB.Tools.Tool.deadline_ms()) :: AB.Tools.Tool.call_result()
  @impl AB.Tools.Tool
  def call(input, %Context{} = context, deadline)
      when is_map(input) and is_integer(deadline) do
    command = Map.fetch!(input, "command")
    args = Map.get(input, "args", [])
    raw_cwd = Map.fetch!(input, "cwd")
    stdin = Map.get(input, "stdin", "")
    raw_env = Map.get(input, "env", %{})
    requested_timeout = Map.get(input, "timeout_ms")
    max_output_bytes = Map.get(input, "max_output_bytes", @default_max_output_bytes)
    output_mode = Map.get(input, "output_mode", "head")
    filter = Map.get(input, "filter")

    with {:ok, canonical_cwd} <- PathGuard.verify_directory(raw_cwd, context),
         :ok <- validate_no_nul(command, args),
         :ok <- validate_no_credentials(command, args, stdin, filter, context),
         {:ok, env_list} <- validate_env(raw_env, context),
         {:ok, effective_timeout} <- compute_timeout(context.clock, deadline, requested_timeout),
         {:ok, executable} <- Executable.resolve(command),
         {:ok, launch} <- Executable.prepare(executable, args, stdin) do
      launch = %{launch | env: launch.env ++ env_list}

      run_process(
        launch,
        canonical_cwd,
        effective_timeout,
        max_output_bytes,
        output_mode,
        filter,
        context,
        deadline
      )
    end
  end

  defp validate_no_nul(command, args) do
    if String.contains?(command, <<0>>) or Enum.any?(args, &String.contains?(&1, <<0>>)) do
      {:error, :invalid_argv}
    else
      :ok
    end
  end

  defp validate_no_credentials(command, args, stdin, filter, context) do
    cond do
      contains_secret?(command, context) -> {:error, :credential_in_input}
      Enum.any?(args, &contains_secret?(&1, context)) -> {:error, :credential_in_input}
      contains_secret?(stdin, context) -> {:error, :credential_in_input}
      is_binary(filter) and contains_secret?(filter, context) -> {:error, :credential_in_input}
      true -> :ok
    end
  end

  defp validate_env(raw_env, context) when is_map(raw_env) do
    Enum.reduce_while(raw_env, {:ok, []}, fn {k, v}, {:ok, acc} ->
      cond do
        not is_binary(k) or not is_binary(v) ->
          {:halt, {:error, :invalid_env}}

        String.contains?(k, <<0>>) or String.contains?(v, <<0>>) ->
          {:halt, {:error, :invalid_env}}

        not Regex.match?(@valid_env_key, k) ->
          {:halt, {:error, {:invalid_env_key, k}}}

        blocked_env_key?(k) ->
          {:halt, {:error, {:forbidden_env_key, k}}}

        contains_secret?(v, context) ->
          {:halt, {:error, :credential_in_input}}

        true ->
          {:cont, {:ok, [{k, v} | acc]}}
      end
    end)
    |> case do
      {:ok, pairs} -> {:ok, Enum.reverse(pairs)}
      error -> error
    end
  end

  defp blocked_env_key?(key) do
    down = String.downcase(key)

    MapSet.member?(@blocked_env_names, down) or
      Enum.any?(@blocked_env_prefixes, &String.starts_with?(down, &1)) or
      Enum.any?(@sensitive_substrings, &String.contains?(down, &1))
  end

  defp contains_secret?("", _context), do: false

  defp contains_secret?(text, context) when is_binary(text) do
    Redact.redact_string(text, context) != text
  end

  defp compute_timeout(clock, deadline, requested_timeout) do
    remaining = deadline - Clock.monotonic_time(clock, :millisecond)

    cond do
      remaining <= 0 ->
        {:error, :timeout}

      is_integer(requested_timeout) ->
        {:ok, min(remaining, requested_timeout)}

      true ->
        {:ok, min(remaining, @max_timeout_ms)}
    end
  end

  defp run_process(
         launch,
         cwd,
         timeout_ms,
         max_output_bytes,
         output_mode,
         filter,
         context,
         deadline
       ) do
    hard_limit =
      if output_mode != "head" or is_binary(filter) do
        @hard_process_output_bytes
      else
        min(max(max_output_bytes * 4, max_output_bytes + 65_536), @hard_process_output_bytes)
      end

    effective_deadline =
      min(deadline, Clock.monotonic_time(context.clock, :millisecond) + timeout_ms)

    case AB.Process.start(launch,
           timeout: timeout_ms,
           max_output_bytes: hard_limit,
           format: :bytes,
           stdin: :close,
           cwd: cwd,
           env_mode: :clean
         ) do
      {:ok, job} ->
        try do
          drain_job(
            job,
            cwd,
            max_output_bytes,
            output_mode,
            filter,
            context,
            effective_deadline,
            [],
            0,
            0,
            false
          )
        after
          _ = AB.Process.cancel(job)
        end

      {:error, reason} ->
        {:error, {:process_start_failed, reason}}
    end
  end

  defp drain_job(
         job,
         cwd,
         max_output_bytes,
         output_mode,
         filter,
         context,
         deadline,
         chunks,
         bytes_kept,
         total_bytes,
         truncated?
       ) do
    remaining = deadline - Clock.monotonic_time(context.clock, :millisecond)

    if remaining <= 0 do
      {:error, {:unknown_effect, :timeout}}
    else
      wait_ms = min(remaining, @poll_slice_ms)

      case AB.Process.next(job, wait_ms) do
        {:ok, {:data, chunk}} ->
          # Keep a 4 KiB redaction margin past max_output_bytes so secrets or PEM
          # blocks straddling the truncation boundary are redacted before slicing.
          # When tail/head_tail/filter is requested, buffer up to the hard ceiling
          # so trailing failure lines or matching lines are preserved accurately.
          buffer_limit =
            if output_mode != "head" or is_binary(filter),
              do: @hard_process_output_bytes,
              else: min(max_output_bytes + 4_096, @hard_process_output_bytes)

          {next_chunks, next_kept, next_truncated?} =
            append_bounded(chunks, bytes_kept, chunk, buffer_limit, truncated?)

          drain_job(
            job,
            cwd,
            max_output_bytes,
            output_mode,
            filter,
            context,
            deadline,
            next_chunks,
            next_kept,
            total_bytes + byte_size(chunk),
            next_truncated?
          )

        {:ok, {:exit, exit_code}} ->
          raw_output =
            chunks
            |> Enum.reverse()
            |> IO.iodata_to_binary()
            |> sanitize_utf8()

          redacted_full = Redact.redact_string(raw_output, context)
          filtered = apply_line_filter(redacted_full, filter)

          {redacted_output, final_truncated?} =
            slice_output(
              filtered,
              max_output_bytes,
              output_mode,
              truncated? or (is_nil(filter) and bytes_kept > max_output_bytes) or
                byte_size(filtered) > max_output_bytes
            )

          {:ok,
           %{
             "exit_code" => exit_code,
             "output" => redacted_output,
             "truncated" => final_truncated?,
             "bytes_read" => total_bytes,
             "bytes_returned" => byte_size(redacted_output),
             "cwd" => cwd
           }}

        {:error, :receive_timeout} ->
          drain_job(
            job,
            cwd,
            max_output_bytes,
            output_mode,
            filter,
            context,
            deadline,
            chunks,
            bytes_kept,
            total_bytes,
            truncated?
          )

        {:error, reason} ->
          {:error, {:unknown_effect, reason}}
      end
    end
  end

  defp apply_line_filter(text, nil), do: text

  defp apply_line_filter(text, filter) when is_binary(filter) do
    needle = String.downcase(filter)

    text
    |> String.split("\n")
    |> Enum.filter(&String.contains?(String.downcase(&1), needle))
    |> Enum.join("\n")
  end

  defp slice_output(binary, max_bytes, _mode, truncated?) when byte_size(binary) <= max_bytes do
    {binary, truncated?}
  end

  defp slice_output(binary, max_bytes, "tail", _truncated?) do
    start = byte_size(binary) - max_bytes
    slice = binary_part(binary, start, max_bytes)
    {trim_incomplete_utf8_head(slice), true}
  end

  defp slice_output(binary, max_bytes, "head_tail", _truncated?) do
    marker = "\n...[truncated]...\n"
    usable = max(max_bytes - byte_size(marker), 0)
    head_len = div(usable, 2)
    tail_len = usable - head_len

    if head_len == 0 or tail_len == 0 do
      truncate_utf8(binary, max_bytes, true)
    else
      head = binary_part(binary, 0, head_len) |> trim_incomplete_utf8()

      tail =
        binary_part(binary, byte_size(binary) - tail_len, tail_len) |> trim_incomplete_utf8_head()

      {head <> marker <> tail, true}
    end
  end

  defp slice_output(binary, max_bytes, _head, truncated?) do
    truncate_utf8(binary, max_bytes, truncated?)
  end

  defp trim_incomplete_utf8_head(binary) do
    if String.valid?(binary) do
      binary
    else
      size = byte_size(binary)
      if size <= 1, do: "", else: trim_incomplete_utf8_head(binary_part(binary, 1, size - 1))
    end
  end

  defp append_bounded(chunks, bytes_kept, chunk, max_output_bytes, truncated?) do
    room = max_output_bytes - bytes_kept

    cond do
      room <= 0 ->
        {chunks, bytes_kept, true}

      byte_size(chunk) <= room ->
        {[chunk | chunks], bytes_kept + byte_size(chunk), truncated?}

      true ->
        prefix = binary_part(chunk, 0, room)
        {[prefix | chunks], max_output_bytes, true}
    end
  end

  defp truncate_utf8(binary, max_bytes, truncated?) when byte_size(binary) <= max_bytes do
    {binary, truncated?}
  end

  defp truncate_utf8(binary, max_bytes, _truncated?) do
    slice = binary_part(binary, 0, max_bytes)
    {trim_incomplete_utf8(slice), true}
  end

  defp trim_incomplete_utf8(binary) do
    if String.valid?(binary) do
      binary
    else
      size = byte_size(binary)
      if size <= 1, do: "", else: trim_incomplete_utf8(binary_part(binary, 0, size - 1))
    end
  end

  defp sanitize_utf8(binary) when is_binary(binary) do
    if String.valid?(binary) do
      binary
    else
      binary
      |> String.chunk(:valid)
      |> Enum.map(fn part -> if String.valid?(part), do: part, else: "\uFFFD" end)
      |> IO.iodata_to_binary()
    end
  end
end
