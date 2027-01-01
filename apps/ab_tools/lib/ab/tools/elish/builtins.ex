defmodule AB.Tools.Elish.Builtins do
  @moduledoc """
  Pure-Elixir in-process builtin commands and streaming pipeline executor for
  `AB.Tools.Elish`.

  Reuses `AB.Tools.FileCache`, `AB.Tools.Native.{Search, PathGuard, Outline, Diff, Digest, Lines}`,
  `AB.Platform.Files`, Elixir's `JSON`, and OTP's `:re` / `:binary.match` so
  common file, search, and text pipelines run in-memory across BEAM schedulers
  with zero child-process overhead and zero code duplication.
  """

  alias AB.Observe.Clock
  alias AB.Platform.Files
  alias AB.Tools.{Context, FileCache}
  alias AB.Tools.Elish.Parser
  alias AB.Tools.Native.{Diff, Digest, Outline, PathGuard, Search}

  @max_file_bytes 16 * 1024 * 1024
  @max_in_memory_line_transform_bytes 512 * 1024
  @max_grep_output_bytes 512 * 1024
  @max_xargs_concurrency min(System.schedulers_online() * 2, 16)
  @chunk_workers max(System.schedulers_online(), 4)

  @builtin_names MapSet.new([
                   "pwd",
                   "Get-Location",
                   "echo",
                   "Write-Output",
                   "printf",
                   "true",
                   "false",
                   "basename",
                   "dirname",
                   "cat",
                   "head",
                   "tail",
                   "wc",
                   "ls",
                   "stat",
                   "nl",
                   "slice",
                   "outline",
                   "diff",
                   "compact",
                   "digest",
                   "rg",
                   "grep",
                   "fd",
                   "find",
                   "sort",
                   "uniq",
                   "cut",
                   "tr",
                   "sed",
                   "jq",
                   "xargs",
                   "tee",
                   "mkdir",
                   "rm",
                   "cp",
                   "mv",
                   "fetch"
                 ])

  @doc "Returns `true` if `cmd` is a supported in-process builtin."
  @spec builtin?(String.t()) :: boolean()
  def builtin?(cmd) when is_binary(cmd), do: MapSet.member?(@builtin_names, cmd)

  @doc """
  Returns `true` if every command in a parsed chain is a supported in-process
  builtin (respecting whether `:fetch_fn` is provided for `fetch`).
  """
  @spec all_builtins?(Parser.parsed(), keyword()) :: boolean()
  def all_builtins?({:chain, steps}, opts \\ []) do
    has_fetch? = is_function(Keyword.get(opts, :fetch_fn), 2)

    Enum.all?(steps, fn {_op, pipeline} ->
      Enum.all?(pipeline, fn %{argv: [cmd | rest]} ->
        cond do
          cmd == "fetch" -> has_fetch?
          cmd == "xargs" -> xargs_target_builtin?(rest, has_fetch?)
          true -> MapSet.member?(@builtin_names, cmd)
        end
      end)
    end)
  end

  defp xargs_target_builtin?(args, has_fetch?) do
    case parse_xargs_args(args) do
      {:ok, %{cmd: [target | _]}} ->
        if target == "fetch", do: has_fetch?, else: MapSet.member?(@builtin_names, target)

      _ ->
        false
    end
  end

  @doc """
  Executes a parsed chain of pure-Elixir builtins in `cwd`.

  Returns `{:ok, %{exit_code: integer(), output: binary()}}` or `:fallback`
  if any stage hits an unsupported flag or edge case.
  """
  @spec execute_chain(Parser.parsed(), String.t(), Context.t(), integer(), keyword()) ::
          {:ok, %{exit_code: integer(), output: binary()}} | {:error, term()} | :fallback
  def execute_chain({:chain, steps}, cwd, %Context{} = context, deadline, opts \\ []) do
    if all_builtins?({:chain, steps}, opts) do
      run_steps(steps, cwd, context, deadline, opts, 0, [])
    else
      :fallback
    end
  end

  defp run_steps([], _cwd, _ctx, _deadline, _opts, last_code, out_acc) do
    {:ok, %{exit_code: last_code, output: IO.iodata_to_binary(Enum.reverse(out_acc))}}
  end

  defp run_steps([{op, pipeline} | rest], cwd, ctx, deadline, opts, last_code, out_acc) do
    run? =
      case op do
        :start -> true
        :seq -> true
        :and -> last_code == 0
        :or -> last_code != 0
      end

    if run? do
      if Clock.remaining(ctx.clock, deadline) <= 0 do
        {:error, :timeout}
      else
        case run_pipeline(pipeline, nil, cwd, ctx, deadline, opts) do
          {:ok, %{exit_code: code, output: out}} ->
            run_steps(rest, cwd, ctx, deadline, opts, code, [out | out_acc])

          :fallback ->
            :fallback

          {:error, _} = err ->
            err
        end
      end
    else
      run_steps(rest, cwd, ctx, deadline, opts, last_code, out_acc)
    end
  end

  defp run_pipeline([], stdin, _cwd, _ctx, _deadline, _opts) do
    {:ok, %{exit_code: 0, output: stdin || ""}}
  end

  defp run_pipeline(
         [%{argv: [cmd | args], redirects: redirs} | rest],
         stdin,
         cwd,
         ctx,
         deadline,
         opts
       ) do
    case run_command(cmd, args, stdin, cwd, ctx, deadline, opts) do
      {:ok, %{exit_code: code, output: out}} ->
        with {:ok, out_after_redir} <- apply_redirects(out, redirs, cwd, ctx) do
          case rest do
            [] -> {:ok, %{exit_code: code, output: out_after_redir}}
            _ -> run_pipeline(rest, out_after_redir, cwd, ctx, deadline, opts)
          end
        end

      :fallback ->
        :fallback

      {:error, _} = err ->
        err
    end
  end

  defp apply_redirects(out, [], _cwd, _ctx), do: {:ok, out}

  defp apply_redirects(out, [redir | rest], cwd, ctx) do
    case redir do
      :stderr_to_stdout ->
        apply_redirects(out, rest, cwd, ctx)

      :stderr_null ->
        apply_redirects(out, rest, cwd, ctx)

      {:stdout_write, "/dev/null"} ->
        apply_redirects("", rest, cwd, ctx)

      {:stdout_append, "/dev/null"} ->
        apply_redirects("", rest, cwd, ctx)

      {:stdout_write, target} ->
        with {:ok, path} <- resolve_write_path(target, cwd, ctx),
             normalized = preserve_existing_line_endings(path, out),
             {:ok, _} <- Files.write(path, normalized) do
          FileCache.invalidate(path)
          apply_redirects("", rest, cwd, ctx)
        end

      {:stdout_append, target} ->
        with {:ok, path} <- resolve_write_path(target, cwd, ctx),
             {:ok, existing} <- read_for_append(path),
             normalized = preserve_existing_line_endings(path, existing <> out),
             {:ok, _} <- Files.write(path, normalized) do
          FileCache.invalidate(path)
          apply_redirects("", rest, cwd, ctx)
        end
    end
  end

  defp read_for_append(path) do
    case File.read(path) do
      {:ok, b} -> {:ok, b}
      {:error, :enoent} -> {:ok, ""}
      {:error, reason} -> {:error, reason}
    end
  end

  defp preserve_existing_line_endings(path, content) when is_binary(content) do
    case File.read(path) do
      {:ok, existing} ->
        eol = AB.Tools.Native.Lines.detect_line_ending(existing)
        lf = String.replace(content, "\r\n", "\n")
        if eol == :crlf, do: String.replace(lf, "\n", "\r\n"), else: lf

      {:error, _} ->
        content
    end
  end

  # --- Individual Builtins ---

  defp run_command(cmd, _args, _stdin, cwd, _ctx, _deadline, _opts)
       when cmd in ["pwd", "Get-Location"] do
    ok(cwd <> "\n")
  end

  defp run_command("true", _args, _stdin, _cwd, _ctx, _deadline, _opts), do: ok("")

  defp run_command("false", _args, _stdin, _cwd, _ctx, _deadline, _opts),
    do: {:ok, %{exit_code: 1, output: ""}}

  defp run_command(cmd, args, _stdin, _cwd, _ctx, _deadline, _opts)
       when cmd in ["echo", "Write-Output"] do
    case args do
      ["-n" | rest] -> ok(Enum.join(rest, " "))
      _ -> ok(Enum.join(args, " ") <> "\n")
    end
  end

  defp run_command("printf", [fmt | rest], _stdin, _cwd, _ctx, _deadline, _opts) do
    rendered = render_printf(fmt, rest)
    ok(rendered)
  end

  defp run_command("printf", [], _stdin, _cwd, _ctx, _deadline, _opts), do: ok("")

  defp run_command("basename", [path | rest], _stdin, _cwd, _ctx, _deadline, _opts) do
    base = Path.basename(Parser.normalize_path(path))

    result =
      case rest do
        [suffix | _] -> String.trim_trailing(base, suffix)
        _ -> base
      end

    ok(result <> "\n")
  end

  defp run_command("dirname", [path | _], _stdin, _cwd, _ctx, _deadline, _opts) do
    ok(Path.dirname(Parser.normalize_path(path)) <> "\n")
  end

  defp run_command("cat", args, stdin, cwd, ctx, _deadline, _opts) do
    {flags, files} = split_flags(args, MapSet.new(["-n"]))
    number? = MapSet.member?(flags, "-n")

    cond do
      files == [] and is_binary(stdin) ->
        ok(maybe_number_lines(stdin, number?))

      files == [] ->
        ok("")

      true ->
        with {:ok, chunks} <- read_files_in_order(files, cwd, ctx) do
          ok(maybe_number_lines(IO.iodata_to_binary(chunks), number?))
        end
    end
  end

  defp run_command("head", args, stdin, cwd, ctx, _deadline, _opts) do
    with {:ok, n, files} <- parse_head_tail_args(args, 10) do
      apply_line_window(files, stdin, cwd, ctx, fn text ->
        take_head_lines(text, n)
      end)
    end
  end

  defp run_command("tail", args, stdin, cwd, ctx, _deadline, _opts) do
    with {:ok, n, files} <- parse_head_tail_args(args, 10) do
      apply_line_window(files, stdin, cwd, ctx, fn text ->
        take_tail_lines(text, n)
      end)
    end
  end

  defp run_command("wc", args, stdin, cwd, ctx, _deadline, _opts) do
    {flags, files} = split_flags(args, MapSet.new(["-l", "-w", "-c", "-m"]))
    mode = if MapSet.size(flags) == 0, do: :all, else: flags

    cond do
      files == [] and is_binary(stdin) ->
        ok(format_wc_row(wc_counts(stdin), mode, nil) <> "\n")

      files == [] ->
        ok(format_wc_row({0, 0, 0}, mode, nil) <> "\n")

      true ->
        read_wc_file = fn f, now ->
          if safe_rel_path?(f) do
            full = Path.join(cwd, f)
            fast_ets_read(full, @max_file_bytes, now)
          else
            read_text_or_raw(f, cwd, ctx)
          end
        end

        rows_res =
          if length(files) >= 8 do
            chunk_size = max(div(length(files) + @chunk_workers - 1, @chunk_workers), 1)

            files
            |> Enum.chunk_every(chunk_size)
            |> Task.async_stream(
              fn chunk ->
                now = System.monotonic_time(:millisecond)

                Enum.reduce_while(chunk, {:ok, []}, fn f, {:ok, acc} ->
                  case read_wc_file.(f, now) do
                    {:ok, bin} -> {:cont, {:ok, [{wc_counts(bin, mode), f} | acc]}}
                    {:error, r} -> {:halt, {:error, r}}
                  end
                end)
                |> case do
                  {:ok, rev} -> {:ok, Enum.reverse(rev)}
                  err -> err
                end
              end,
              max_concurrency: @chunk_workers,
              ordered: true,
              timeout: 15_000
            )
            |> Enum.reduce_while({:ok, []}, fn
              {:ok, {:ok, chunk_rows}}, {:ok, acc} -> {:cont, {:ok, acc ++ chunk_rows}}
              {:ok, {:error, r}}, _ -> {:halt, {:error, r}}
              {:exit, r}, _ -> {:halt, {:error, r}}
            end)
          else
            now = System.monotonic_time(:millisecond)

            Enum.reduce_while(files, {:ok, []}, fn f, {:ok, acc} ->
              case read_wc_file.(f, now) do
                {:ok, bin} -> {:cont, {:ok, [{wc_counts(bin, mode), f} | acc]}}
                {:error, r} -> {:halt, {:error, r}}
              end
            end)
            |> case do
              {:ok, rev} -> {:ok, Enum.reverse(rev)}
              err -> err
            end
          end

        with {:ok, rows} <- rows_res do
          lines = Enum.map(rows, fn {counts, f} -> format_wc_row(counts, mode, f) end)

          lines =
            if length(rows) > 1 do
              total =
                Enum.reduce(rows, {0, 0, 0}, fn {{l, w, c}, _}, {tl, tw, tc} ->
                  {tl + l, tw + w, tc + c}
                end)

              lines ++ [format_wc_row(total, mode, "total")]
            else
              lines
            end

          ok(Enum.join(lines, "\n") <> "\n")
        end
    end
  end

  defp run_command("ls", args, _stdin, cwd, ctx, _deadline, _opts) do
    {flags, paths} = split_flags(args, MapSet.new(["-1", "-a", "-A", "-l", "-la", "-al"]))

    show_all? =
      MapSet.member?(flags, "-a") or MapSet.member?(flags, "-A") or MapSet.member?(flags, "-la") or
        MapSet.member?(flags, "-al")

    long? =
      MapSet.member?(flags, "-l") or MapSet.member?(flags, "-la") or MapSet.member?(flags, "-al")

    target = List.first(paths) || "."

    with {:ok, resolved} <- resolve_existing_path(target, cwd, ctx) do
      if File.dir?(resolved) do
        case File.ls(resolved) do
          {:ok, entries} ->
            filtered =
              entries
              |> Enum.reject(fn name -> not show_all? and String.starts_with?(name, ".") end)
              |> Enum.sort()

            rendered =
              if long? do
                Enum.map(filtered, fn name ->
                  full = Path.join(resolved, name)

                  case File.stat(full, time: :posix) do
                    {:ok, %{type: type, size: size}} ->
                      tag = if type == :directory, do: "d", else: "-"
                      "#{tag} #{String.pad_leading(Integer.to_string(size), 10)} #{name}"

                    _ ->
                      "?          0 #{name}"
                  end
                end)
              else
                filtered
              end

            ok(if(rendered == [], do: "", else: Enum.join(rendered, "\n") <> "\n"))

          {:error, reason} ->
            {:ok, %{exit_code: 1, output: "ls: #{target}: #{inspect(reason)}\n"}}
        end
      else
        ok(Path.basename(resolved) <> "\n")
      end
    end
  end

  defp run_command("stat", args, _stdin, cwd, ctx, _deadline, _opts) do
    paths = Enum.reject(args, &String.starts_with?(&1, "-"))

    if paths == [] do
      :fallback
    else
      lines =
        Enum.map(paths, fn p ->
          case resolve_existing_path(p, cwd, ctx) do
            {:ok, full} ->
              case File.stat(full, time: :posix) do
                {:ok, %{type: type, size: size, mtime: mtime}} ->
                  "#{p}: type=#{type} size=#{size} mtime=#{mtime}"

                {:error, r} ->
                  "#{p}: error=#{inspect(r)}"
              end

            {:error, r} ->
              "#{p}: error=#{inspect(r)}"
          end
        end)

      ok(Enum.join(lines, "\n") <> "\n")
    end
  end

  defp run_command("nl", args, stdin, cwd, ctx, _deadline, _opts) do
    files = Enum.reject(args, &String.starts_with?(&1, "-"))

    cond do
      files == [] and is_binary(stdin) ->
        ok(maybe_number_lines(stdin, true))

      files != [] ->
        with {:ok, chunks} <- read_files_in_order(files, cwd, ctx) do
          ok(maybe_number_lines(IO.iodata_to_binary(chunks), true))
        end

      true ->
        ok("")
    end
  end

  defp run_command("slice", args, _stdin, cwd, ctx, _deadline, _opts) do
    if args == [] do
      :fallback
    else
      now = System.monotonic_time(:millisecond)

      rendered =
        Enum.reduce_while(args, {:ok, []}, fn spec, {:ok, acc} ->
          case parse_slice_spec(spec) do
            {:ok, file, start_line, end_line} ->
              read_res =
                if safe_rel_path?(file) do
                  fast_ets_read(Path.join(cwd, file), @max_file_bytes, now)
                else
                  read_text_or_raw(file, cwd, ctx)
                end

              case read_res do
                {:ok, text} ->
                  lines = String.split(text, "\n")
                  total = length(lines)
                  s = max(start_line, 1)
                  e = min(end_line, total)

                  body =
                    if s > total do
                      ""
                    else
                      lines
                      |> Enum.slice((s - 1)..(e - 1))
                      |> Enum.with_index(s)
                      |> Enum.map(fn {l, idx} -> "#{idx}: #{String.trim_trailing(l, "\r")}" end)
                      |> Enum.join("\n")
                    end

                  header = "=== #{file}:#{s}-#{e} (of #{total}) ==="
                  {:cont, {:ok, [header <> "\n" <> body | acc]}}

                {:error, reason} ->
                  {:halt, {:error, reason}}
              end

            :error ->
              {:halt, :fallback}
          end
        end)

      case rendered do
        {:ok, rev} -> ok(Enum.join(Enum.reverse(rev), "\n") <> "\n")
        other -> other
      end
    end
  end

  defp run_command("outline", args, _stdin, cwd, ctx, deadline, _opts) do
    paths = Enum.reject(args, &String.starts_with?(&1, "-"))

    case paths do
      [path] ->
        full = resolve_rel_or_abs(path, cwd)
        now = System.monotonic_time(:millisecond)

        cached =
          if safe_rel_path?(path) and :ets.whereis(FileCache) != :undefined do
            case :ets.lookup(FileCache, {:elish_outline, full}) do
              [{_, _mtime, _size, rendered, expires_at}] when expires_at > now -> {:ok, rendered}
              _ -> :miss
            end
          else
            :miss
          end

        case cached do
          {:ok, rendered} ->
            ok(rendered)

          :miss ->
            case Outline.call(%{"path" => full}, ctx, deadline) do
              {:ok, %{"symbols" => symbols, "path" => p}} ->
                lines = Enum.map(symbols, fn s -> "L#{s["line"]}: #{s["text"]}" end)
                rendered = "#{p} (#{length(symbols)} symbols)\n" <> Enum.join(lines, "\n") <> "\n"

                if :ets.whereis(FileCache) != :undefined do
                  :ets.insert(
                    FileCache,
                    {{:elish_outline, full}, 0, byte_size(rendered), rendered, now + 2_000}
                  )
                end

                ok(rendered)

              {:error, reason} ->
                {:ok, %{exit_code: 1, output: "outline error: #{inspect(reason)}\n"}}
            end
        end

      _ ->
        :fallback
    end
  end

  defp run_command("diff", args, _stdin, cwd, ctx, deadline, _opts) do
    paths = Enum.reject(args, &String.starts_with?(&1, "-"))

    case paths do
      [a, b] ->
        now = System.monotonic_time(:millisecond)

        if safe_rel_path?(a) and safe_rel_path?(b) do
          with {:ok, bin_a} <- fast_ets_read(Path.join(cwd, a), @max_file_bytes, now),
               {:ok, bin_b} <- fast_ets_read(Path.join(cwd, b), @max_file_bytes, now) do
            if bin_a == bin_b do
              ok("")
            else
              diff_text = fast_unified_diff(a, b, bin_a, bin_b)
              {:ok, %{exit_code: 1, output: diff_text}}
            end
          else
            _ -> run_native_diff(a, b, cwd, ctx, deadline)
          end
        else
          run_native_diff(a, b, cwd, ctx, deadline)
        end

      _ ->
        :fallback
    end
  end

  defp run_command(cmd, args, stdin, cwd, ctx, _deadline, _opts)
       when cmd in ["compact", "digest"] do
    max_bytes = parse_max_bytes_arg(args, 8_000)
    files = Enum.reject(args, &String.starts_with?(&1, "-"))

    text_res =
      cond do
        files == [] and is_binary(stdin) ->
          {:ok, stdin}

        files != [] ->
          read_files_in_order(files, cwd, ctx)
          |> then(fn
            {:ok, c} -> {:ok, IO.iodata_to_binary(c)}
            e -> e
          end)

        true ->
          {:ok, ""}
      end

    with {:ok, text} <- text_res do
      {condensed, _} = Digest.condense(text, max_bytes)
      ok(condensed)
    end
  end

  defp run_command(cmd, args, stdin, cwd, ctx, deadline, _opts) when cmd in ["rg", "grep"] do
    with {:ok, spec} <- parse_rg_args(cmd, args) do
      cond do
        spec.paths == [] and is_binary(stdin) ->
          grep_stdin(stdin, spec)

        true ->
          grep_paths(spec, cwd, ctx, deadline)
      end
    end
  end

  defp run_command(cmd, args, _stdin, cwd, ctx, _deadline, _opts) when cmd in ["fd", "find"] do
    with {:ok, spec} <- parse_fd_args(cmd, args) do
      target_dir = spec.path || "."

      dir_res =
        if target_dir == "." do
          {:ok, cwd}
        else
          PathGuard.verify_directory(resolve_rel_or_abs(target_dir, cwd), ctx)
        end

      with {:ok, canonical_dir} <- dir_res,
           {:ok, entries, _trunc} <- cached_tree_files(canonical_dir) do
        pat_re =
          if spec.pattern do
            case :re.compile(spec.pattern, [:unicode]) do
              {:ok, mp} -> {:re, mp}
              _ -> {:lit, spec.pattern}
            end
          else
            nil
          end

        filtered = take_fd_entries(entries, spec.ext, pat_re, spec.max_results, [])
        ok(if(filtered == [], do: "", else: Enum.join(filtered, "\n") <> "\n"))
      else
        {:error, reason} ->
          {:ok, %{exit_code: 1, output: "#{cmd}: #{inspect(reason)}\n"}}
      end
    end
  end

  defp run_command("sort", args, stdin, cwd, ctx, _deadline, _opts) do
    with {:ok, spec} <- parse_sort_args(args),
         {:ok, text} <- read_stdin_or_files(spec.files, stdin, cwd, ctx) do
      if byte_size(text) > @max_in_memory_line_transform_bytes do
        :fallback
      else
        lines = split_nonempty_trailing_lines(text)

        sorted =
          Enum.sort_by(lines, fn line -> sort_key(line, spec) end, fn a, b ->
            if spec.reverse?, do: a >= b, else: a <= b
          end)

        final = if spec.unique?, do: Enum.uniq(sorted), else: sorted
        ok(join_lines(final))
      end
    end
  end

  defp run_command("uniq", args, stdin, cwd, ctx, _deadline, _opts) do
    {flags, files} = split_flags(args, MapSet.new(["-c", "-d", "-u", "-i"]))
    count? = MapSet.member?(flags, "-c")
    dup_only? = MapSet.member?(flags, "-d")
    uniq_only? = MapSet.member?(flags, "-u")
    icase? = MapSet.member?(flags, "-i")

    with {:ok, text} <- read_stdin_or_files(files, stdin, cwd, ctx) do
      if byte_size(text) > @max_in_memory_line_transform_bytes do
        :fallback
      else
        lines = split_nonempty_trailing_lines(text)

        grouped =
          Enum.chunk_by(lines, fn l -> if icase?, do: String.downcase(l), else: l end)
          |> Enum.map(fn [first | _] = group -> {first, length(group)} end)
          |> Enum.filter(fn {_line, n} ->
            cond do
              dup_only? -> n > 1
              uniq_only? -> n == 1
              true -> true
            end
          end)
          |> Enum.map(fn {line, n} ->
            if count?, do: "#{String.pad_leading(Integer.to_string(n), 7)} #{line}", else: line
          end)

        ok(join_lines(grouped))
      end
    end
  end

  defp run_command("cut", args, stdin, cwd, ctx, _deadline, _opts) do
    with {:ok, spec} <- parse_cut_args(args),
         {:ok, text} <- read_stdin_or_files(spec.files, stdin, cwd, ctx) do
      if byte_size(text) > @max_in_memory_line_transform_bytes do
        :fallback
      else
        lines = split_nonempty_trailing_lines(text)

        out =
          Enum.map(lines, fn line ->
            if spec.fields do
              parts = String.split(line, spec.delim)
              select_indices(parts, spec.fields) |> Enum.join(spec.delim)
            else
              chars = String.graphemes(line)
              select_indices(chars, spec.chars) |> Enum.join("")
            end
          end)

        ok(join_lines(out))
      end
    end
  end

  defp run_command("tr", _args, stdin, _cwd, _ctx, _deadline, _opts)
       when is_binary(stdin) and byte_size(stdin) > @max_in_memory_line_transform_bytes,
       do: :fallback

  defp run_command("tr", args, stdin, _cwd, _ctx, _deadline, _opts) when is_binary(stdin) do
    case args do
      ["-d", set1] ->
        chars = expand_tr_set(set1) |> MapSet.new()

        out =
          stdin
          |> String.graphemes()
          |> Enum.reject(&MapSet.member?(chars, &1))
          |> IO.iodata_to_binary()

        ok(out)

      [set1, set2] ->
        from = expand_tr_set(set1)
        to = expand_tr_set(set2)
        last_to = List.last(to) || ""

        mapping =
          from
          |> Enum.with_index()
          |> Map.new(fn {c, i} -> {c, Enum.at(to, i, last_to)} end)

        out =
          stdin
          |> String.graphemes()
          |> Enum.map(&Map.get(mapping, &1, &1))
          |> IO.iodata_to_binary()

        ok(out)

      _ ->
        :fallback
    end
  end

  defp run_command("sed", args, stdin, cwd, ctx, _deadline, _opts) do
    with {:ok, spec} <- parse_sed_args(args),
         {:ok, text} <- read_stdin_or_files(spec.files, stdin, cwd, ctx) do
      if byte_size(text) > @max_in_memory_line_transform_bytes do
        :fallback
      else
        lines = split_nonempty_trailing_lines(text)

        out =
          case spec.expr do
            {:sub, regex, replacement, global?} ->
              Enum.map(lines, fn line ->
                Regex.replace(regex, line, replacement, global: global?)
              end)

            {:print_range, s, e} ->
              lines |> Enum.slice((s - 1)..(e - 1))

            {:delete_line, n} ->
              lines
              |> Enum.with_index(1)
              |> Enum.reject(fn {_, idx} -> idx == n end)
              |> Enum.map(&elem(&1, 0))
          end

        ok(join_lines(out))
      end
    end
  end

  defp run_command("jq", args, stdin, cwd, ctx, _deadline, _opts) do
    with {:ok, spec} <- parse_jq_args(args),
         {:ok, text} <- read_stdin_or_files(spec.files, stdin, cwd, ctx) do
      case JSON.decode(text) do
        {:ok, data} ->
          case eval_jq(data, spec.expr) do
            {:ok, values} ->
              rendered =
                Enum.map(values, fn
                  v when is_binary(v) and spec.raw? -> v
                  v -> JSON.encode!(v)
                end)

              ok(join_lines(rendered))

            :fallback ->
              :fallback
          end

        {:error, _} ->
          {:ok, %{exit_code: 5, output: "jq: parse error\n"}}
      end
    end
  end

  defp run_command("xargs", args, stdin, cwd, ctx, deadline, opts) when is_binary(stdin) do
    with {:ok, %{cmd: [target | base_args], replace: replace_tok, batch_n: batch_n}} <-
           parse_xargs_args(args) do
      items =
        stdin
        |> String.split(~r/\s+/, trim: true)

      cond do
        items == [] ->
          ok("")

        is_binary(replace_tok) ->
          results =
            items
            |> Task.async_stream(
              fn item ->
                expanded = Enum.map(base_args, &String.replace(&1, replace_tok, item))
                run_command(target, expanded, nil, cwd, ctx, deadline, opts)
              end,
              max_concurrency: @max_xargs_concurrency,
              ordered: true,
              timeout: max(Clock.remaining(ctx.clock, deadline), 1_000)
            )
            |> collect_xargs_results()

          results

        is_integer(batch_n) and batch_n > 0 ->
          items
          |> Enum.chunk_every(batch_n)
          |> Task.async_stream(
            fn chunk ->
              run_command(target, base_args ++ chunk, nil, cwd, ctx, deadline, opts)
            end,
            max_concurrency: @max_xargs_concurrency,
            ordered: true,
            timeout: max(Clock.remaining(ctx.clock, deadline), 1_000)
          )
          |> collect_xargs_results()

        true ->
          run_command(target, base_args ++ items, nil, cwd, ctx, deadline, opts)
      end
    end
  end

  defp run_command("tee", args, stdin, cwd, ctx, _deadline, _opts) when is_binary(stdin) do
    {flags, files} = split_flags(args, MapSet.new(["-a"]))
    append? = MapSet.member?(flags, "-a")

    res =
      Enum.reduce_while(files, :ok, fn f, :ok ->
        case resolve_write_path(f, cwd, ctx) do
          {:ok, path} ->
            content =
              if append? do
                case File.read(path) do
                  {:ok, b} -> b <> stdin
                  _ -> stdin
                end
              else
                stdin
              end

            case Files.write(path, content) do
              {:ok, _} ->
                FileCache.invalidate(path)
                {:cont, :ok}

              {:error, r} ->
                {:halt, {:error, r}}
            end

          {:error, r} ->
            {:halt, {:error, r}}
        end
      end)

    with :ok <- res, do: ok(stdin)
  end

  defp run_command("mkdir", args, _stdin, cwd, ctx, _deadline, _opts) do
    {_flags, dirs} = split_flags(args, MapSet.new(["-p"]))

    res =
      Enum.reduce_while(dirs, :ok, fn d, :ok ->
        case resolve_write_path(d, cwd, ctx) do
          {:ok, path} ->
            case File.mkdir_p(path) do
              :ok ->
                FileCache.invalidate_dirs()
                {:cont, :ok}

              {:error, r} ->
                {:halt, {:error, r}}
            end

          {:error, r} ->
            {:halt, {:error, r}}
        end
      end)

    case res do
      :ok -> ok("")
      {:error, r} -> {:ok, %{exit_code: 1, output: "mkdir: #{inspect(r)}\n"}}
    end
  end

  defp run_command("rm", args, _stdin, cwd, ctx, _deadline, _opts) do
    {flags, paths} = split_flags(args, MapSet.new(["-f", "-r", "-R", "-rf", "-fr"]))

    force? =
      MapSet.member?(flags, "-f") or MapSet.member?(flags, "-rf") or MapSet.member?(flags, "-fr")

    recursive? =
      MapSet.member?(flags, "-r") or MapSet.member?(flags, "-R") or MapSet.member?(flags, "-rf") or
        MapSet.member?(flags, "-fr")

    res =
      Enum.reduce_while(paths, :ok, fn p, :ok ->
        case resolve_write_path(p, cwd, ctx) do
          {:ok, path} ->
            del_res =
              cond do
                not File.exists?(path) and force? ->
                  :ok

                recursive? ->
                  File.rm_rf(path)
                  |> then(fn
                    {:ok, _} -> :ok
                    e -> e
                  end)

                true ->
                  File.rm(path)
              end

            case del_res do
              :ok ->
                FileCache.invalidate(path)
                {:cont, :ok}

              {:error, r} ->
                {:halt, {:error, r}}
            end

          {:error, r} ->
            {:halt, {:error, r}}
        end
      end)

    case res do
      :ok -> ok("")
      {:error, r} -> {:ok, %{exit_code: 1, output: "rm: #{inspect(r)}\n"}}
    end
  end

  defp run_command("cp", args, _stdin, cwd, ctx, _deadline, _opts) do
    {flags, paths} = split_flags(args, MapSet.new(["-r", "-R"]))
    recursive? = MapSet.member?(flags, "-r") or MapSet.member?(flags, "-R")

    case paths do
      [src, dst] ->
        with {:ok, src_path} <- resolve_existing_path(src, cwd, ctx),
             {:ok, dst_path} <- resolve_write_path(dst, cwd, ctx) do
          copy_res =
            if recursive? and File.dir?(src_path) do
              case File.cp_r(src_path, dst_path) do
                {:ok, _} -> :ok
                err -> err
              end
            else
              File.cp(src_path, dst_path)
            end

          case copy_res do
            :ok ->
              FileCache.invalidate(dst_path)
              ok("")

            {:error, r} ->
              {:ok, %{exit_code: 1, output: "cp: #{inspect(r)}\n"}}
          end
        end

      _ ->
        :fallback
    end
  end

  defp run_command("mv", args, _stdin, cwd, ctx, _deadline, _opts) do
    {_flags, paths} = split_flags(args, MapSet.new(["-f"]))

    case paths do
      [src, dst] ->
        with {:ok, src_path} <- resolve_existing_path(src, cwd, ctx),
             {:ok, dst_path} <- resolve_write_path(dst, cwd, ctx) do
          case File.rename(src_path, dst_path) do
            :ok ->
              FileCache.invalidate(src_path)
              FileCache.invalidate(dst_path)
              ok("")

            {:error, r} ->
              {:ok, %{exit_code: 1, output: "mv: #{inspect(r)}\n"}}
          end
        end

      _ ->
        :fallback
    end
  end

  defp run_command("fetch", args, _stdin, _cwd, _ctx, _deadline, opts) do
    case Keyword.get(opts, :fetch_fn) do
      fun when is_function(fun, 2) ->
        case fun.(args, opts) do
          {:ok, output} -> ok(output)
          {:error, reason} -> {:ok, %{exit_code: 1, output: "fetch error: #{inspect(reason)}\n"}}
        end

      _ ->
        :fallback
    end
  end

  defp run_command(_cmd, _args, _stdin, _cwd, _ctx, _deadline, _opts), do: :fallback

  defp run_native_diff(a, b, cwd, ctx, deadline) do
    case Diff.call(
           %{
             "path_a" => resolve_rel_or_abs(a, cwd),
             "path_b" => resolve_rel_or_abs(b, cwd)
           },
           ctx,
           deadline
         ) do
      {:ok, %{"identical" => true}} ->
        ok("")

      {:ok, %{"diff" => diff_text}} ->
        {:ok, %{exit_code: 1, output: diff_text}}

      {:error, reason} ->
        {:ok, %{exit_code: 2, output: "diff error: #{inspect(reason)}\n"}}
    end
  end

  defp fast_unified_diff(label_a, label_b, bin_a, bin_b) do
    lines_a = String.split(bin_a, "\n")
    lines_b = String.split(bin_b, "\n")

    hunks =
      List.myers_difference(lines_a, lines_b)
      |> Enum.flat_map(fn
        {:eq, _} -> []
        {:del, dels} -> Enum.map(dels, &("-" <> String.trim_trailing(&1, "\r")))
        {:ins, ins} -> Enum.map(ins, &("+" <> String.trim_trailing(&1, "\r")))
      end)

    "--- #{label_a}\n+++ #{label_b}\n" <> Enum.join(hunks, "\n") <> "\n"
  end

  defp take_fd_entries(_entries, _ext, _pat, 0, acc), do: Enum.reverse(acc)
  defp take_fd_entries([], _ext, _pat, _rem, acc), do: Enum.reverse(acc)

  defp take_fd_entries([{rel, _full} | rest], ext, pat, rem, acc) do
    ext_ok? = is_nil(ext) or String.ends_with?(rel, ext)

    pat_ok? =
      case pat do
        nil -> true
        {:re, mp} -> :re.run(rel, mp, [{:capture, :none}]) == :match
        {:lit, s} -> String.contains?(rel, s)
      end

    if ext_ok? and pat_ok? do
      take_fd_entries(rest, ext, pat, rem - 1, [rel | acc])
    else
      take_fd_entries(rest, ext, pat, rem, acc)
    end
  end

  # --- Grep / RG Helpers ---

  defp parse_rg_args(cmd, args) do
    do_parse_rg(args, %{
      icase?: false,
      fixed?: false,
      invert?: false,
      line_numbers?: cmd == "rg",
      files_only?: false,
      counts?: false,
      max_count: nil,
      glob: nil,
      positionals: []
    })
  end

  defp do_parse_rg([], %{positionals: []}), do: :fallback

  defp do_parse_rg([], %{positionals: [pat | paths]} = state) do
    {:ok, Map.merge(state, %{pattern: pat, paths: paths})}
  end

  defp do_parse_rg(["-i" | rest], s), do: do_parse_rg(rest, %{s | icase?: true})
  defp do_parse_rg(["--ignore-case" | rest], s), do: do_parse_rg(rest, %{s | icase?: true})
  defp do_parse_rg(["-F" | rest], s), do: do_parse_rg(rest, %{s | fixed?: true})
  defp do_parse_rg(["--fixed-strings" | rest], s), do: do_parse_rg(rest, %{s | fixed?: true})
  defp do_parse_rg(["-v" | rest], s), do: do_parse_rg(rest, %{s | invert?: true})
  defp do_parse_rg(["-n" | rest], s), do: do_parse_rg(rest, %{s | line_numbers?: true})
  defp do_parse_rg(["-N" | rest], s), do: do_parse_rg(rest, %{s | line_numbers?: false})
  defp do_parse_rg(["-l" | rest], s), do: do_parse_rg(rest, %{s | files_only?: true})
  defp do_parse_rg(["-c" | rest], s), do: do_parse_rg(rest, %{s | counts?: true})
  defp do_parse_rg(["--counts" | rest], s), do: do_parse_rg(rest, %{s | counts?: true})
  defp do_parse_rg(["-E" | rest], s), do: do_parse_rg(rest, s)

  defp do_parse_rg(["-m", n | rest], s) do
    case Integer.parse(n) do
      {v, ""} when v > 0 -> do_parse_rg(rest, %{s | max_count: v})
      _ -> :fallback
    end
  end

  defp do_parse_rg(["-g", g | rest], s), do: do_parse_rg(rest, %{s | glob: g})
  defp do_parse_rg(["--glob", g | rest], s), do: do_parse_rg(rest, %{s | glob: g})

  defp do_parse_rg(["-e", pat | rest], s),
    do: do_parse_rg(rest, %{s | positionals: [pat | s.positionals]})

  defp do_parse_rg(["--" | rest], s),
    do: do_parse_rg([], %{s | positionals: s.positionals ++ rest})

  defp do_parse_rg(["-" <> _ | _], _s), do: :fallback

  defp do_parse_rg([pos | rest], s),
    do: do_parse_rg(rest, %{s | positionals: s.positionals ++ [pos]})

  defp grep_stdin(stdin, spec) do
    # Fast path for literal / plain-string grep on large stdin (e.g. 60k-line logs):
    # jump directly to matching byte offsets via C `:binary.matches/2` instead of
    # allocating a list of every line in the buffer.
    if not spec.invert? and not spec.icase? and
         (spec.fixed? or pure_literal_pattern?(spec.pattern)) and
         byte_size(stdin) > 4_096 and not spec.line_numbers? do
      cp = :binary.compile_pattern(spec.pattern)
      matched = extract_matching_lines_fast(stdin, cp, spec.max_count)

      cond do
        spec.counts? ->
          {:ok, %{exit_code: if(matched == [], do: 1, else: 0), output: "#{length(matched)}\n"}}

        matched == [] ->
          {:ok, %{exit_code: 1, output: ""}}

        true ->
          ok(join_lines(matched))
      end
    else
      with {:ok, matcher, pre} <- build_grep_matcher(spec) do
        if not spec.invert? and not pre.(stdin) do
          if spec.counts?,
            do: {:ok, %{exit_code: 1, output: "0\n"}},
            else: {:ok, %{exit_code: 1, output: ""}}
        else
          {matched, count} = scan_lines_grep(stdin, spec, matcher)

          cond do
            spec.counts? ->
              {:ok, %{exit_code: if(count == 0, do: 1, else: 0), output: "#{count}\n"}}

            count == 0 ->
              {:ok, %{exit_code: 1, output: ""}}

            true ->
              out =
                Enum.map(matched, fn {line, idx} ->
                  if spec.line_numbers?, do: "#{idx}:#{line}", else: line
                end)

              ok(join_lines(out))
          end
        end
      end
    end
  end

  defp extract_matching_lines_fast(bin, cp, max_count) do
    total = byte_size(bin)

    :binary.matches(bin, cp)
    |> Enum.reduce_while({-1, 0, 0, []}, fn {pos, _len}, {last_end, count, bytes, acc} ->
      cond do
        max_count != nil and count >= max_count ->
          {:halt, {last_end, count, bytes, acc}}

        bytes >= @max_grep_output_bytes ->
          {:halt, {last_end, count, bytes, acc}}

        pos < last_end ->
          {:cont, {last_end, count, bytes, acc}}

        true ->
          line_start = find_line_start(bin, pos)
          line_end = find_line_end(bin, pos, total)
          raw_line = binary_part(bin, line_start, line_end - line_start)
          clean = String.trim_trailing(raw_line, "\r")
          {:cont, {line_end + 1, count + 1, bytes + byte_size(clean) + 1, [clean | acc]}}
      end
    end)
    |> elem(3)
    |> Enum.reverse()
  end

  defp find_line_start(_bin, 0), do: 0

  defp find_line_start(bin, pos) do
    if :binary.at(bin, pos - 1) == ?\n do
      pos
    else
      find_line_start(bin, pos - 1)
    end
  end

  defp find_line_end(_bin, pos, total) when pos >= total, do: total

  defp find_line_end(bin, pos, total) do
    case :binary.match(bin, "\n", scope: {pos, total - pos}) do
      {nl_pos, 1} -> nl_pos
      :nomatch -> total
    end
  end

  defp grep_paths(spec, cwd, ctx, deadline) do
    with {:ok, matcher, pre} <- build_grep_matcher(spec) do
      targets = if spec.paths == [], do: ["."], else: spec.paths

      # Fast path: "." is the already-verified canonical_cwd (zero redundant lstat syscalls!)
      case targets do
        ["."] ->
          grep_directory_verified(cwd, spec, matcher, pre, ctx, deadline)

        [single] ->
          case resolve_existing_path(single, cwd, ctx) do
            {:ok, resolved} ->
              if File.regular?(resolved) do
                with {:ok, text} <- FileCache.read_redacted_text(resolved, @max_file_bytes, ctx) do
                  grep_single_file(single, text, spec, matcher, pre)
                end
              else
                grep_directory_verified(resolved, spec, matcher, pre, ctx, deadline)
              end

            {:error, _} ->
              {:ok, %{exit_code: 2, output: "rg: #{single}: no such file or directory\n"}}
          end

        many ->
          results =
            many
            |> Task.async_stream(
              fn path ->
                case resolve_existing_path(path, cwd, ctx) do
                  {:ok, resolved} when is_binary(resolved) ->
                    if File.regular?(resolved) do
                      case FileCache.read_redacted_text(resolved, @max_file_bytes, ctx) do
                        {:ok, text} -> grep_file_lines(path, text, spec, matcher, pre)
                        _ -> []
                      end
                    else
                      []
                    end

                  _ ->
                    []
                end
              end,
              max_concurrency: @max_xargs_concurrency,
              ordered: true,
              timeout: 15_000
            )
            |> Enum.flat_map(fn
              {:ok, rows} -> rows
              _ -> []
            end)

          if results == [] do
            {:ok, %{exit_code: 1, output: ""}}
          else
            ok(join_lines(results))
          end
      end
    end
  end

  defp grep_single_file(display, text, spec, matcher, pre) do
    rows = grep_file_lines(display, text, spec, matcher, pre)

    if rows == [] do
      {:ok, %{exit_code: 1, output: ""}}
    else
      ok(join_lines(rows))
    end
  end

  defp grep_directory_verified(canonical_dir, spec, matcher, pre, ctx, deadline) do
    if not spec.invert? and not spec.counts? and not spec.files_only? and is_nil(spec.glob) do
      input = %{
        "path" => canonical_dir,
        "query" => spec.pattern,
        "fixed_strings" => spec.fixed?,
        "case_insensitive" => spec.icase?,
        "max_results" => min(spec.max_count || 200, 500),
        "backend" => "beam"
      }

      case Search.call(input, ctx, deadline) do
        {:ok, %{"matches" => []}} ->
          {:ok, %{exit_code: 1, output: ""}}

        {:ok, %{"matches" => matches}} ->
          rows =
            Enum.map(matches, fn m ->
              if spec.line_numbers? do
                "#{m["path"]}:#{m["line"]}:#{m["text"]}"
              else
                "#{m["path"]}:#{m["text"]}"
              end
            end)

          ok(join_lines(rows))

        {:error, reason} ->
          {:ok, %{exit_code: 2, output: "rg: #{inspect(reason)}\n"}}
      end
    else
      # Counts, files_only, invert, or glob: use zero-copy `:persistent_term` blob index
      # for literal queries (C `:binary.matches/2` scan over the whole repo!) or
      # pre-chunked corpus for regex/inverted/glob queries. Final output is always
      # redacted by `AB.Tools.Elish.format_output/7`.
      rows =
        cond do
          is_nil(spec.glob) and not spec.invert? and not spec.icase? and
              (spec.fixed? or pure_literal_pattern?(spec.pattern)) ->
            case cached_blob_index(canonical_dir) do
              {:ok, shards} ->
                grep_blob_index(shards, spec)

              _ ->
                []
            end

          is_nil(spec.glob) ->
            case cached_corpus_chunks(canonical_dir) do
              {:ok, chunks, _} ->
                chunks
                |> Task.async_stream(
                  fn chunk ->
                    Enum.flat_map(chunk, fn {rel, text} ->
                      grep_file_lines(rel, text, spec, matcher, pre)
                    end)
                  end,
                  max_concurrency: @chunk_workers,
                  ordered: true,
                  timeout: 15_000
                )
                |> Enum.flat_map(fn
                  {:ok, r} -> r
                  _ -> []
                end)

              _ ->
                []
            end

          true ->
            case cached_tree_files(canonical_dir) do
              {:ok, files, _trunc} ->
                files = if spec.glob, do: filter_glob(files, spec.glob), else: files
                chunk_size = max(div(length(files) + @chunk_workers - 1, @chunk_workers), 1)

                files
                |> Enum.chunk_every(chunk_size)
                |> Task.async_stream(
                  fn chunk ->
                    now = System.monotonic_time(:millisecond)

                    Enum.flat_map(chunk, fn {rel, full} ->
                      case fast_ets_read(full, @max_file_bytes, now) do
                        {:ok, text} -> grep_file_lines(rel, text, spec, matcher, pre)
                        _ -> []
                      end
                    end)
                  end,
                  max_concurrency: @chunk_workers,
                  ordered: true,
                  timeout: 15_000
                )
                |> Enum.flat_map(fn
                  {:ok, r} -> r
                  _ -> []
                end)

              _ ->
                []
            end
        end

      if rows == [] do
        {:ok, %{exit_code: 1, output: ""}}
      else
        ok(join_lines(rows))
      end
    end
  end

  defp cached_blob_index(canonical_dir) do
    pt_key = {FileCache, :blob_index, canonical_dir}
    now = System.monotonic_time(:millisecond)

    case :persistent_term.get(pt_key, nil) do
      {shards, expires_at} when expires_at > now ->
        {:ok, shards}

      _ ->
        with {:ok, chunks, _} <- cached_corpus_chunks(canonical_dir) do
          all_files = List.flatten(chunks)
          shard_count = min(max(div(System.schedulers_online(), 2), 2), 4)
          per_shard = max(div(length(all_files) + shard_count - 1, shard_count), 1)

          shards =
            all_files
            |> Enum.chunk_every(per_shard)
            |> Enum.with_index()
            |> Enum.map(fn {chunk, shard_idx} ->
              {iodata_rev, offsets_rev, _pos} =
                Enum.reduce(chunk, {[], [], 0}, fn {rel, bin}, {io_acc, off_acc, pos} ->
                  len = byte_size(bin)
                  entry = {pos, pos + len, rel}
                  {[<<0>>, bin | io_acc], [entry | off_acc], pos + len + 1}
                end)

              %{
                shard_idx: shard_idx,
                blob: IO.iodata_to_binary(Enum.reverse(iodata_rev)),
                offsets: offsets_rev |> Enum.reverse() |> List.to_tuple()
              }
            end)
            |> Enum.reject(&(&1.blob == ""))

          :persistent_term.put(pt_key, {shards, now + 10_000})
          {:ok, shards}
        end
    end
  end

  defp grep_blob_index([], _spec), do: []

  defp grep_blob_index([single], spec) do
    cp = :binary.compile_pattern(spec.pattern)
    grep_blob_shard(single, cp, spec)
  end

  defp grep_blob_index(shards, spec) do
    cp = :binary.compile_pattern(spec.pattern)
    total_bytes = Enum.reduce(shards, 0, fn s, acc -> acc + byte_size(s.blob) end)

    rows =
      if total_bytes <= 2 * 1024 * 1024 do
        Enum.flat_map(shards, &grep_blob_shard(&1, cp, spec))
      else
        shards
        |> Enum.map(fn shard ->
          Task.async(fn -> grep_blob_shard(shard, cp, spec) end)
        end)
        |> Task.await_many(15_000)
        |> List.flatten()
      end

    if spec.max_count, do: Enum.take(rows, spec.max_count), else: rows
  end

  defp grep_blob_shard(%{blob: "", offsets: {}}, _cp, _spec), do: []

  defp grep_blob_shard(%{blob: blob, offsets: offsets}, cp, spec) do
    matches = :binary.matches(blob, cp)
    size = tuple_size(offsets)

    cond do
      matches == [] ->
        []

      spec.counts? ->
        # Count distinct matching lines per file in a single O(M log N) pass
        matches
        |> Enum.reduce({%{}, -1, -1}, fn {pos, _len}, {counts, last_file_idx, last_line_end} ->
          if pos < last_line_end do
            {counts, last_file_idx, last_line_end}
          else
            idx = bsearch_offset(offsets, pos, 0, size - 1)
            {_f_start, f_end, rel} = elem(offsets, idx)
            line_end = find_line_end(blob, pos, f_end)
            {Map.update(counts, {idx, rel}, 1, &(&1 + 1)), idx, line_end + 1}
          end
        end)
        |> elem(0)
        |> Enum.sort_by(fn {{idx, _rel}, _c} -> idx end)
        |> Enum.map(fn {{_idx, rel}, c} -> "#{rel}:#{c}" end)

      spec.files_only? ->
        matches
        |> Enum.reduce({[], -1}, fn {pos, _len}, {acc, last_end} ->
          if pos < last_end do
            {acc, last_end}
          else
            idx = bsearch_offset(offsets, pos, 0, size - 1)
            {_f_start, f_end, rel} = elem(offsets, idx)
            {[rel | acc], f_end + 1}
          end
        end)
        |> elem(0)
        |> Enum.reverse()

      true ->
        matches
        |> Enum.reduce_while({[], -1, 0}, fn {pos, _len}, {acc, last_line_end, count} ->
          cond do
            spec.max_count != nil and count >= spec.max_count ->
              {:halt, {acc, last_line_end, count}}

            pos < last_line_end ->
              {:cont, {acc, last_line_end, count}}

            true ->
              idx = bsearch_offset(offsets, pos, 0, size - 1)
              {f_start, f_end, rel} = elem(offsets, idx)
              line_start = max(find_line_start(blob, pos), f_start)
              line_end = find_line_end(blob, pos, f_end)

              line_text =
                binary_part(blob, line_start, line_end - line_start) |> String.trim_trailing("\r")

              row =
                if spec.line_numbers? do
                  line_no =
                    1 +
                      length(:binary.matches(blob, "\n", scope: {f_start, line_start - f_start}))

                  "#{rel}:#{line_no}:#{line_text}"
                else
                  "#{rel}:#{line_text}"
                end

              {:cont, {[row | acc], line_end + 1, count + 1}}
          end
        end)
        |> elem(0)
        |> Enum.reverse()
    end
  end

  defp bsearch_offset(offsets, pos, lo, hi) when lo <= hi do
    mid = div(lo + hi, 2)
    {start_p, end_p, _rel} = elem(offsets, mid)

    cond do
      pos < start_p -> bsearch_offset(offsets, pos, lo, mid - 1)
      pos > end_p -> bsearch_offset(offsets, pos, mid + 1, hi)
      true -> mid
    end
  end

  defp bsearch_offset(_offsets, _pos, lo, _hi), do: lo

  defp cached_corpus_chunks(canonical_dir) do
    pt_key = {FileCache, :corpus, canonical_dir}
    now = System.monotonic_time(:millisecond)

    case :persistent_term.get(pt_key, nil) do
      {chunks, expires_at} when expires_at > now ->
        {:ok, chunks, false}

      _ ->
        with {:ok, files, _} <- cached_tree_files(canonical_dir) do
          chunk_size = max(div(length(files) + @chunk_workers - 1, @chunk_workers), 1)

          chunks =
            files
            |> Enum.chunk_every(chunk_size)
            |> Task.async_stream(
              fn chunk ->
                Enum.flat_map(chunk, fn {rel, full} ->
                  case fast_ets_read(full, 512 * 1024, now) do
                    {:ok, bin} -> [{rel, bin}]
                    _ -> []
                  end
                end)
              end,
              max_concurrency: @chunk_workers,
              ordered: true,
              timeout: 15_000
            )
            |> Enum.flat_map(fn
              {:ok, c} -> [c]
              _ -> []
            end)

          :persistent_term.put(pt_key, {chunks, now + 10_000})
          {:ok, chunks, false}
        end
    end
  end

  defp cached_tree_files(canonical_dir) do
    pt_key = {FileCache, :tree, canonical_dir}
    now = System.monotonic_time(:millisecond)

    case :persistent_term.get(pt_key, nil) do
      {files, expires_at} when expires_at > now ->
        {:ok, files, false}

      _ ->
        with {:ok, files, trunc} <-
               FileCache.fetch_dir({:elish_tree, canonical_dir}, fn ->
                 walked = walk_elish_tree(canonical_dir, "", 0, []) |> Enum.reverse()
                 {:ok, walked, false}
               end) do
          :persistent_term.put(pt_key, {files, now + 5_000})
          {:ok, files, trunc}
        end
    end
  end

  @skip_tree_dirs MapSet.new([
                    ".git",
                    ".venv",
                    "venv",
                    "node_modules",
                    "_build",
                    "deps",
                    "__pycache__",
                    ".elixir_ls",
                    "target"
                  ])

  defp walk_elish_tree(_dir, _rel, depth, acc) when depth > 24, do: acc

  defp walk_elish_tree(dir, rel, depth, acc) do
    case File.ls(dir) do
      {:ok, entries} ->
        Enum.reduce(entries, acc, fn entry, inner_acc ->
          if MapSet.member?(@skip_tree_dirs, entry) do
            inner_acc
          else
            full = Path.join(dir, entry)
            child_rel = if rel == "", do: entry, else: rel <> "/" <> entry

            case File.lstat(full) do
              {:ok, %{type: :directory}} ->
                walk_elish_tree(full, child_rel, depth + 1, inner_acc)

              {:ok, %{type: :regular}} ->
                [{child_rel, full} | inner_acc]

              _ ->
                inner_acc
            end
          end
        end)

      _ ->
        acc
    end
  end

  defp grep_file_lines(display, text, spec, matcher, pre) do
    if not spec.invert? and not pre.(text) do
      []
    else
      {matched, count} = scan_lines_grep(text, spec, matcher)

      cond do
        count == 0 ->
          []

        spec.files_only? ->
          [display]

        spec.counts? ->
          ["#{display}:#{count}"]

        true ->
          Enum.map(matched, fn {line, idx} ->
            if spec.line_numbers?, do: "#{display}:#{idx}:#{line}", else: "#{display}:#{line}"
          end)
      end
    end
  end

  # Single-pass O(1)-heap line scanner over a binary so large files (e.g. 100k-line
  # gcode/logs) with `grep -n` never allocate full line lists or blow max_heap_size.
  defp scan_lines_grep("", _spec, _matcher), do: {[], 0}

  defp scan_lines_grep(text, spec, matcher) do
    total = byte_size(text)
    limit = if spec.files_only?, do: 1, else: spec.max_count
    collect? = not spec.counts? and not spec.files_only?
    do_scan_lines_grep(text, 0, total, 1, spec.invert?, limit, collect?, matcher, 0, 0, [])
  end

  defp do_scan_lines_grep(
         _text,
         pos,
         total,
         _line_num,
         _invert?,
         _limit,
         _collect?,
         _matcher,
         count,
         _bytes,
         acc
       )
       when pos >= total do
    {Enum.reverse(acc), count}
  end

  defp do_scan_lines_grep(
         _text,
         _pos,
         _total,
         _line_num,
         _invert?,
         limit,
         _collect?,
         _matcher,
         count,
         _bytes,
         acc
       )
       when is_integer(limit) and count >= limit do
    {Enum.reverse(acc), count}
  end

  defp do_scan_lines_grep(
         _text,
         _pos,
         _total,
         _line_num,
         _invert?,
         _limit,
         true,
         _matcher,
         count,
         bytes,
         acc
       )
       when bytes >= @max_grep_output_bytes do
    {Enum.reverse(acc), count}
  end

  defp do_scan_lines_grep(
         text,
         pos,
         total,
         line_num,
         invert?,
         limit,
         collect?,
         matcher,
         count,
         bytes,
         acc
       ) do
    {line_end, next_pos} =
      case :binary.match(text, "\n", scope: {pos, total - pos}) do
        {nl_pos, 1} -> {nl_pos, nl_pos + 1}
        :nomatch -> {total, total}
      end

    raw_len = line_end - pos

    clean_len =
      if raw_len > 0 and :binary.at(text, line_end - 1) == ?\r,
        do: raw_len - 1,
        else: raw_len

    line = binary_part(text, pos, clean_len)
    hit? = matcher.(line)
    matched? = if invert?, do: not hit?, else: hit?

    if matched? do
      if collect? do
        do_scan_lines_grep(
          text,
          next_pos,
          total,
          line_num + 1,
          invert?,
          limit,
          true,
          matcher,
          count + 1,
          bytes + clean_len + 16,
          [{line, line_num} | acc]
        )
      else
        do_scan_lines_grep(
          text,
          next_pos,
          total,
          line_num + 1,
          invert?,
          limit,
          false,
          matcher,
          count + 1,
          bytes,
          acc
        )
      end
    else
      do_scan_lines_grep(
        text,
        next_pos,
        total,
        line_num + 1,
        invert?,
        limit,
        collect?,
        matcher,
        count,
        bytes,
        acc
      )
    end
  end

  defp build_grep_matcher(%{pattern: pat, fixed?: true, icase?: false}) do
    cp = :binary.compile_pattern(pat)
    f = fn bin -> :binary.match(bin, cp) != :nomatch end
    {:ok, f, f}
  end

  defp build_grep_matcher(%{pattern: pat, fixed?: true, icase?: true}) do
    case :re.compile(Regex.escape(pat), [:caseless, :unicode]) do
      {:ok, mp} ->
        f = fn bin -> :re.run(bin, mp, [{:capture, :none}]) == :match end
        {:ok, f, f}

      {:error, _} ->
        :fallback
    end
  end

  defp build_grep_matcher(%{pattern: pat, fixed?: false, icase?: false}) do
    if pure_literal_pattern?(pat) do
      cp = :binary.compile_pattern(pat)
      f = fn bin -> :binary.match(bin, cp) != :nomatch end
      {:ok, f, f}
    else
      case :re.compile(pat, [:unicode]) do
        {:ok, mp} ->
          f = fn bin -> :re.run(bin, mp, [{:capture, :none}]) == :match end
          {:ok, f, f}

        {:error, _} ->
          :fallback
      end
    end
  end

  defp build_grep_matcher(%{pattern: pat, fixed?: false, icase?: true}) do
    case :re.compile(pat, [:caseless, :unicode]) do
      {:ok, mp} ->
        f = fn bin -> :re.run(bin, mp, [{:capture, :none}]) == :match end
        {:ok, f, f}

      {:error, _} ->
        :fallback
    end
  end

  defp pure_literal_pattern?(pat) when is_binary(pat) do
    pat != "" and
      not String.contains?(pat, [
        "\\",
        ".",
        "^",
        "$",
        "*",
        "+",
        "?",
        "(",
        ")",
        "[",
        "]",
        "{",
        "}",
        "|"
      ])
  end

  # --- FD / Find Helpers ---

  defp parse_fd_args("fd", args) do
    do_parse_fd(args, %{pattern: nil, path: nil, ext: nil, max_results: 500})
  end

  defp parse_fd_args("find", args) do
    do_parse_find(args, %{pattern: nil, path: nil, ext: nil, max_results: 500})
  end

  defp do_parse_fd([], s), do: {:ok, s}

  defp do_parse_fd(["-e", ext | rest], s),
    do: do_parse_fd(rest, %{s | ext: "." <> String.trim_leading(ext, ".")})

  defp do_parse_fd(["--extension", ext | rest], s),
    do: do_parse_fd(rest, %{s | ext: "." <> String.trim_leading(ext, ".")})

  defp do_parse_fd(["--max-results", n | rest], s) do
    case Integer.parse(n) do
      {v, ""} when v > 0 -> do_parse_fd(rest, %{s | max_results: v})
      _ -> :fallback
    end
  end

  defp do_parse_fd(["-t", "f" | rest], s), do: do_parse_fd(rest, s)
  defp do_parse_fd(["--type", "f" | rest], s), do: do_parse_fd(rest, s)
  defp do_parse_fd(["-" <> _ | _], _s), do: :fallback
  defp do_parse_fd([pos | rest], %{pattern: nil} = s), do: do_parse_fd(rest, %{s | pattern: pos})
  defp do_parse_fd([pos | rest], %{path: nil} = s), do: do_parse_fd(rest, %{s | path: pos})
  defp do_parse_fd(_, _), do: :fallback

  defp do_parse_find([], s), do: {:ok, s}
  defp do_parse_find(["-type", "f" | rest], s), do: do_parse_find(rest, s)

  defp do_parse_find(["-name", glob | rest], s),
    do: do_parse_find(rest, %{s | pattern: glob_to_regex_str(glob)})

  defp do_parse_find(["-" <> _ | _], _s), do: :fallback
  defp do_parse_find([path | rest], %{path: nil} = s), do: do_parse_find(rest, %{s | path: path})
  defp do_parse_find(_, _), do: :fallback

  defp filter_glob(files, glob) do
    case :re.compile(glob_to_regex_str(glob), [:unicode]) do
      {:ok, mp} ->
        Enum.filter(files, fn
          {rel, _full} -> :re.run(Path.basename(rel), mp, [{:capture, :none}]) == :match
          f -> :re.run(Path.basename(f), mp, [{:capture, :none}]) == :match
        end)

      _ ->
        files
    end
  end

  defp glob_to_regex_str(glob) do
    escaped =
      glob
      |> Regex.escape()
      |> String.replace("\\*", ".*")
      |> String.replace("\\?", ".")

    "^" <> escaped <> "$"
  end

  # --- Sort / Cut / Sed / JQ / Xargs Parsers ---

  defp parse_sort_args(args) do
    do_parse_sort(args, %{
      reverse?: false,
      numeric?: false,
      unique?: false,
      icase?: false,
      key: nil,
      files: []
    })
  end

  defp do_parse_sort([], s), do: {:ok, s}
  defp do_parse_sort(["-r" | rest], s), do: do_parse_sort(rest, %{s | reverse?: true})
  defp do_parse_sort(["-n" | rest], s), do: do_parse_sort(rest, %{s | numeric?: true})

  defp do_parse_sort(["-rn" | rest], s),
    do: do_parse_sort(rest, %{s | reverse?: true, numeric?: true})

  defp do_parse_sort(["-nr" | rest], s),
    do: do_parse_sort(rest, %{s | reverse?: true, numeric?: true})

  defp do_parse_sort(["-u" | rest], s), do: do_parse_sort(rest, %{s | unique?: true})
  defp do_parse_sort(["-f" | rest], s), do: do_parse_sort(rest, %{s | icase?: true})

  defp do_parse_sort(["-k", k | rest], s) do
    case Integer.parse(k) do
      {v, _} when v > 0 -> do_parse_sort(rest, %{s | key: v})
      _ -> :fallback
    end
  end

  defp do_parse_sort(["-" <> _ | _], _s), do: :fallback
  defp do_parse_sort([f | rest], s), do: do_parse_sort(rest, %{s | files: s.files ++ [f]})

  defp sort_key(line, spec) do
    target =
      if spec.key do
        line |> String.split(~r/\s+/, trim: true) |> Enum.at(spec.key - 1, "")
      else
        line
      end

    cond do
      spec.numeric? ->
        case Float.parse(String.trim_leading(target)) do
          {num, _} -> {num, line}
          :error -> {0.0, line}
        end

      spec.icase? ->
        String.downcase(target)

      true ->
        target
    end
  end

  defp parse_cut_args(args) do
    do_parse_cut(args, %{delim: "\t", fields: nil, chars: nil, files: []})
  end

  defp do_parse_cut([], %{fields: nil, chars: nil}), do: :fallback
  defp do_parse_cut([], s), do: {:ok, s}
  defp do_parse_cut(["-d", d | rest], s), do: do_parse_cut(rest, %{s | delim: d})
  defp do_parse_cut(["-d" <> d | rest], s) when d != "", do: do_parse_cut(rest, %{s | delim: d})

  defp do_parse_cut(["-f", f | rest], s) do
    with {:ok, spec} <- parse_index_spec(f), do: do_parse_cut(rest, %{s | fields: spec})
  end

  defp do_parse_cut(["-f" <> f | rest], s) when f != "" do
    with {:ok, spec} <- parse_index_spec(f), do: do_parse_cut(rest, %{s | fields: spec})
  end

  defp do_parse_cut(["-c", c | rest], s) do
    with {:ok, spec} <- parse_index_spec(c), do: do_parse_cut(rest, %{s | chars: spec})
  end

  defp do_parse_cut(["-" <> _ | _], _s), do: :fallback
  defp do_parse_cut([f | rest], s), do: do_parse_cut(rest, %{s | files: s.files ++ [f]})

  defp parse_index_spec(str) do
    parts = String.split(str, ",", trim: true)

    Enum.reduce_while(parts, {:ok, []}, fn part, {:ok, acc} ->
      case String.split(part, "-") do
        [n] ->
          case Integer.parse(n) do
            {v, ""} when v > 0 -> {:cont, {:ok, acc ++ [{:single, v}]}}
            _ -> {:halt, :fallback}
          end

        [a, ""] ->
          case Integer.parse(a) do
            {v, ""} when v > 0 -> {:cont, {:ok, acc ++ [{:from, v}]}}
            _ -> {:halt, :fallback}
          end

        [a, b] ->
          with {va, ""} when va > 0 <- Integer.parse(a),
               {vb, ""} when vb >= va <- Integer.parse(b) do
            {:cont, {:ok, acc ++ [{:range, va, vb}]}}
          else
            _ -> {:halt, :fallback}
          end

        _ ->
          {:halt, :fallback}
      end
    end)
  end

  defp select_indices(list, specs) do
    len = length(list)

    Enum.flat_map(specs, fn
      {:single, i} -> if i <= len, do: [Enum.at(list, i - 1)], else: []
      {:from, i} -> if i <= len, do: Enum.slice(list, (i - 1)..(len - 1)), else: []
      {:range, a, b} -> if a <= len, do: Enum.slice(list, (a - 1)..(min(b, len) - 1)), else: []
    end)
  end

  defp parse_sed_args(args) do
    {quiet?, rest} =
      case args do
        ["-n" | r] -> {true, r}
        r -> {false, r}
      end

    case rest do
      [expr | files] ->
        case parse_sed_expr(expr, quiet?) do
          {:ok, parsed} -> {:ok, %{expr: parsed, files: files}}
          :fallback -> :fallback
        end

      _ ->
        :fallback
    end
  end

  defp parse_sed_expr(<<"s", delim, rest::binary>>, false) do
    d = <<delim>>

    case String.split(rest, d) do
      [pat, rep, flags] ->
        global? = String.contains?(flags, "g")
        opts = if String.contains?(flags, "i"), do: [:caseless, :unicode], else: [:unicode]

        case Regex.compile(pat, opts) do
          {:ok, regex} -> {:ok, {:sub, regex, rep, global?}}
          {:error, _} -> :fallback
        end

      _ ->
        :fallback
    end
  end

  defp parse_sed_expr(expr, true) do
    case Regex.run(~r/\A(\d+),(\d+)p\z/, expr) do
      [_, a, b] -> {:ok, {:print_range, String.to_integer(a), String.to_integer(b)}}
      _ -> :fallback
    end
  end

  defp parse_sed_expr(expr, false) do
    case Regex.run(~r/\A(\d+)d\z/, expr) do
      [_, n] -> {:ok, {:delete_line, String.to_integer(n)}}
      _ -> :fallback
    end
  end

  defp parse_jq_args(args) do
    do_parse_jq(args, %{raw?: false, expr: nil, files: []})
  end

  defp do_parse_jq([], %{expr: nil}), do: :fallback
  defp do_parse_jq([], s), do: {:ok, s}
  defp do_parse_jq(["-r" | rest], s), do: do_parse_jq(rest, %{s | raw?: true})
  defp do_parse_jq(["-c" | rest], s), do: do_parse_jq(rest, s)
  defp do_parse_jq(["-" <> _ | _], _s), do: :fallback

  defp do_parse_jq([expr | rest], %{expr: nil} = s),
    do: do_parse_jq(rest, %{s | expr: String.trim(expr)})

  defp do_parse_jq([f | rest], s), do: do_parse_jq(rest, %{s | files: s.files ++ [f]})

  defp eval_jq(data, "."), do: {:ok, [data]}
  defp eval_jq(data, "keys") when is_map(data), do: {:ok, [Map.keys(data) |> Enum.sort()]}
  defp eval_jq(data, "length") when is_map(data), do: {:ok, [map_size(data)]}
  defp eval_jq(data, "length") when is_list(data), do: {:ok, [length(data)]}
  defp eval_jq(data, "length") when is_binary(data), do: {:ok, [String.length(data)]}
  defp eval_jq(data, "type"), do: {:ok, [jq_type(data)]}

  defp eval_jq(data, expr) do
    if String.contains?(expr, "|") do
      stages = String.split(expr, "|") |> Enum.map(&String.trim/1)

      Enum.reduce_while(stages, {:ok, [data]}, fn stage, {:ok, vals} ->
        next =
          Enum.reduce_while(vals, {:ok, []}, fn v, {:ok, acc} ->
            case eval_jq(v, stage) do
              {:ok, out} -> {:cont, {:ok, acc ++ out}}
              :fallback -> {:halt, :fallback}
            end
          end)

        case next do
          {:ok, _} = ok -> {:cont, ok}
          :fallback -> {:halt, :fallback}
        end
      end)
    else
      case expr do
        "." <> rest -> eval_jq_path([data], rest)
        _ -> :fallback
      end
    end
  end

  defp eval_jq_path(vals, ""), do: {:ok, vals}

  defp eval_jq_path(vals, "[]" <> rest) do
    expanded =
      Enum.flat_map(vals, fn
        l when is_list(l) -> l
        m when is_map(m) -> Map.values(m)
        _ -> []
      end)

    eval_jq_path(expanded, String.trim_leading(rest, "."))
  end

  defp eval_jq_path(vals, "[" <> rest) do
    case Regex.run(~r/\A(\d+)\](.*)\z/, rest) do
      [_, idx_str, tail] ->
        idx = String.to_integer(idx_str)

        next =
          Enum.map(vals, fn
            l when is_list(l) -> Enum.at(l, idx)
            _ -> nil
          end)

        eval_jq_path(next, String.trim_leading(tail, "."))

      _ ->
        :fallback
    end
  end

  defp eval_jq_path(vals, path) do
    case Regex.run(~r/\A([A-Za-z0-9_\-]+)(.*)\z/, path) do
      [_, key, tail] ->
        next =
          Enum.map(vals, fn
            m when is_map(m) -> Map.get(m, key)
            _ -> nil
          end)

        eval_jq_path(next, String.trim_leading(tail, "."))

      _ ->
        :fallback
    end
  end

  defp jq_type(v) when is_nil(v), do: "null"
  defp jq_type(v) when is_boolean(v), do: "boolean"
  defp jq_type(v) when is_number(v), do: "number"
  defp jq_type(v) when is_binary(v), do: "string"
  defp jq_type(v) when is_list(v), do: "array"
  defp jq_type(v) when is_map(v), do: "object"

  defp parse_xargs_args(args) do
    do_parse_xargs(args, %{replace: nil, batch_n: nil, cmd: []})
  end

  defp do_parse_xargs([], %{cmd: []}), do: {:ok, %{replace: nil, batch_n: nil, cmd: ["echo"]}}
  defp do_parse_xargs([], s), do: {:ok, s}
  defp do_parse_xargs(["-I", tok | rest], s), do: do_parse_xargs(rest, %{s | replace: tok})

  defp do_parse_xargs(["-n", n | rest], s) do
    case Integer.parse(n) do
      {v, ""} when v > 0 -> do_parse_xargs(rest, %{s | batch_n: v})
      _ -> :fallback
    end
  end

  defp do_parse_xargs(["-r" | rest], s), do: do_parse_xargs(rest, s)
  defp do_parse_xargs(["-P", _p | rest], s), do: do_parse_xargs(rest, s)
  defp do_parse_xargs(["-" <> _ | _], %{cmd: []}), do: :fallback
  defp do_parse_xargs(rest, s), do: {:ok, %{s | cmd: rest}}

  defp collect_xargs_results(stream) do
    Enum.reduce_while(stream, {:ok, 0, []}, fn
      {:ok, {:ok, %{exit_code: code, output: out}}}, {:ok, acc_code, acc_out} ->
        {:cont, {:ok, if(code != 0, do: code, else: acc_code), [out | acc_out]}}

      {:ok, :fallback}, _ ->
        {:halt, :fallback}

      {:ok, {:error, r}}, _ ->
        {:halt, {:error, r}}

      {:exit, r}, _ ->
        {:halt, {:error, r}}
    end)
    |> case do
      {:ok, code, rev_out} ->
        {:ok, %{exit_code: code, output: IO.iodata_to_binary(Enum.reverse(rev_out))}}

      other ->
        other
    end
  end

  # --- Shared Utility Helpers ---

  defp ok(output), do: {:ok, %{exit_code: 0, output: output}}

  defp split_flags(args, allowed) do
    Enum.split_with(args, fn a -> MapSet.member?(allowed, a) end)
    |> then(fn {fl, pos} -> {MapSet.new(fl), pos} end)
  end

  defp parse_head_tail_args(args, default_n) do
    do_parse_ht(args, default_n, [])
  end

  defp do_parse_ht([], n, files), do: {:ok, n, Enum.reverse(files)}

  defp do_parse_ht(["-n", num | rest], _n, files) do
    case Integer.parse(num) do
      {v, ""} when v >= 0 -> do_parse_ht(rest, v, files)
      _ -> :fallback
    end
  end

  defp do_parse_ht(["-" <> num | rest], _n, files) do
    case Integer.parse(num) do
      {v, ""} when v >= 0 -> do_parse_ht(rest, v, files)
      _ -> :fallback
    end
  end

  defp do_parse_ht([f | rest], n, files), do: do_parse_ht(rest, n, [f | files])

  defp apply_line_window([], stdin, _cwd, _ctx, fun) when is_binary(stdin) do
    ok(fun.(stdin))
  end

  defp apply_line_window([], nil, _cwd, _ctx, _fun), do: ok("")

  defp apply_line_window([single], _stdin, cwd, ctx, fun) do
    with {:ok, text} <- read_text_or_raw(single, cwd, ctx) do
      ok(fun.(text))
    end
  end

  defp apply_line_window(files, _stdin, cwd, ctx, fun) do
    res =
      Enum.reduce_while(files, {:ok, []}, fn f, {:ok, acc} ->
        case read_text_or_raw(f, cwd, ctx) do
          {:ok, text} -> {:cont, {:ok, ["==> #{f} <==\n" <> fun.(text) | acc]}}
          {:error, r} -> {:halt, {:error, r}}
        end
      end)

    with {:ok, rev} <- res, do: ok(Enum.join(Enum.reverse(rev), "\n"))
  end

  defp take_head_lines(_text, 0), do: ""

  defp take_head_lines(text, n) do
    lines = split_nonempty_trailing_lines(text)
    join_lines(Enum.take(lines, n))
  end

  defp take_tail_lines(_text, 0), do: ""

  defp take_tail_lines(text, n) do
    lines = split_nonempty_trailing_lines(text)
    join_lines(Enum.take(lines, -n))
  end

  defp split_nonempty_trailing_lines(""), do: []

  defp split_nonempty_trailing_lines(text) do
    trimmed = String.trim_trailing(text, "\n")

    if trimmed == "",
      do: [],
      else: String.split(trimmed, "\n") |> Enum.map(&String.trim_trailing(&1, "\r"))
  end

  defp join_lines([]), do: ""
  defp join_lines(lines), do: Enum.join(lines, "\n") <> "\n"

  defp maybe_number_lines(text, false), do: text

  defp maybe_number_lines(text, true) do
    text
    |> split_nonempty_trailing_lines()
    |> Enum.with_index(1)
    |> Enum.map(fn {line, idx} -> "#{String.pad_leading(Integer.to_string(idx), 6)}\t#{line}" end)
    |> join_lines()
  end

  defp wc_counts(bin, mode \\ :all) do
    need_lines? = mode == :all or MapSet.member?(mode, "-l")
    need_words? = mode == :all or MapSet.member?(mode, "-w")
    need_bytes? = mode == :all or MapSet.member?(mode, "-c") or MapSet.member?(mode, "-m")

    lines = if need_lines?, do: count_newlines(bin), else: 0
    words = if need_words?, do: bin |> String.split(~r/\s+/, trim: true) |> length(), else: 0
    bytes = if need_bytes?, do: byte_size(bin), else: 0
    {lines, words, bytes}
  end

  defp count_newlines(bin) do
    length(:binary.matches(bin, "\n"))
  end

  defp format_wc_row({l, w, c}, :all, label) do
    base = "#{l} #{w} #{c}"
    if label, do: "#{base} #{label}", else: base
  end

  defp format_wc_row({l, w, c}, flags, label) do
    cols =
      []
      |> then(fn acc ->
        if MapSet.member?(flags, "-l"), do: acc ++ [Integer.to_string(l)], else: acc
      end)
      |> then(fn acc ->
        if MapSet.member?(flags, "-w"), do: acc ++ [Integer.to_string(w)], else: acc
      end)
      |> then(fn acc ->
        if MapSet.member?(flags, "-c") or MapSet.member?(flags, "-m"),
          do: acc ++ [Integer.to_string(c)],
          else: acc
      end)

    base = Enum.join(cols, " ")
    if label, do: "#{base} #{label}", else: base
  end

  defp parse_slice_spec(spec) do
    case Regex.run(~r/\A(.+):(\d+)-(\d+)\z/, spec) do
      [_, file, s, e] -> {:ok, file, String.to_integer(s), String.to_integer(e)}
      _ -> :error
    end
  end

  defp parse_max_bytes_arg(args, default) do
    case Enum.drop_while(args, &(&1 != "--max-bytes")) do
      ["--max-bytes", n | _] ->
        case Integer.parse(n) do
          {v, ""} when v > 0 -> v
          _ -> default
        end

      _ ->
        default
    end
  end

  defp read_stdin_or_files([], stdin, _cwd, _ctx) when is_binary(stdin), do: {:ok, stdin}
  defp read_stdin_or_files([], nil, _cwd, _ctx), do: {:ok, ""}

  defp read_stdin_or_files(files, _stdin, cwd, ctx) do
    with {:ok, chunks} <- read_files_in_order(files, cwd, ctx) do
      {:ok, IO.iodata_to_binary(chunks)}
    end
  end

  defp read_files_in_order(files, cwd, ctx) do
    Enum.reduce_while(files, {:ok, []}, fn f, {:ok, acc} ->
      case read_text_or_raw(f, cwd, ctx) do
        {:ok, bin} -> {:cont, {:ok, [bin | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      err -> err
    end
  end

  defp read_text_or_raw(path_arg, cwd, ctx) do
    if safe_rel_path?(path_arg) do
      now = System.monotonic_time(:millisecond)
      fast_ets_read(Path.join(cwd, path_arg), @max_file_bytes, now)
    else
      with {:ok, canonical} <- resolve_existing_path(path_arg, cwd, ctx) do
        case FileCache.read_redacted_text(canonical, @max_file_bytes, ctx) do
          {:ok, text} ->
            {:ok, text}

          {:error, :binary_file} ->
            FileCache.read_bounded(canonical, @max_file_bytes)

          {:error, _} = err ->
            err
        end
      end
    end
  end

  defp resolve_rel_or_abs(path_arg, cwd) do
    norm = Parser.normalize_path(path_arg)
    if Path.type(norm) == :absolute, do: norm, else: Path.expand(norm, cwd)
  end

  defp safe_rel_path?(p) when is_binary(p) do
    Path.type(p) == :relative and not String.contains?(p, ["..", "\\", <<0>>])
  end

  defp fast_ets_read(full_path, max_bytes, now) do
    case :ets.lookup(FileCache, full_path) do
      [{^full_path, _mtime, size, bytes, expires_at}]
      when expires_at > now and size <= max_bytes ->
        {:ok, bytes}

      _ ->
        FileCache.read_bounded(full_path, max_bytes)
    end
  rescue
    ArgumentError -> FileCache.read_bounded(full_path, max_bytes)
  end

  defp resolve_existing_path(path_arg, cwd, ctx) do
    norm = Parser.normalize_path(path_arg)
    expanded = resolve_rel_or_abs(path_arg, cwd)

    case PathGuard.verify_existing_file(expanded, ctx) do
      {:ok, canonical, _stat} ->
        {:ok, canonical}

      {:error, _} ->
        case PathGuard.verify_directory(expanded, ctx) do
          {:ok, _} = ok ->
            ok

          {:error, reason} ->
            # Keep relative traversal (`../`) strictly blocked, while allowing explicit
            # absolute read-only paths (such as `/tmp/...` or external check/venv paths)
            # to match Tier-3 shell read semantics instead of failing with :symlink_escape.
            if Path.type(norm) == :absolute and not String.contains?(norm, "..") and
                 File.exists?(expanded) do
              {:ok, expanded}
            else
              {:error, reason}
            end
        end
    end
  end

  defp resolve_write_path(path_arg, cwd, ctx) do
    expanded = resolve_rel_or_abs(path_arg, cwd)

    case PathGuard.verify_existing_file(expanded, ctx) do
      {:ok, canonical, _stat} ->
        {:ok, canonical}

      {:error, _} ->
        case PathGuard.verify_directory(expanded, ctx) do
          {:ok, _} = ok -> ok
          {:error, _} -> PathGuard.verify_new(expanded, ctx)
        end
    end
  end

  defp expand_tr_set("[:lower:]"), do: Enum.map(?a..?z, &<<&1>>)
  defp expand_tr_set("[:upper:]"), do: Enum.map(?A..?Z, &<<&1>>)
  defp expand_tr_set("[:digit:]"), do: Enum.map(?0..?9, &<<&1>>)

  defp expand_tr_set(str) do
    do_expand_tr(String.graphemes(str), [])
  end

  defp do_expand_tr([], acc), do: Enum.reverse(acc)

  defp do_expand_tr([<<a>>, "-", <<b>> | rest], acc) when a <= b do
    range = Enum.map(a..b, &<<&1>>) |> Enum.reverse()
    do_expand_tr(rest, range ++ acc)
  end

  defp do_expand_tr([c | rest], acc), do: do_expand_tr(rest, [c | acc])

  defp render_printf(fmt, args) do
    expanded =
      fmt
      |> String.replace("\\n", "\n")
      |> String.replace("\\t", "\t")

    Enum.reduce(args, expanded, fn arg, acc ->
      String.replace(acc, "%s", arg, global: false)
    end)
  end
end
