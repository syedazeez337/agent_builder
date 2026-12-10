defmodule AB.Tools.Native.Search do
  @moduledoc """
  Native `search` tool for listing files and searching file contents inside the
  authorized worktree.

  When the target directory is inside a git repository and `git` is available,
  runs `git -C <dir> --git-dir=<git_dir> --work-tree=<repo_root> -c core.quotepath=false ls-files -z`
  (when `"query"` is omitted) or `grep -n -z -E` (when `"query"` is provided)
  as a supervised `AB.Process` job with fixed argv, NUL-delimited output
  parsing, bounded output, an explicit deadline, and explicit repository/index
  bindings plus scrubbed proxy/credential environment overrides.

  Falls back to a bounded pure-Elixir filesystem walker when the directory is
  not a git repository or `git` is unavailable. Both `git grep -E` and the
  Elixir walker accept POSIX Extended Regular Expressions (`|`, `+`, `?`,
  grouping); PCRE-only extensions are walker-specific.

  Whole-file redaction runs before slicing or emitting match lines so multiline
  secrets (such as PEM private key blocks) never leak across match entries.
  """

  @behaviour AB.Tools.Tool

  require Logger

  alias AB.Observe.Clock
  alias AB.Platform.Executable
  alias AB.Platform.Path, as: ABPath
  alias AB.Tools.{Context, FileCache, Redact, Tool}
  alias AB.Tools.Native.{Gitignore, Lines, PathGuard}

  @binary_extensions MapSet.new([
                       ".png",
                       ".jpg",
                       ".jpeg",
                       ".gif",
                       ".webp",
                       ".ico",
                       ".bmp",
                       ".pdf",
                       ".zip",
                       ".gz",
                       ".tar",
                       ".7z",
                       ".rar",
                       ".exe",
                       ".dll",
                       ".so",
                       ".dylib",
                       ".beam",
                       ".o",
                       ".obj",
                       ".a",
                       ".lib",
                       ".pyc",
                       ".pyo",
                       ".class",
                       ".jar",
                       ".wasm",
                       ".ttf",
                       ".otf",
                       ".woff",
                       ".woff2",
                       ".mp3",
                       ".mp4",
                       ".wav",
                       ".avi",
                       ".mov",
                       ".sqlite",
                       ".db"
                     ])

  @always_skip_dirs MapSet.new([
                      ".git",
                      ".venv",
                      "venv",
                      "node_modules",
                      "_build",
                      "deps",
                      "__pycache__",
                      ".pytest_cache",
                      ".mypy_cache",
                      ".ruff_cache",
                      ".elixir_ls",
                      "target"
                    ])

  @default_max_results 100
  @max_results_limit 500
  @max_git_output_bytes 256 * 1024
  @max_walk_entries 5_000
  @max_walk_depth 32
  @max_walk_file_bytes 512 * 1024
  @max_gitfile_bytes 4_096
  @poll_slice_ms 5_000
  @dir_cache_table :ab_tools_dir_cache
  @dir_cache_ttl_ms 1_000
  @dir_cache_max_entries 128

  @valid_env_key ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/

  @proxy_vars [
    "HTTP_PROXY",
    "HTTPS_PROXY",
    "ALL_PROXY",
    "NO_PROXY",
    "FTP_PROXY",
    "http_proxy",
    "https_proxy",
    "all_proxy",
    "no_proxy",
    "ftp_proxy"
  ]

  @credential_vars AB.Platform.provider_secret_env_vars() ++
                     AB.Platform.forge_secret_env_vars() ++
                     [
                       "OPENAI_API_KEY",
                       "GEMINI_API_KEY",
                       "GOOGLE_API_KEY",
                       "GITHUB_TOKEN",
                       "GH_TOKEN",
                       "AWS_ACCESS_KEY_ID",
                       "AWS_SECRET_ACCESS_KEY",
                       "AWS_SESSION_TOKEN",
                       "HEX_API_KEY",
                       "NPM_TOKEN"
                     ]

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

  @doc "Returns the registered tool name (`\"search\"`)."
  @spec name() :: String.t()
  @impl AB.Tools.Tool
  def name, do: "search"

  @doc "Returns the model-facing description of `search`."
  @spec description() :: String.t()
  @impl AB.Tools.Tool
  def description do
    "List files or search UTF-8 text content under a directory inside the worktree. " <>
      "Uses git ls-files -z / git grep -n -z -E in git repositories and falls back to a bounded walker."
  end

  @doc "Returns the Draft 2020-12 input JSON Schema for `search`."
  @spec input_schema() :: AB.Data.Schema.raw_schema()
  @impl AB.Tools.Tool
  def input_schema do
    %{
      "type" => "object",
      "required" => ["path"],
      "additionalProperties" => false,
      "properties" => %{
        "path" => %{"type" => "string", "minLength" => 1},
        "query" => %{"type" => "string", "minLength" => 1},
        "fixed_strings" => %{"type" => "boolean"},
        "case_insensitive" => %{"type" => "boolean"},
        "max_results" => %{
          "type" => "integer",
          "minimum" => 1,
          "maximum" => @max_results_limit
        }
      }
    }
  end

  @doc "Returns the effect class (`:read`)."
  @spec effect_class() :: Tool.effect_class()
  @impl AB.Tools.Tool
  def effect_class, do: :read

  @doc "Returns the path fields enforced by `AB.Tools.Policy` (`[\"path\"]`)."
  @spec path_fields() :: [String.t()]
  @impl AB.Tools.Tool
  def path_fields, do: ["path"]

  @doc "Returns `true` so `AB.Tools.dispatch/4` wraps output in `AB.Tools.Untrusted`."
  @spec untrusted_output?() :: boolean()
  @impl AB.Tools.Tool
  def untrusted_output?, do: true

  @doc """
  Lists files or searches content inside the verified directory using `git` (in
  a repository) or a bounded Elixir walker (outside git).
  """
  @spec call(map(), Context.t(), Tool.deadline_ms()) :: Tool.call_result()
  @impl AB.Tools.Tool
  def call(input, %Context{} = context, deadline) do
    path = Map.fetch!(input, "path")
    query = Map.get(input, "query")
    fixed_strings? = Map.get(input, "fixed_strings", false)
    case_insensitive? = Map.get(input, "case_insensitive", false)
    max_results = Map.get(input, "max_results", @default_max_results)

    opts = %{
      query: query,
      fixed_strings?: fixed_strings?,
      case_insensitive?: case_insensitive?,
      max_results: max_results,
      max_walk_entries: max_walk_entries(context)
    }

    with :ok <- check_deadline(context.clock, deadline) do
      case PathGuard.verify_directory(path, context) do
        {:ok, canonical_dir} ->
          run_search(canonical_dir, opts, context, deadline)

        {:error, :enotdir} when is_binary(query) ->
          with {:ok, canonical_file, _stat} <- PathGuard.verify_existing_file(path, context) do
            run_single_file_search(canonical_file, opts, context, deadline)
          end

        {:error, _reason} = error ->
          error
      end
    end
  end

  defp max_walk_entries(%Context{metadata: meta}) do
    case Map.get(meta, :max_walk_entries) do
      n when is_integer(n) and n > 0 -> min(n, @max_walk_entries)
      _other -> @max_walk_entries
    end
  end

  defp run_search(dir, opts, context, deadline) do
    backend = Application.get_env(:ab_tools, :search_backend, :beam)

    if backend == :git do
      case resolve_git_repo(dir) do
        {:ok, repo_info} ->
          case Executable.resolve("git") do
            {:ok, git_exe} ->
              run_git_with_fallback(git_exe, dir, repo_info, opts, context, deadline)

            {:error, reason} ->
              log_git_fallback(:resolve_failed, reason, context)
              run_walker(dir, opts, context, deadline)
          end

        :none ->
          run_walker(dir, opts, context, deadline)
      end
    else
      # Pure-BEAM fast path (#154): ETS-cached .gitignore + FileCache + parallel :re/:binary
      # avoids spawning a git subprocess (saves ~600 ms/call on Windows).
      run_walker(dir, opts, context, deadline)
    end
  end

  defp run_git_with_fallback(git_exe, dir, repo_info, %{query: nil} = opts, context, deadline) do
    args =
      git_base_args(dir, repo_info) ++
        ["ls-files", "-z", "--cached", "--others", "--exclude-standard"]

    case run_git_stream(git_exe, args, repo_info, <<0>>, opts.max_results, context, deadline) do
      {:ok, 0, records, truncated?} ->
        files = Enum.reject(records, &(&1 == ""))

        {:ok,
         %{
           "backend" => "git",
           "mode" => "files",
           "path" => PathGuard.display_path(dir, context.worktree),
           "files" => files,
           "truncated" => truncated?
         }}

      {:ok, 128, records, _truncated?} ->
        log_git_fallback(:exit_128, Enum.join(records, "\n"), context)
        run_walker(dir, opts, context, deadline)

      {:ok, code, _records, _truncated?} ->
        {:error, {:git_failed, code}}

      {:error, _reason} = error ->
        error
    end
  end

  defp run_git_with_fallback(git_exe, dir, repo_info, %{query: query} = opts, context, deadline) do
    mode_flag = if opts.fixed_strings?, do: "-F", else: "-E"

    args =
      git_base_args(dir, repo_info) ++
        ["grep", "-n", "-z", "--no-color", "-I", mode_flag] ++
        if(opts.case_insensitive?, do: ["-i"], else: []) ++
        ["--", query]

    case run_git_stream(git_exe, args, repo_info, "\n", opts.max_results, context, deadline) do
      {:ok, 0, records, truncated?} ->
        matches =
          records
          |> Enum.flat_map(&parse_nul_grep_record/1)
          |> redact_git_matches(dir, context)

        {:ok,
         %{
           "backend" => "git",
           "mode" => "grep",
           "path" => PathGuard.display_path(dir, context.worktree),
           "matches" => matches,
           "truncated" => truncated?
         }}

      {:ok, 1, _records, _truncated?} ->
        {:ok,
         %{
           "backend" => "git",
           "mode" => "grep",
           "path" => PathGuard.display_path(dir, context.worktree),
           "matches" => [],
           "truncated" => false
         }}

      {:ok, 128, records, _truncated?} ->
        if not_a_git_repo_output?(records) do
          log_git_fallback(:exit_128, Enum.join(records, "\n"), context)
          run_walker(dir, opts, context, deadline)
        else
          {:error, :invalid_pattern}
        end

      {:ok, code, _records, _truncated?} ->
        {:error, {:git_failed, code}}

      {:error, _reason} = error ->
        error
    end
  end

  defp git_base_args(dir, %{git_dir: git_dir, repo_root: repo_root}) do
    [
      "-C",
      dir,
      "--git-dir=" <> git_dir,
      "--work-tree=" <> repo_root,
      "-c",
      "core.fsmonitor=false",
      "-c",
      "core.hooksPath=" <> null_device(),
      "-c",
      "protocol.file.allow=never",
      "-c",
      "core.quotepath=false",
      "-c",
      "grep.column=false",
      "-c",
      "grep.lineNumber=true"
    ]
  end

  defp run_git_stream(git_exe, args, repo_info, delimiter, max_results, context, deadline) do
    remaining = Clock.remaining(context.clock, deadline)

    if remaining == 0 do
      {:error, :timeout}
    else
      with {:ok, launch} <- Executable.prepare(git_exe, args, ""),
           env = git_clean_env(repo_info, context, launch.env),
           {:ok, job} <-
             AB.Process.start(%{launch | env: env},
               env_mode: :clean,
               timeout: clamp_timeout(remaining),
               max_output_bytes: @max_git_output_bytes,
               format: :bytes,
               stdin: :close
             ) do
        collect_delimited(job, delimiter, max_results, context.clock, deadline, "", [], 0)
      end
    end
  end

  defp collect_delimited(job, delim, max_results, clock, deadline, buffer, acc, count) do
    remaining = Clock.remaining(clock, deadline)

    if remaining == 0 do
      _ = AB.Process.cancel(job)
      {:error, :timeout}
    else
      case AB.Process.next(job, min(remaining, @poll_slice_ms)) do
        {:ok, {:data, chunk}} ->
          case extract_records(buffer <> chunk, delim, max_results, acc, count) do
            {:more, next_buf, next_acc, next_count} ->
              collect_delimited(
                job,
                delim,
                max_results,
                clock,
                deadline,
                next_buf,
                next_acc,
                next_count
              )

            {:truncated, final_acc} ->
              _ = AB.Process.cancel(job)
              {:ok, 0, Enum.reverse(final_acc), true}
          end

        {:ok, {:exit, code}} ->
          {final_acc, truncated?} = flush_tail(buffer, max_results, acc, count)
          {:ok, code, Enum.reverse(final_acc), truncated?}

        {:error, reason} when reason in [:receive_timeout, :timeout] ->
          if Clock.remaining(clock, deadline) == 0 do
            _ = AB.Process.cancel(job)
            {:error, :timeout}
          else
            collect_delimited(job, delim, max_results, clock, deadline, buffer, acc, count)
          end

        {:error, :output_limit} ->
          {:ok, 0, Enum.reverse(acc), true}

        {:error, :deadline} ->
          {:error, :timeout}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp extract_records(data, delim, max_results, acc, count) do
    case :binary.split(data, delim) do
      [record, rest] ->
        if count >= max_results do
          {:truncated, acc}
        else
          extract_records(rest, delim, max_results, [record | acc], count + 1)
        end

      [incomplete] ->
        {:more, incomplete, acc, count}
    end
  end

  defp flush_tail("", _max_results, acc, _count), do: {acc, false}

  defp flush_tail(tail, max_results, acc, count) do
    if count >= max_results do
      {acc, true}
    else
      {[tail | acc], false}
    end
  end

  defp parse_nul_grep_record(record) do
    trimmed = String.trim_trailing(record, "\r")

    case :binary.split(trimmed, <<0>>) do
      [file, rest] ->
        case :binary.split(rest, <<0>>) do
          [line_str, text] ->
            case Integer.parse(line_str) do
              {line_num, ""} when line_num > 0 ->
                [%{"path" => file, "line" => line_num, "text" => text}]

              _other ->
                []
            end

          _other ->
            []
        end

      _other ->
        []
    end
  end

  # Redact whole files before returning git grep match lines so multiline
  # secrets (such as PEM private key blocks) cannot leak across match entries.
  defp redact_git_matches(matches, dir, context) do
    {redacted, _cache} =
      Enum.map_reduce(
        matches,
        %{},
        fn %{"path" => rel_path, "line" => line_num, "text" => text} = match, cache ->
          {file_lines, cache} = fetch_redacted_file(rel_path, dir, context, cache)

          safe_text =
            case file_lines do
              {:ok, raw_lines, redacted_lines}
              when line_num >= 1 and line_num <= tuple_size(raw_lines) and
                     line_num <= tuple_size(redacted_lines) ->
                raw_line = elem(raw_lines, line_num - 1)
                redacted_line = elem(redacted_lines, line_num - 1)

                if raw_line == text do
                  redacted_line
                else
                  Redact.replacement()
                end

              _other ->
                Redact.replacement()
            end

          {%{match | "text" => safe_text}, cache}
        end
      )

    redacted
  end

  defp fetch_redacted_file(rel_path, dir, context, cache) do
    case Map.fetch(cache, rel_path) do
      {:ok, cached} ->
        {cached, cache}

      :error ->
        full_path = Path.join(dir, rel_path)

        value =
          case PathGuard.read_bounded(full_path, @max_walk_file_bytes) do
            {:ok, bytes} ->
              if Lines.text_file?(bytes) do
                redacted = Lines.redact_preserving_lines(bytes, context)
                {:ok, split_indexed_lines(bytes), split_indexed_lines(redacted)}
              else
                :unavailable
              end

            {:error, _reason} ->
              :unavailable
          end

        {value, Map.put(cache, rel_path, value)}
    end
  end

  defp split_indexed_lines(text) do
    text
    |> String.split("\n")
    |> Enum.map(&String.trim_trailing(&1, "\r"))
    |> List.to_tuple()
  end

  # Bind git's index/object paths to the verified repository rather than
  # setting GIT_* selectors to empty strings (which git treats as invalid).
  defp git_clean_env(repo_info, context, target_env) do
    secrets = Context.credential_values(context)
    host_env = System.get_env()

    host_scrub =
      for {k, v} <- host_env,
          is_binary(k) and Regex.match?(@valid_env_key, k),
          not git_var_key?(k),
          sensitive_env_key?(k) or (is_binary(v) and contains_secret?(v, secrets)) do
        {k, ""}
      end

    git_overrides = %{
      "GIT_DIR" => repo_info.git_dir,
      "GIT_WORK_TREE" => repo_info.repo_root,
      "GIT_COMMON_DIR" => repo_info.common_dir,
      "GIT_INDEX_FILE" => repo_info.index_file,
      "GIT_OBJECT_DIRECTORY" => repo_info.objects_dir,
      "GIT_CONFIG_GLOBAL" => null_device(),
      "GIT_CONFIG_SYSTEM" => null_device(),
      "GIT_CONFIG_NOSYSTEM" => "1",
      "GIT_CONFIG_COUNT" => "0",
      "GIT_PAGER" => "cat",
      "GIT_TERMINAL_PROMPT" => "0"
    }

    base =
      Map.new(@proxy_vars ++ @credential_vars, fn k -> {k, ""} end)
      |> Map.merge(Map.new(host_scrub))
      |> Map.merge(git_overrides)
      |> Map.merge(Map.new(target_env))

    Enum.sort_by(base, &elem(&1, 0))
  end

  defp git_var_key?(key), do: String.starts_with?(String.downcase(key), "git_")

  defp sensitive_env_key?(key) do
    down = String.downcase(key)
    Enum.any?(@sensitive_substrings, &String.contains?(down, &1))
  end

  defp contains_secret?(_value, []), do: false
  defp contains_secret?(value, secrets), do: Enum.any?(secrets, &String.contains?(value, &1))

  defp not_a_git_repo_output?(records) do
    Enum.any?(records, fn line ->
      String.contains?(String.downcase(line), "not a git repository")
    end)
  end

  defp log_git_fallback(reason, detail, context) do
    raw = if is_binary(detail), do: detail, else: inspect(detail)

    safe_detail =
      raw
      |> Redact.redact_string(context)
      |> String.slice(0, 256)

    Logger.debug("Native search falling back to Elixir walker",
      rung: 8,
      component: :native_search,
      reason: reason,
      detail: safe_detail
    )
  end

  defp resolve_git_repo(dir), do: do_resolve_git_repo(dir, 0)

  defp do_resolve_git_repo(_dir, depth) when depth > 64, do: :none

  defp do_resolve_git_repo(dir, depth) do
    dot_git = Path.join(dir, ".git")

    case PathGuard.safe_stat(dot_git) do
      {:ok, %File.Stat{type: :directory}} ->
        {:ok,
         %{
           repo_root: dir,
           git_dir: dot_git,
           common_dir: dot_git,
           index_file: Path.join(dot_git, "index"),
           objects_dir: Path.join(dot_git, "objects")
         }}

      {:ok, %File.Stat{type: :regular}} ->
        case resolve_gitfile(dir, dot_git) do
          {:ok, repo_info} -> {:ok, repo_info}
          :error -> :none
        end

      _other ->
        parent = Path.dirname(dir)
        if parent == dir, do: :none, else: do_resolve_git_repo(parent, depth + 1)
    end
  end

  defp resolve_gitfile(repo_root, dot_git) do
    with {:ok, raw} <- PathGuard.read_bounded(dot_git, @max_gitfile_bytes),
         "gitdir:" <> rest <- String.trim(raw),
         target = String.trim(rest),
         false <- unc_path?(target),
         {:ok, git_dir} <- resolve_relative_or_abs(repo_root, target),
         false <- unc_path?(git_dir),
         {:ok, %File.Stat{type: :directory}} <- PathGuard.safe_stat(git_dir),
         {:ok, common_dir} <- resolve_common_dir(git_dir) do
      {:ok,
       %{
         repo_root: repo_root,
         git_dir: git_dir,
         common_dir: common_dir,
         index_file: Path.join(git_dir, "index"),
         objects_dir: Path.join(common_dir, "objects")
       }}
    else
      _other -> :error
    end
  end

  defp null_device do
    if AB.Platform.os_family() == :windows, do: "NUL", else: "/dev/null"
  end

  defp unc_path?(path) when is_binary(path) do
    String.starts_with?(path, "//") or String.starts_with?(path, "\\\\")
  end

  defp resolve_common_dir(git_dir) do
    commondir_file = Path.join(git_dir, "commondir")

    case PathGuard.read_bounded(commondir_file, @max_gitfile_bytes) do
      {:ok, raw} ->
        target = String.trim(raw)

        with false <- unc_path?(target),
             {:ok, common_dir} <- resolve_relative_or_abs(git_dir, target),
             false <- unc_path?(common_dir) do
          {:ok, common_dir}
        else
          _ -> :error
        end

      {:error, :enoent} ->
        {:ok, git_dir}

      _other ->
        :error
    end
  end

  defp resolve_relative_or_abs(base, path) do
    if Path.type(path) == :absolute do
      ABPath.normalize(path)
    else
      ABPath.normalize(Path.join(base, path))
    end
  end

  defp run_walker(dir, %{query: nil} = opts, context, deadline) do
    case cached_walk_files(dir, opts, context, deadline) do
      {:ok, files, truncated?} ->
        {:ok,
         %{
           "backend" => "walker",
           "mode" => "files",
           "path" => PathGuard.display_path(dir, context.worktree),
           "files" => Enum.take(files, opts.max_results),
           "truncated" => truncated? or length(files) > opts.max_results
         }}

      {:error, _reason} = error ->
        error
    end
  end

  defp run_walker(dir, %{query: query} = opts, context, deadline) do
    with {:ok, matcher, pre_matcher} <-
           compile_matchers(query, opts.fixed_strings?, opts.case_insensitive?),
         {:ok, files, walk_truncated?} <-
           cached_walk_searchable(dir, opts, context, deadline) do
      {matches, search_truncated?} =
        grep_files_fast(
          files,
          matcher,
          pre_matcher,
          opts.max_results,
          context,
          deadline
        )

      {:ok,
       %{
         "backend" => "walker",
         "mode" => "grep",
         "path" => PathGuard.display_path(dir, context.worktree),
         "matches" => matches,
         "truncated" => walk_truncated? or search_truncated?
       }}
    end
  end

  defp cached_walk_files(dir, opts, context, deadline) do
    ensure_dir_cache()
    key = {:files, dir, opts.max_walk_entries}
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@dir_cache_table, key) do
      [{^key, files, truncated?, expires_at}] when expires_at > now ->
        {:ok, files, truncated?}

      _ ->
        ignore_rules = load_ignore_rules(dir)

        state = %{
          clock: context.clock,
          deadline: deadline,
          max_results: opts.max_walk_entries,
          max_walk_entries: opts.max_walk_entries,
          ignore_rules: ignore_rules,
          visited: 0,
          results: [],
          result_count: 0,
          truncated?: false
        }

        with {:ok, final_state} <- walk_files(dir, "", 0, state) do
          files = Enum.reverse(final_state.results)
          put_dir_cache(key, files, final_state.truncated?, now + @dir_cache_ttl_ms)
          {:ok, files, final_state.truncated?}
        end
    end
  end

  defp cached_walk_searchable(dir, opts, context, deadline) do
    ensure_dir_cache()
    key = {:searchable, dir, opts.max_walk_entries}
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@dir_cache_table, key) do
      [{^key, files, truncated?, expires_at}] when expires_at > now ->
        {:ok, files, truncated?}

      _ ->
        ignore_rules = load_ignore_rules(dir)

        collect_state = %{
          clock: context.clock,
          deadline: deadline,
          max_results: opts.max_walk_entries,
          max_walk_entries: opts.max_walk_entries,
          ignore_rules: ignore_rules,
          visited: 0,
          results: [],
          result_count: 0,
          truncated?: false
        }

        with {:ok, %{results: files_rev, truncated?: walk_truncated?}} <-
               walk_searchable_files(dir, "", 0, collect_state) do
          files = Enum.reverse(files_rev)
          put_dir_cache(key, files, walk_truncated?, now + @dir_cache_ttl_ms)
          {:ok, files, walk_truncated?}
        end
    end
  end

  defp ensure_dir_cache do
    if :ets.whereis(@dir_cache_table) == :undefined do
      try do
        :ets.new(@dir_cache_table, [:named_table, :public, :set, {:read_concurrency, true}])
      rescue
        ArgumentError -> :ok
      end
    end

    :ok
  end

  defp put_dir_cache(key, files, truncated?, expires_at) do
    if :ets.info(@dir_cache_table, :size) >= @dir_cache_max_entries do
      :ets.delete_all_objects(@dir_cache_table)
    end

    :ets.insert(@dir_cache_table, {key, files, truncated?, expires_at})
  rescue
    ArgumentError -> :ok
  end

  defp load_ignore_rules(dir) do
    case resolve_git_repo(dir) do
      {:ok, %{repo_root: root}} when root != dir ->
        Gitignore.merge(Gitignore.load(root), Gitignore.load(dir))

      {:ok, %{repo_root: root}} ->
        Gitignore.load(root)

      :none ->
        Gitignore.load(dir)
    end
  end

  defp compile_matchers(query, true, false) do
    pattern = :binary.compile_pattern(query)
    pre = fn bytes -> :binary.match(bytes, pattern) != :nomatch end
    line_matcher = fn line -> :binary.match(line, pattern) != :nomatch end
    {:ok, line_matcher, pre}
  end

  defp compile_matchers(query, true, true) do
    case :re.compile(Regex.escape(query), [:caseless, :unicode]) do
      {:ok, mp} ->
        pre = fn bytes -> :re.run(bytes, mp, [{:capture, :none}]) == :match end
        line_matcher = fn line -> :re.run(line, mp, [{:capture, :none}]) == :match end
        {:ok, line_matcher, pre}

      {:error, _} ->
        needle = String.downcase(query)
        pre = fn bytes -> String.contains?(String.downcase(bytes), needle) end
        line_matcher = pre
        {:ok, line_matcher, pre}
    end
  end

  defp compile_matchers(query, false, case_insensitive?) do
    opts = if case_insensitive?, do: [:caseless, :unicode], else: [:unicode]

    case :re.compile(query, opts) do
      {:ok, mp} ->
        pre = fn bytes -> :re.run(bytes, mp, [{:capture, :none}]) == :match end
        line_matcher = fn line -> :re.run(line, mp, [{:capture, :none}]) == :match end
        {:ok, line_matcher, pre}

      {:error, _reason} ->
        {:error, :invalid_pattern}
    end
  end

  defp walk_searchable_files(_dir, _rel, depth, state) when depth > @max_walk_depth do
    {:ok, %{state | truncated?: true}}
  end

  defp walk_searchable_files(dir, rel_prefix, depth, state) do
    cond do
      Clock.remaining(state.clock, state.deadline) == 0 ->
        {:error, :timeout}

      state.visited >= state.max_walk_entries ->
        {:ok, %{state | truncated?: true}}

      true ->
        case bounded_ls(dir, state.max_walk_entries - state.visited) do
          {:ok, entries, dir_truncated?} ->
            state = if dir_truncated?, do: %{state | truncated?: true}, else: state
            walk_searchable_entries(dir, rel_prefix, entries, depth, state)

          {:error, _reason} ->
            {:ok, state}
        end
    end
  end

  defp walk_searchable_entries(dir, rel_prefix, entries, depth, state)
       when depth <= 5 and length(entries) >= 8 do
    remaining = max(Clock.remaining(state.clock, state.deadline), 1)
    concurrency = max(System.schedulers_online() * 2, 8)
    per_branch_budget = max(div(state.max_walk_entries - state.visited, 2), 64)

    entries
    |> Task.async_stream(
      fn entry ->
        branch_state = %{
          state
          | visited: 0,
            results: [],
            result_count: 0,
            truncated?: false,
            max_walk_entries: per_branch_budget
        }

        walk_searchable_entry(dir, rel_prefix, entry, depth, branch_state)
      end,
      max_concurrency: concurrency,
      ordered: true,
      timeout: remaining,
      on_timeout: :kill_task
    )
    |> Enum.reduce_while({:ok, state}, fn
      {:ok, {:cont, {:ok, sub}}}, {:ok, acc} ->
        merged = %{
          acc
          | visited: acc.visited + sub.visited,
            results: sub.results ++ acc.results,
            result_count: acc.result_count + sub.result_count,
            truncated?: acc.truncated? or sub.truncated?
        }

        if merged.visited >= merged.max_walk_entries do
          {:halt, {:ok, %{merged | truncated?: true}}}
        else
          {:cont, {:ok, merged}}
        end

      {:ok, {:halt, {:ok, sub}}}, {:ok, acc} ->
        {:halt,
         {:ok,
          %{
            acc
            | visited: acc.visited + sub.visited,
              results: sub.results ++ acc.results,
              result_count: acc.result_count + sub.result_count,
              truncated?: true
          }}}

      {:ok, {:halt, {:error, reason}}}, _acc ->
        {:halt, {:error, reason}}

      {:exit, _reason}, {:ok, acc} ->
        {:halt, {:ok, %{acc | truncated?: true}}}
    end)
  end

  defp walk_searchable_entries(dir, rel_prefix, entries, depth, state) do
    Enum.reduce_while(entries, {:ok, state}, fn entry, {:ok, acc} ->
      walk_searchable_entry(dir, rel_prefix, entry, depth, acc)
    end)
  end

  defp walk_searchable_entry(dir, rel_prefix, entry, depth, state) do
    cond do
      MapSet.member?(@always_skip_dirs, entry) ->
        {:cont, {:ok, state}}

      Clock.remaining(state.clock, state.deadline) == 0 ->
        {:halt, {:error, :timeout}}

      state.visited >= state.max_walk_entries ->
        {:halt, {:ok, %{state | truncated?: true}}}

      true ->
        full_path = Path.join(dir, entry)
        rel_path = if rel_prefix == "", do: entry, else: rel_prefix <> "/" <> entry
        next_state = %{state | visited: state.visited + 1}

        case fast_lstat(full_path) do
          {:ok, %File.Stat{type: :symlink}} ->
            {:cont, {:ok, next_state}}

          {:ok, %File.Stat{type: :directory}} ->
            if Gitignore.ignored?(state.ignore_rules, rel_path, true) do
              {:cont, {:ok, next_state}}
            else
              case walk_searchable_files(full_path, rel_path, depth + 1, next_state) do
                {:ok, sub_state} -> {:cont, {:ok, sub_state}}
                {:error, _reason} = error -> {:halt, error}
              end
            end

          {:ok, %File.Stat{type: :regular, size: size}}
          when size > 0 and size <= @max_walk_file_bytes ->
            ext = entry |> Path.extname() |> String.downcase()

            if MapSet.member?(@binary_extensions, ext) or
                 Gitignore.ignored?(state.ignore_rules, rel_path, false) do
              {:cont, {:ok, next_state}}
            else
              updated = %{
                next_state
                | results: [{full_path, rel_path} | next_state.results],
                  result_count: next_state.result_count + 1
              }

              {:cont, {:ok, updated}}
            end

          _other ->
            {:cont, {:ok, next_state}}
        end
    end
  end

  defp grep_files_fast(files, matcher, pre_matcher, max_results, context, deadline)
       when length(files) <= 16 do
    {matches_rev, _count, truncated?} =
      Enum.reduce_while(files, {[], 0, false}, fn {full_path, rel_path}, {acc, count, _trunc} ->
        if Clock.remaining(context.clock, deadline) == 0 or count >= max_results do
          {:halt, {acc, count, true}}
        else
          file_matches =
            grep_single_cached(
              full_path,
              rel_path,
              matcher,
              pre_matcher,
              max_results - count,
              context
            )

          new_count = count + length(file_matches)

          if new_count >= max_results do
            {:halt, {Enum.reverse(file_matches) ++ acc, new_count, true}}
          else
            {:cont, {Enum.reverse(file_matches) ++ acc, new_count, false}}
          end
        end
      end)

    {Enum.reverse(matches_rev), truncated?}
  end

  defp grep_files_fast(files, matcher, pre_matcher, max_results, context, deadline) do
    remaining = max(Clock.remaining(context.clock, deadline), 1)
    concurrency = max(System.schedulers_online(), 2)

    files
    |> Task.async_stream(
      fn {full_path, rel_path} ->
        grep_single_cached(full_path, rel_path, matcher, pre_matcher, max_results, context)
      end,
      max_concurrency: concurrency,
      ordered: true,
      timeout: remaining,
      on_timeout: :kill_task
    )
    |> Enum.reduce_while({[], 0, false}, fn
      {:ok, []}, acc ->
        {:cont, acc}

      {:ok, file_matches}, {acc, count, _trunc} ->
        room = max_results - count

        if length(file_matches) >= room do
          taken = Enum.take(file_matches, room)
          {:halt, {Enum.reverse(taken) ++ acc, max_results, true}}
        else
          {:cont, {Enum.reverse(file_matches) ++ acc, count + length(file_matches), false}}
        end

      {:exit, _reason}, {acc, count, _trunc} ->
        {:halt, {acc, count, true}}
    end)
    |> then(fn {matches_rev, _count, truncated?} -> {Enum.reverse(matches_rev), truncated?} end)
  end

  defp grep_single_cached(full_path, rel_path, matcher, pre_matcher, limit, context) do
    case FileCache.read_bounded(full_path, @max_walk_file_bytes) do
      {:ok, bytes} ->
        if Lines.text_file?(bytes) and pre_matcher.(bytes) do
          redacted =
            case FileCache.read_redacted_text(full_path, @max_walk_file_bytes, context) do
              {:ok, text} -> text
              _ -> Lines.redact_preserving_lines(bytes, context)
            end

          redacted
          |> :binary.split("\n", [:global])
          |> Enum.with_index(1)
          |> Enum.reduce_while({[], 0}, fn {raw_line, line_num}, {acc, count} ->
            cond do
              count >= limit ->
                {:halt, {acc, count}}

              matcher.(raw_line) ->
                body = String.trim_trailing(raw_line, "\r")
                match = %{"path" => rel_path, "line" => line_num, "text" => body}
                {:cont, {[match | acc], count + 1}}

              true ->
                {:cont, {acc, count}}
            end
          end)
          |> elem(0)
          |> Enum.reverse()
        else
          []
        end

      {:error, _reason} ->
        []
    end
  end

  defp run_single_file_search(file_path, opts, context, deadline) do
    with {:ok, matcher} <-
           compile_matcher(opts.query, opts.fixed_strings?, opts.case_insensitive?) do
      display = PathGuard.display_path(file_path, context.worktree)

      state = %{
        matcher: matcher,
        context: context,
        clock: context.clock,
        deadline: deadline,
        max_results: opts.max_results,
        max_walk_entries: 1,
        visited: 1,
        result_count: 0,
        truncated?: false,
        results: []
      }

      final_state = grep_file(file_path, display, state)

      {:ok,
       %{
         "backend" => "walker",
         "mode" => "grep",
         "path" => display,
         "matches" => Enum.reverse(final_state.results),
         "truncated" => final_state.truncated?
       }}
    end
  end

  defp compile_matcher(query, true, case_insensitive?) do
    needle = if case_insensitive?, do: String.downcase(query), else: query

    matcher =
      if case_insensitive? do
        fn line -> String.contains?(String.downcase(line), needle) end
      else
        fn line -> String.contains?(line, needle) end
      end

    {:ok, matcher}
  end

  defp compile_matcher(query, false, case_insensitive?) do
    opts = if case_insensitive?, do: [:caseless, :unicode], else: [:unicode]

    case Regex.compile(query, opts) do
      {:ok, regex} -> {:ok, fn line -> Regex.match?(regex, line) end}
      {:error, _reason} -> {:error, :invalid_pattern}
    end
  end

  defp walk_files(_dir, _rel, depth, state) when depth > @max_walk_depth do
    {:ok, %{state | truncated?: true}}
  end

  defp walk_files(dir, rel_prefix, depth, state) do
    cond do
      Clock.remaining(state.clock, state.deadline) == 0 ->
        {:error, :timeout}

      state.result_count >= state.max_results or state.visited >= state.max_walk_entries ->
        {:ok, %{state | truncated?: true}}

      true ->
        case bounded_ls(dir, state.max_walk_entries - state.visited) do
          {:ok, entries, dir_truncated?} ->
            state = if dir_truncated?, do: %{state | truncated?: true}, else: state
            walk_file_entries(dir, rel_prefix, entries, depth, state)

          {:error, _reason} ->
            {:ok, state}
        end
    end
  end

  defp walk_file_entries(dir, rel_prefix, entries, depth, state)
       when depth <= 5 and length(entries) >= 8 do
    remaining = max(Clock.remaining(state.clock, state.deadline), 1)
    concurrency = max(System.schedulers_online() * 2, 8)
    per_branch_budget = max(div(state.max_walk_entries - state.visited, 2), 64)

    entries
    |> Task.async_stream(
      fn entry ->
        branch_state = %{
          state
          | visited: 0,
            results: [],
            result_count: 0,
            truncated?: false,
            max_walk_entries: per_branch_budget
        }

        walk_file_entry(dir, rel_prefix, entry, depth, branch_state)
      end,
      max_concurrency: concurrency,
      ordered: true,
      timeout: remaining,
      on_timeout: :kill_task
    )
    |> Enum.reduce_while({:ok, state}, fn
      {:ok, {:cont, {:ok, sub}}}, {:ok, acc} ->
        merged = %{
          acc
          | visited: acc.visited + sub.visited,
            results: sub.results ++ acc.results,
            result_count: acc.result_count + sub.result_count,
            truncated?: acc.truncated? or sub.truncated?
        }

        if merged.result_count >= merged.max_results or
             merged.visited >= merged.max_walk_entries do
          {:halt, {:ok, %{merged | truncated?: true}}}
        else
          {:cont, {:ok, merged}}
        end

      {:ok, {:halt, {:ok, sub}}}, {:ok, acc} ->
        {:halt,
         {:ok,
          %{
            acc
            | visited: acc.visited + sub.visited,
              results: sub.results ++ acc.results,
              result_count: acc.result_count + sub.result_count,
              truncated?: true
          }}}

      {:ok, {:halt, {:error, reason}}}, _acc ->
        {:halt, {:error, reason}}

      {:exit, _reason}, {:ok, acc} ->
        {:halt, {:ok, %{acc | truncated?: true}}}
    end)
  end

  defp walk_file_entries(dir, rel_prefix, entries, depth, state) do
    Enum.reduce_while(entries, {:ok, state}, fn entry, {:ok, acc} ->
      walk_file_entry(dir, rel_prefix, entry, depth, acc)
    end)
  end

  defp walk_file_entry(dir, rel_prefix, entry, depth, state) do
    cond do
      MapSet.member?(@always_skip_dirs, entry) ->
        {:cont, {:ok, state}}

      Clock.remaining(state.clock, state.deadline) == 0 ->
        {:halt, {:error, :timeout}}

      state.visited >= state.max_walk_entries ->
        {:halt, {:ok, %{state | truncated?: true}}}

      state.result_count >= state.max_results ->
        {:halt, {:ok, %{state | truncated?: true}}}

      true ->
        full_path = Path.join(dir, entry)
        rel_path = if rel_prefix == "", do: entry, else: rel_prefix <> "/" <> entry
        next_state = %{state | visited: state.visited + 1}

        case fast_lstat(full_path) do
          {:ok, %File.Stat{type: :symlink}} ->
            {:cont, {:ok, next_state}}

          {:ok, %File.Stat{type: :directory}} ->
            if Gitignore.ignored?(Map.get(state, :ignore_rules, []), rel_path, true) do
              {:cont, {:ok, next_state}}
            else
              case walk_files(full_path, rel_path, depth + 1, next_state) do
                {:ok, sub_state} -> {:cont, {:ok, sub_state}}
                {:error, _reason} = error -> {:halt, error}
              end
            end

          {:ok, %File.Stat{type: :regular}} ->
            if Gitignore.ignored?(Map.get(state, :ignore_rules, []), rel_path, false) do
              {:cont, {:ok, next_state}}
            else
              updated = %{
                next_state
                | results: [rel_path | next_state.results],
                  result_count: next_state.result_count + 1
              }

              {:cont, {:ok, updated}}
            end

          _other ->
            {:cont, {:ok, next_state}}
        end
    end
  end

  # OTP's :file.list_dir/1 is the only pure-BEAM directory listing primitive;
  # cap entries to the remaining walk budget before sorting or statting.
  defp bounded_ls(_dir, budget) when budget <= 0, do: {:ok, [], true}

  defp bounded_ls(dir, budget) do
    case File.ls(dir) do
      {:ok, entries} ->
        taken = Enum.take(entries, budget + 1)

        if length(taken) > budget do
          {:ok, taken |> Enum.take(budget) |> Enum.sort(), true}
        else
          {:ok, Enum.sort(taken), false}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp grep_file(full_path, rel_path, state) do
    case FileCache.read_bounded(full_path, @max_walk_file_bytes) do
      {:ok, bytes} ->
        if Lines.text_file?(bytes) do
          bytes
          |> Lines.redact_preserving_lines(state.context)
          |> Lines.split_lines()
          |> Enum.with_index(1)
          |> Enum.reduce_while(state, fn {{body, _ending}, line_num}, acc ->
            cond do
              acc.result_count >= acc.max_results ->
                {:halt, %{acc | truncated?: true}}

              acc.matcher.(body) ->
                match = %{"path" => rel_path, "line" => line_num, "text" => body}

                {:cont,
                 %{
                   acc
                   | results: [match | acc.results],
                     result_count: acc.result_count + 1
                 }}

              true ->
                {:cont, acc}
            end
          end)
        else
          state
        end

      {:error, _reason} ->
        state
    end
  end

  defp fast_lstat(path) do
    case File.lstat(path) do
      {:error, reason} when reason in [:eacces, :ebusy] -> PathGuard.safe_lstat(path)
      other -> other
    end
  end

  defp check_deadline(clock, deadline) do
    if Clock.remaining(clock, deadline) > 0, do: :ok, else: {:error, :timeout}
  end

  defp clamp_timeout(ms) when ms < 1, do: 1
  defp clamp_timeout(ms) when ms > 3_600_000, do: 3_600_000
  defp clamp_timeout(ms), do: ms
end
