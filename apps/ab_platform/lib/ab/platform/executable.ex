defmodule AB.Platform.Executable do
  @moduledoc """
  Native executable lookup and launch preparation.

  Look up programs on a trusted PATH or pass an explicit path. A launch
  carries an executable, an argument list, environment overrides and stdin
  bytes for the process runner.

  ## Telemetry

  Both `[:ab, :platform, :executable, :resolve]` and
  `[:ab, :platform, :executable, :prepare]` fire once per call. They measure
  `:duration` in native time units and report `:outcome` with `:kind` on
  success or `:reason` on error.

  `[:ab, :platform, :executable, :retry]` fires before each Windows stat
  retry. Measurements include `:attempt` and `:delay_ms`. Metadata includes
  `:operation` (`:resolve` or `:prepare`), `:os`, and `:reason`.
  """

  import Bitwise, only: [&&&: 2]
  require Logger

  alias AB.Platform.Executable.Adapter
  alias AB.Platform.Path, as: PlatformPath
  alias AB.Platform.Retry

  @windows_extensions [".exe", ".com", ".bat", ".cmd"]
  @default_pathext ".COM;.EXE;.BAT;.CMD"
  @batch_variable "AB_PLATFORM_BATCH"
  @batch_args ["/d", "/v:off", "/c", "%#{@batch_variable}%"]
  @safe_batch_argument ~r|\A[A-Za-z0-9_./:+-]+\z|
  @cmd_limit 8_191
  @windows_stat_retries 4
  @windows_stat_delay_ms 10

  @enforce_keys [:path, :kind]
  defstruct [:path, :kind]

  @type t :: %__MODULE__{path: String.t(), kind: :native | :batch}
  @type resolve_options :: [path: String.t(), pathext: String.t(), adapter: Adapter.t()]
  @type prepare_options :: [adapter: Adapter.t()]
  @type reason ::
          File.posix()
          | :invalid_path
          | :invalid_program
          | :invalid_options
          | :unsupported_extension
          | :invalid_arguments
          | :invalid_stdin
          | :unsafe_batch_argument
          | :batch_command_too_long
          | :batch_adapter_unavailable

  defmodule Launch do
    @moduledoc """
    Launch specification for an argument-list process runner.

    Leave the environment overrides intact and send `stdin` as bytes on
    the child's standard input. Windows executable paths use backslashes.
    Inspect output omits argv, env and stdin.
    """

    @derive {Inspect, only: [:executable]}
    @enforce_keys [:executable, :args, :env, :stdin]
    defstruct [:executable, :args, :env, :stdin]

    @type t :: %__MODULE__{
            executable: String.t(),
            args: [String.t()],
            env: [{String.t(), String.t()}],
            stdin: binary()
          }
  end

  @doc """
  Finds a regular executable file and returns its path and launch kind.

  PATH and PATHEXT default to the current environment. Empty and relative
  PATH entries are skipped. A missing or empty PATHEXT uses the default
  Windows suffixes. On Windows, `.exe` matches take priority across
  PATH when PATHEXT includes that extension. Other supported extensions follow
  PATH directory order, then PATHEXT order. The supported extensions are
  `.exe`, `.com`, `.bat` and `.cmd`. A supported extension skips PATHEXT.
  An explicit path skips PATH. On Unix, a file needs execute bits.

  Pass an `:adapter` to substitute host operations.
  """
  @exec_cache :ab_platform_exec_cache
  @exec_cache_max 256

  @spec resolve(String.t(), resolve_options()) :: {:ok, t()} | {:error, reason()}
  def resolve(program, opts \\ []) do
    started = System.monotonic_time()
    result = resolve_cached_or_live(program, opts)

    kind =
      case result do
        {:ok, executable} -> executable.kind
        _ -> nil
      end

    report_completion(:resolve, started, result, kind)
  end

  defp resolve_cached_or_live(program, opts) when is_binary(program) and is_list(opts) do
    if Keyword.has_key?(opts, :adapter) or Keyword.has_key?(opts, :path) or
         Keyword.has_key?(opts, :pathext) do
      resolve_program(program, opts)
    else
      path_env = Keyword.get_lazy(opts, :path, fn -> System.get_env("PATH") || "" end)
      pathext_env = Keyword.get_lazy(opts, :pathext, fn -> System.get_env("PATHEXT") || "" end)
      key = {program, path_env, pathext_env}

      case lookup_exec_cache(key) do
        {:ok, %__MODULE__{path: resolved_path} = cached} ->
          if File.regular?(resolved_path) do
            {:ok, cached}
          else
            delete_exec_cache(key)
            resolve_and_cache(key, program, opts)
          end

        :miss ->
          resolve_and_cache(key, program, opts)
      end
    end
  end

  defp resolve_cached_or_live(program, opts), do: resolve_program(program, opts)

  defp resolve_and_cache(key, program, opts) do
    case resolve_program(program, opts) do
      {:ok, %__MODULE__{} = exe} ->
        put_exec_cache(key, exe)
        {:ok, exe}

      other ->
        other
    end
  end

  defp ensure_exec_cache do
    case :ets.whereis(@exec_cache) do
      :undefined ->
        try do
          :ets.new(@exec_cache, [:named_table, :public, :set, {:read_concurrency, true}])
        rescue
          ArgumentError -> @exec_cache
        end

      tid ->
        tid
    end
  end

  defp lookup_exec_cache(key) do
    case :ets.whereis(@exec_cache) do
      :undefined ->
        :miss

      tid ->
        case :ets.lookup(tid, key) do
          [{^key, val}] -> {:ok, val}
          _ -> :miss
        end
    end
  rescue
    ArgumentError -> :miss
  end

  defp put_exec_cache(key, val) do
    tid = ensure_exec_cache()

    if :ets.info(tid, :size) >= @exec_cache_max do
      :ets.delete_all_objects(tid)
    end

    :ets.insert(tid, {key, val})
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp delete_exec_cache(key) do
    case :ets.whereis(@exec_cache) do
      :undefined -> :ok
      tid -> :ets.delete(tid, key)
    end
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Prepares a launch from an absolute path. Pass large or untrusted text as
  `stdin`.

  The Windows batch adapter accepts trusted ASCII flags and simple values in
  argv. Each argument must consist of letters, digits or `_./:+-`. The
  adapter uses the host's System32 command interpreter and fixed command syntax.
  Pass an `:adapter` to substitute host operations.
  """
  @spec prepare(t(), [String.t()], iodata(), prepare_options()) ::
          {:ok, Launch.t()} | {:error, reason()}
  def prepare(executable, args, stdin, opts \\ []) do
    started = System.monotonic_time()
    result = prepare_launch(executable, args, stdin, opts)

    kind =
      case executable do
        %__MODULE__{kind: kind} -> kind
        _ -> nil
      end

    report_completion(:prepare, started, result, kind)
  end

  defp report_completion(operation, started, result, kind) do
    metadata =
      case result do
        {:ok, _} -> %{outcome: :ok, kind: kind}
        {:error, reason} -> %{outcome: :error, reason: reason}
      end

    :telemetry.execute(
      [:ab, :platform, :executable, operation],
      %{duration: System.monotonic_time() - started},
      metadata
    )

    Logger.debug(
      "Platform executable operation finished",
      Map.merge(metadata, %{rung: 1, operation: operation})
    )

    result
  end

  defp resolve_program(program, opts) do
    with {:ok, opts, adapter} <- validate_options(opts, [:path, :pathext, :adapter]),
         os = adapter.os_family.(),
         separators = if(os == :windows, do: ["/", "\\"], else: ["/"]),
         :ok <- validate_program(program, separators),
         {:ok, path, pathext} <- search_options(opts, adapter),
         {:ok, bases} <- search_bases(program, path, os, separators) do
      {suffixes, missing_reason} = suffixes(program, pathext, os)
      find_executable(bases, suffixes, missing_reason, os, adapter)
    end
  end

  defp prepare_launch(%__MODULE__{path: path, kind: kind}, args, stdin, opts)
       when is_binary(path) and kind in [:native, :batch] do
    with :absolute <- Path.type(path),
         {:ok, _, adapter} <- validate_options(opts, [:adapter]),
         {:ok, path} <- PlatformPath.normalize(path),
         :ok <- validate_args(args),
         {:ok, stdin} <- stdin_bytes(stdin) do
      launch(kind, path, args, stdin, adapter.os_family.(), adapter)
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_program}
    end
  end

  defp prepare_launch(_executable, _args, _stdin, _opts), do: {:error, :invalid_program}

  defp validate_program(program, separators) do
    if valid_text?(program) and program != "" and
         not String.ends_with?(program, separators) and Path.basename(program) not in [".", ".."] do
      :ok
    else
      {:error, :invalid_program}
    end
  end

  # length/1 fails the guard on improper lists before Enum can raise.
  defp validate_args(args) when length(args) >= 0 do
    if Enum.all?(args, &valid_text?/1), do: :ok, else: {:error, :invalid_arguments}
  end

  defp validate_args(_args), do: {:error, :invalid_arguments}

  defp valid_text?(text),
    do: is_binary(text) and String.valid?(text) and not String.contains?(text, <<0>>)

  defp stdin_bytes(stdin) do
    {:ok, IO.iodata_to_binary(stdin)}
  rescue
    ArgumentError -> {:error, :invalid_stdin}
  end

  defp validate_options(opts, keys) do
    with true <- Keyword.keyword?(opts),
         {:ok, opts} <- Keyword.validate(opts, keys),
         %Adapter{} = adapter <- Keyword.get(opts, :adapter, %Adapter{}) do
      {:ok, opts, adapter}
    else
      _ -> {:error, :invalid_options}
    end
  end

  defp search_options(opts, adapter) do
    with path <- Keyword.get_lazy(opts, :path, fn -> adapter.get_env.("PATH") || "" end),
         pathext <-
           Keyword.get_lazy(opts, :pathext, fn ->
             case adapter.get_env.("PATHEXT") do
               value when value in [nil, ""] -> @default_pathext
               value -> value
             end
           end),
         true <- valid_text?(path) and valid_text?(pathext) do
      {:ok, path, pathext}
    else
      _ -> {:error, :invalid_options}
    end
  end

  defp search_bases(program, path, os, separators) do
    if Path.type(program) != :relative or String.contains?(program, separators) do
      with {:ok, absolute} <- PlatformPath.normalize(program), do: {:ok, [absolute]}
    else
      with {:ok, _} <- PlatformPath.validate_segment(program, os) do
        bases =
          for dir <- path_entries(path, os),
              Path.type(dir) == :absolute,
              {:ok, dir} <- [PlatformPath.normalize(dir)],
              do: Path.join(dir, program)

        {:ok, bases}
      end
    end
  end

  defp path_entries(path, :windows), do: split_windows_path(path, false, [], [])
  defp path_entries(path, _os), do: String.split(path, ":", trim: true)

  defp split_windows_path(<<"\"", rest::binary>>, quoted?, entry, entries) do
    split_windows_path(rest, not quoted?, entry, entries)
  end

  defp split_windows_path(<<";", rest::binary>>, false, entry, entries) do
    split_windows_path(rest, false, [], [windows_path_entry(entry) | entries])
  end

  defp split_windows_path(<<byte, rest::binary>>, quoted?, entry, entries) do
    split_windows_path(rest, quoted?, [byte | entry], entries)
  end

  defp split_windows_path("", true, _entry, entries), do: Enum.reverse(entries)

  defp split_windows_path("", false, entry, entries),
    do: Enum.reverse(entries, [windows_path_entry(entry)])

  defp windows_path_entry(bytes) do
    bytes |> Enum.reverse() |> IO.iodata_to_binary() |> String.trim()
  end

  defp suffixes(program, pathext, :windows) do
    extension = program |> Path.extname() |> String.downcase()

    if extension in @windows_extensions do
      {[""], :enoent}
    else
      extensions =
        pathext
        |> String.split(";", trim: true)
        |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
        |> Enum.filter(&(&1 in @windows_extensions))
        |> Enum.uniq()

      missing_reason = if extension == "", do: :enoent, else: :unsupported_extension
      {extensions, missing_reason}
    end
  end

  defp suffixes(_program, _pathext, _os), do: {[""], :enoent}

  defp find_executable(bases, suffixes, missing_reason, os, adapter) do
    {exe, others} = Enum.split_with(suffixes, &(&1 == ".exe"))

    candidates =
      Stream.concat(
        for(base <- bases, suffix <- exe, do: base <> suffix),
        for(base <- bases, suffix <- others, do: base <> suffix)
      )

    Enum.find_value(candidates, {:error, missing_reason}, fn path ->
      with {:ok, %File.Stat{type: :regular, mode: mode}} <- stat(path, os, adapter, :resolve),
           true <- os == :windows or (mode &&& 0o111) != 0 do
        {:ok, %__MODULE__{path: path, kind: kind(path, os)}}
      else
        _ -> nil
      end
    end)
  end

  defp stat(path, :windows, adapter, operation) do
    Retry.run(
      fn -> adapter.stat.(path) end,
      [:eacces, :ebusy],
      @windows_stat_retries,
      @windows_stat_delay_ms,
      adapter.sleep,
      fn reason, attempt, delay ->
        :telemetry.execute(
          [:ab, :platform, :executable, :retry],
          %{attempt: attempt, delay_ms: delay},
          %{operation: operation, os: :windows, reason: reason}
        )
      end
    )
  end

  defp stat(path, _os, adapter, _operation), do: adapter.stat.(path)

  defp kind(path, :windows) do
    if String.downcase(Path.extname(path)) in [".bat", ".cmd"], do: :batch, else: :native
  end

  defp kind(_path, _os), do: :native

  defp launch(:native, path, args, stdin, os, _adapter) do
    cond do
      os != :windows ->
        {:ok, %Launch{executable: path, args: args, env: [], stdin: stdin}}

      String.downcase(Path.extname(path)) in [".exe", ".com"] ->
        {:ok, %Launch{executable: windows_path(path), args: args, env: [], stdin: stdin}}

      true ->
        {:error, :invalid_program}
    end
  end

  defp launch(:batch, path, args, stdin, os, adapter) do
    with true <- os == :windows and kind(path, os) == :batch,
         true <-
           Enum.all?(args, &Regex.match?(@safe_batch_argument, &1)) ||
             {:error, :unsafe_batch_argument},
         {:ok, cmd} <- batch_interpreter(adapter) do
      # cmd expands this token once with delayed expansion disabled. The path
      # stays quoted even when it contains cmd metacharacters or percent signs.
      quoted_path = "\"" <> windows_path(path) <> "\""
      argv = @batch_args ++ args

      if command_length(cmd, quoted_path, argv) <= @cmd_limit do
        {:ok,
         %Launch{executable: cmd, args: argv, env: [{@batch_variable, quoted_path}], stdin: stdin}}
      else
        {:error, :batch_command_too_long}
      end
    else
      false -> {:error, :invalid_program}
      {:error, reason} -> {:error, reason}
    end
  end

  defp batch_interpreter(adapter) do
    with root when is_binary(root) <- adapter.get_env.("SystemRoot"),
         :absolute <- Path.type(root),
         {:ok, path} <- PlatformPath.normalize(Path.join([root, "System32", "cmd.exe"])),
         {:ok, %File.Stat{type: :regular}} <- stat(path, :windows, adapter, :prepare) do
      # cmd can interpret forward slashes in argv[0] as switch delimiters.
      {:ok, windows_path(path)}
    else
      _ -> {:error, :batch_adapter_unavailable}
    end
  end

  defp command_length(cmd, quoted_path, args) do
    Enum.reduce(args, byte_size(cmd) + byte_size(quoted_path) + 2, fn arg, length ->
      length + byte_size(arg) + 1
    end)
  end

  defp windows_path(path), do: String.replace(path, "/", "\\")
end
