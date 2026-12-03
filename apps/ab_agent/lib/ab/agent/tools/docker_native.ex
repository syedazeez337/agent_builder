defmodule AB.Agent.Tools.DockerNative do
  @moduledoc """
  Host-BEAM `docker exec` / `docker cp` implementations of the native tool suite
  (`read_file`, `search`, `edit_file`, `create_file`, `shell`, `write_file`,
  `list_files`) activated when `AB_DOCKER_CONTAINER` is set.

  Keeps the supervised OTP 29 runtime on the host (avoiding container OS/glibc
  coupling) while giving `mode: :native` full structured tools and concurrent
  BEAM `:read` batching inside any target Docker container.
  """

  alias AB.Platform.Executable
  alias AB.Tools.Context
  alias AB.Tools.Native.Shell

  @default_workdir "/app"
  @max_read_bytes 256 * 1024

  @doc "Returns `true` when `AB_DOCKER_CONTAINER` is set to a non-empty container name."
  @spec enabled?() :: boolean()
  def enabled? do
    case System.get_env("AB_DOCKER_CONTAINER") do
      c when is_binary(c) and c != "" -> true
      _ -> false
    end
  end

  @doc "Returns the configured container name and working directory."
  @spec target() :: {:ok, String.t(), String.t()} | {:error, :no_docker_container}
  def target do
    case System.get_env("AB_DOCKER_CONTAINER") do
      c when is_binary(c) and c != "" ->
        {:ok, c, System.get_env("AB_DOCKER_WORKDIR") || @default_workdir}

      _ ->
        {:error, :no_docker_container}
    end
  end

  @doc "Resolves a container-relative or absolute POSIX path against `workdir`."
  @spec resolve_container_path(String.t(), String.t()) :: String.t()
  def resolve_container_path(path, workdir) do
    raw =
      cond do
        path in [".", "./"] -> workdir
        String.starts_with?(path, "/") -> path
        true -> String.trim_trailing(workdir, "/") <> "/" <> path
      end

    normalize_posix(raw)
  end

  defp normalize_posix(path) do
    segments =
      path
      |> String.split("/", trim: true)
      |> Enum.reduce([], fn
        ".", acc -> acc
        "..", [] -> []
        "..", [_ | rest] -> rest
        seg, acc -> [seg | acc]
      end)
      |> Enum.reverse()

    "/" <> Enum.join(segments, "/")
  end

  @doc "Executes a direct-argv command inside the container via `AB.Tools.Native.Shell`."
  @spec exec(Context.t(), AB.Tools.Tool.deadline_ms(), [String.t()], keyword()) ::
          {:ok, map()} | {:error, term()}
  def exec(%Context{} = context, deadline, argv, opts \\ []) when is_list(argv) do
    with {:ok, container, default_wd} <- target(),
         {:ok, docker} <- resolve_docker() do
      cwd = Keyword.get(opts, :cwd, default_wd)
      env = Keyword.get(opts, :env, %{})
      stdin = Keyword.get(opts, :stdin)
      timeout_ms = Keyword.get(opts, :timeout_ms, 120_000)
      max_output_bytes = Keyword.get(opts, :max_output_bytes, @max_read_bytes)

      env_flags =
        Enum.flat_map(env, fn {k, v} -> ["-e", "#{k}=#{v}"] end)

      stdin_flags = if is_binary(stdin) and stdin != "", do: ["-i"], else: []

      docker_args =
        ["exec"] ++ stdin_flags ++ ["-w", cwd] ++ env_flags ++ [container | argv]

      input =
        %{
          "command" => docker,
          "args" => docker_args,
          "cwd" => context.worktree,
          "timeout_ms" => timeout_ms,
          "max_output_bytes" => max_output_bytes
        }
        |> maybe_put("stdin", stdin)

      Shell.call(input, context, deadline)
    end
  end

  @doc "Copies `bytes` to `container_path` via a temporary host file and `docker cp`."
  @spec write_bytes(Context.t(), AB.Tools.Tool.deadline_ms(), String.t(), binary()) ::
          :ok | {:error, term()}
  def write_bytes(%Context{} = context, deadline, container_path, bytes)
      when is_binary(container_path) and is_binary(bytes) do
    with {:ok, container, _wd} <- target(),
         {:ok, docker} <- resolve_docker() do
      tmp_name = "ab_docker_cp_#{System.unique_integer([:positive, :monotonic])}"
      tmp_path = Path.join(System.tmp_dir!(), tmp_name)

      try do
        with :ok <- File.write(tmp_path, bytes),
             {:ok, %{"exit_code" => 0}} <-
               Shell.call(
                 %{
                   "command" => docker,
                   "args" => ["cp", tmp_path, "#{container}:#{container_path}"],
                   "cwd" => context.worktree,
                   "timeout_ms" => 30_000
                 },
                 context,
                 deadline
               ) do
          :ok
        else
          {:ok, %{"exit_code" => code, "output" => out}} ->
            {:error, "docker cp failed (exit #{code}): #{String.trim(out)}"}

          {:error, _} = err ->
            err
        end
      after
        File.rm(tmp_path)
      end
    end
  end

  defp resolve_docker do
    case Executable.resolve("docker") do
      {:ok, _} -> {:ok, "docker"}
      {:error, _} -> {:error, :docker_not_found}
    end
  end

  defp maybe_put(map, _k, nil), do: map
  defp maybe_put(map, k, v), do: Map.put(map, k, v)
end

defmodule AB.Agent.Tools.DockerNative.ReadFile do
  @moduledoc false
  @behaviour AB.Tools.Tool

  alias AB.Agent.Tools.DockerNative
  alias AB.Tools.Context
  alias AB.Tools.Native.Lines

  @impl true
  def name, do: "read_file"

  @impl true
  def description do
    "Read a UTF-8 text file inside the container with an optional 1-based inclusive line range. " <>
      "Returns the content and a snapshot tag required by edit_file."
  end

  @impl true
  def input_schema, do: AB.Tools.Native.ReadFile.input_schema()

  @impl true
  def effect_class, do: :read

  @impl true
  def path_fields, do: []

  @impl true
  def untrusted_output?, do: true

  @impl true
  def call(input, %Context{} = context, deadline) do
    raw_path = Map.fetch!(input, "path")
    start_line = Map.get(input, "start_line")
    end_line = Map.get(input, "end_line")

    with :ok <- validate_range(start_line, end_line),
         {:ok, _container, workdir} <- DockerNative.target(),
         abs_path = DockerNative.resolve_container_path(raw_path, workdir),
         {:ok, %{"exit_code" => 0, "output" => bytes}} <-
           DockerNative.exec(context, deadline, ["cat", "--", abs_path]),
         true <- String.valid?(bytes) || {:error, :invalid_utf8},
         redacted = Lines.redact_preserving_lines(bytes, context),
         {:ok, slice} <- Lines.slice(redacted, start_line, end_line) do
      {:ok,
       %{
         "path" => abs_path,
         "snapshot" => Lines.snapshot_tag(bytes),
         "content" => slice.content,
         "start_line" => slice.start_line,
         "end_line" => slice.end_line,
         "total_lines" => slice.total_lines
       }}
    else
      {:ok, %{"exit_code" => _, "output" => out}} -> {:error, String.trim(out)}
      {:error, _} = err -> err
    end
  end

  defp validate_range(s, e) when is_integer(s) and is_integer(e) and s > e,
    do: {:error, :invalid_line_range}

  defp validate_range(_, _), do: :ok
end

defmodule AB.Agent.Tools.DockerNative.Search do
  @moduledoc false
  @behaviour AB.Tools.Tool

  alias AB.Agent.Tools.DockerNative
  alias AB.Tools.Context

  @default_max_results 100

  @impl true
  def name, do: "search"

  @impl true
  def description do
    "List files or search UTF-8 text content under a directory inside the container."
  end

  @impl true
  def input_schema, do: AB.Tools.Native.Search.input_schema()

  @impl true
  def effect_class, do: :read

  @impl true
  def path_fields, do: []

  @impl true
  def untrusted_output?, do: true

  @impl true
  def call(input, %Context{} = context, deadline) do
    raw_path = Map.fetch!(input, "path")
    query = Map.get(input, "query")
    max_results = Map.get(input, "max_results", @default_max_results)

    with {:ok, _container, workdir} <- DockerNative.target() do
      abs_path = DockerNative.resolve_container_path(raw_path, workdir)

      if is_binary(query) and query != "" do
        run_grep(context, deadline, abs_path, query, input, max_results)
      else
        run_find(context, deadline, abs_path, max_results)
      end
    end
  end

  defp run_grep(context, deadline, abs_path, query, input, max_results) do
    flags =
      ["-rnI"] ++
        if(Map.get(input, "fixed_strings", false), do: ["-F"], else: ["-E"]) ++
        if(Map.get(input, "case_insensitive", false), do: ["-i"], else: [])

    argv = ["grep"] ++ flags ++ ["--", query, abs_path]

    case DockerNative.exec(context, deadline, argv) do
      {:ok, %{"exit_code" => code, "output" => out}} when code in [0, 1] ->
        lines = out |> String.split("\n", trim: true)
        truncated = length(lines) > max_results

        matches =
          lines
          |> Enum.take(max_results)
          |> Enum.map(&parse_grep_line(&1, abs_path))

        {:ok, %{"matches" => matches, "truncated" => truncated}}

      {:ok, %{"output" => out}} ->
        {:error, String.trim(out)}

      {:error, _} = err ->
        err
    end
  end

  defp parse_grep_line(line, fallback_path) do
    case String.split(line, ":", parts: 3) do
      [p, num, text] ->
        case Integer.parse(num) do
          {n, ""} -> %{"path" => p, "line" => n, "text" => text}
          _ -> %{"path" => fallback_path, "line" => 1, "text" => line}
        end

      [num, text] ->
        case Integer.parse(num) do
          {n, ""} -> %{"path" => fallback_path, "line" => n, "text" => text}
          _ -> %{"path" => fallback_path, "line" => 1, "text" => line}
        end

      _ ->
        %{"path" => fallback_path, "line" => 1, "text" => line}
    end
  end

  defp run_find(context, deadline, abs_path, max_results) do
    argv = ["find", abs_path, "-maxdepth", "4", "-type", "f"]

    case DockerNative.exec(context, deadline, argv) do
      {:ok, %{"exit_code" => code, "output" => out}} when code in [0, 1] ->
        files = out |> String.split("\n", trim: true) |> Enum.sort()
        truncated = length(files) > max_results
        {:ok, %{"files" => Enum.take(files, max_results), "truncated" => truncated}}

      {:ok, %{"output" => out}} ->
        {:error, String.trim(out)}

      {:error, _} = err ->
        err
    end
  end
end

defmodule AB.Agent.Tools.DockerNative.EditFile do
  @moduledoc false
  @behaviour AB.Tools.Tool

  alias AB.Agent.Tools.DockerNative
  alias AB.Tools.Context
  alias AB.Tools.Native.Lines

  @impl true
  def name, do: "edit_file"

  @impl true
  def description, do: AB.Tools.Native.EditFile.description()

  @impl true
  def input_schema, do: AB.Tools.Native.EditFile.input_schema()

  @impl true
  def effect_class, do: :write

  @impl true
  def path_fields, do: []

  @impl true
  def untrusted_output?, do: false

  @impl true
  def call(input, %Context{} = context, deadline) do
    raw_path = Map.fetch!(input, "path")
    snapshot = Map.fetch!(input, "snapshot")
    new_string = Map.fetch!(input, "new_string")

    with {:ok, _container, workdir} <- DockerNative.target(),
         abs_path = DockerNative.resolve_container_path(raw_path, workdir),
         {:ok, %{"exit_code" => 0, "output" => bytes}} <-
           DockerNative.exec(context, deadline, ["cat", "--", abs_path]),
         true <- Lines.snapshot_tag(bytes) == snapshot || {:error, :stale_snapshot},
         {:ok, updated} <- apply_edit(bytes, input, new_string),
         :ok <- DockerNative.write_bytes(context, deadline, abs_path, updated) do
      {:ok,
       %{
         "path" => abs_path,
         "snapshot" => Lines.snapshot_tag(updated),
         "bytes_written" => byte_size(updated)
       }}
    else
      {:ok, %{"exit_code" => _, "output" => out}} -> {:error, String.trim(out)}
      {:error, _} = err -> err
    end
  end

  defp apply_edit(bytes, %{"old_string" => old} = input, new_string) when is_binary(old) do
    replace_all? = Map.get(input, "replace_all", false)
    count = length(String.split(bytes, old)) - 1

    cond do
      count == 0 -> {:error, :old_string_not_found}
      count > 1 and not replace_all? -> {:error, :ambiguous_match}
      replace_all? -> {:ok, String.replace(bytes, old, new_string)}
      true -> {:ok, String.replace(bytes, old, new_string, global: false)}
    end
  end

  defp apply_edit(bytes, %{"start_line" => s, "end_line" => e}, new_string)
       when is_integer(s) and is_integer(e) and s <= e do
    lines = String.split(bytes, "\n")
    total = length(lines)

    if s < 1 or e > total do
      {:error, :line_out_of_range}
    else
      before = Enum.take(lines, s - 1)
      after_lines = Enum.drop(lines, e)
      replacement = if new_string == "", do: [], else: String.split(new_string, "\n")
      {:ok, Enum.join(before ++ replacement ++ after_lines, "\n")}
    end
  end

  defp apply_edit(_, _, _), do: {:error, :invalid_edit_mode}
end

defmodule AB.Agent.Tools.DockerNative.CreateFile do
  @moduledoc false
  @behaviour AB.Tools.Tool

  alias AB.Agent.Tools.DockerNative
  alias AB.Tools.Context
  alias AB.Tools.Native.Lines

  @impl true
  def name, do: "create_file"

  @impl true
  def description, do: AB.Tools.Native.CreateFile.description()

  @impl true
  def input_schema, do: AB.Tools.Native.CreateFile.input_schema()

  @impl true
  def effect_class, do: :write

  @impl true
  def path_fields, do: []

  @impl true
  def untrusted_output?, do: false

  @impl true
  def call(input, %Context{} = context, deadline) do
    raw_path = Map.fetch!(input, "path")
    content = Map.fetch!(input, "content")
    create_parents? = Map.get(input, "create_parents", false)

    with {:ok, _container, workdir} <- DockerNative.target(),
         abs_path = DockerNative.resolve_container_path(raw_path, workdir),
         :ok <- ensure_not_exists(context, deadline, abs_path),
         :ok <- maybe_mkdir_p(context, deadline, Path.dirname(abs_path), create_parents?),
         :ok <- DockerNative.write_bytes(context, deadline, abs_path, content) do
      {:ok,
       %{
         "path" => abs_path,
         "snapshot" => Lines.snapshot_tag(content),
         "bytes_written" => byte_size(content)
       }}
    end
  end

  defp ensure_not_exists(context, deadline, abs_path) do
    case DockerNative.exec(context, deadline, ["test", "-e", abs_path]) do
      {:ok, %{"exit_code" => 0}} -> {:error, :eexist}
      {:ok, %{"exit_code" => 1}} -> :ok
      {:error, _} = err -> err
      _ -> :ok
    end
  end

  defp maybe_mkdir_p(_context, _deadline, _dir, false), do: :ok

  defp maybe_mkdir_p(context, deadline, dir, true) do
    case DockerNative.exec(context, deadline, ["mkdir", "-p", "--", dir]) do
      {:ok, %{"exit_code" => 0}} -> :ok
      {:ok, %{"output" => out}} -> {:error, String.trim(out)}
      {:error, _} = err -> err
    end
  end
end

defmodule AB.Agent.Tools.DockerNative.Write do
  @moduledoc false
  @behaviour AB.Tools.Tool

  alias AB.Agent.Tools.DockerNative
  alias AB.Tools.Context

  @impl true
  def name, do: "write_file"

  @impl true
  def description, do: AB.Agent.Tools.Write.description()

  @impl true
  def input_schema, do: AB.Agent.Tools.Write.input_schema()

  @impl true
  def effect_class, do: :write

  @impl true
  def path_fields, do: []

  @impl true
  def untrusted_output?, do: false

  @impl true
  def call(%{"path" => raw_path, "content" => bytes}, %Context{} = context, deadline)
      when byte_size(bytes) <= 1500 do
    with {:ok, _container, workdir} <- DockerNative.target(),
         abs_path = DockerNative.resolve_container_path(raw_path, workdir),
         :ok <- DockerNative.write_bytes(context, deadline, abs_path, bytes) do
      {:ok, "File written."}
    end
  end

  def call(_, _, _), do: {:error, :file_too_large}
end

defmodule AB.Agent.Tools.DockerNative.List do
  @moduledoc false
  @behaviour AB.Tools.Tool

  alias AB.Agent.Tools.DockerNative
  alias AB.Tools.Context

  @impl true
  def name, do: "list_files"

  @impl true
  def description, do: AB.Agent.Tools.List.description()

  @impl true
  def input_schema, do: AB.Agent.Tools.List.input_schema()

  @impl true
  def effect_class, do: :read

  @impl true
  def path_fields, do: []

  @impl true
  def untrusted_output?, do: true

  @impl true
  def call(%{"path" => raw_path}, %Context{} = context, deadline) do
    with {:ok, _container, workdir} <- DockerNative.target(),
         abs_path = DockerNative.resolve_container_path(raw_path, workdir),
         {:ok, %{"exit_code" => 0, "output" => out}} <-
           DockerNative.exec(context, deadline, ["ls", "-1A", "--", abs_path]) do
      entries = out |> String.split("\n", trim: true) |> Enum.sort()
      {:ok, JSON.encode!(entries)}
    else
      {:ok, %{"output" => out}} -> {:error, String.trim(out)}
      {:error, _} = err -> err
    end
  end
end

defmodule AB.Agent.Tools.DockerNative.Shell do
  @moduledoc false
  @behaviour AB.Tools.Tool

  alias AB.Agent.Tools.DockerNative
  alias AB.Tools.Context

  @impl true
  def name, do: "shell"

  @impl true
  def description, do: AB.Tools.Native.Shell.description()

  @impl true
  def input_schema, do: AB.Tools.Native.Shell.input_schema()

  @impl true
  def effect_class, do: :shell

  @impl true
  def path_fields, do: []

  @impl true
  def untrusted_output?, do: true

  @impl true
  def call(input, %Context{} = context, deadline) do
    command = Map.fetch!(input, "command")
    args = Map.get(input, "args", [])
    raw_cwd = Map.fetch!(input, "cwd")

    with {:ok, _container, workdir} <- DockerNative.target(),
         container_cwd = DockerNative.resolve_container_path(raw_cwd, workdir),
         {:ok, result} <-
           DockerNative.exec(
             context,
             deadline,
             [command | args],
             cwd: container_cwd,
             env: Map.get(input, "env", %{}),
             stdin: Map.get(input, "stdin"),
             timeout_ms: Map.get(input, "timeout_ms", 120_000),
             max_output_bytes: Map.get(input, "max_output_bytes", 64 * 1024)
           ) do
      {:ok, Map.put(result, "cwd", container_cwd)}
    end
  end
end
