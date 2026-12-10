defmodule AB.Tools.Native.PathGuard do
  @moduledoc """
  Filesystem symlink canonicalization, scope verification, and bounded file
  reads for native tools.

  `AB.Tools.Policy.authorize_input/4` enforces lexical containment before a tool
  runs. This module adds real-path checks against symlinks and Windows junctions
  so a link inside the worktree cannot escape the authorized scopes, routes
  preflight `stat`/`lstat`/open calls through `AB.Platform.Retry` on Windows
  sharing violations (W6), and bounds file reads to `max_bytes + 1` bytes before
  allocating (W8/W9).
  """

  alias AB.Platform
  alias AB.Platform.Path, as: ABPath
  alias AB.Platform.Retry
  alias AB.Tools.Context

  @max_symlink_hops 40
  @read_chunk_bytes 65_536
  @windows_retries 4
  @windows_delay_ms 10
  @path_cache_table :ab_tools_path_cache
  @path_cache_ttl_ms 1_000
  @path_cache_max_entries 1_024

  @typedoc "Tagged errors returned by path verification and bounded read helpers."
  @type guard_error ::
          :symlink_escape
          | :eloop
          | :enoent
          | :eexist
          | :eisdir
          | :enotdir
          | :file_too_large
          | {:invalid_path, String.t()}
          | File.posix()

  @doc """
  Verifies that an existing path resolves to a regular file inside the actor's
  authorized scopes and worktree.
  """
  @spec verify_existing_file(String.t(), Context.t()) ::
          {:ok, String.t(), File.Stat.t()} | {:error, guard_error()}
  def verify_existing_file(path, %Context{} = context) when is_binary(path) do
    with {:ok, normalized} <- normalize_input_path(path),
         {:ok, canonical, stat} <- fast_canonicalize_existing_file(normalized),
         :ok <- verify_within_context(canonical, context) do
      case stat.type do
        :regular -> {:ok, canonical, stat}
        :directory -> {:error, :eisdir}
        _other -> {:error, :einval}
      end
    end
  end

  defp fast_canonicalize_existing_file(normalized) do
    ensure_path_cache()
    now = System.monotonic_time(:millisecond)
    file_key = {:file, normalized}

    case :ets.lookup(@path_cache_table, file_key) do
      [{^file_key, canonical, stat, expires_at}] when expires_at > now ->
        {:ok, canonical, stat}

      _ ->
        parent = Path.dirname(normalized)

        with {:ok, canon_parent} <- canonicalize_dir_cached(parent),
             candidate = Path.join(canon_parent, Path.basename(normalized)),
             {:ok, %File.Stat{type: :regular} = stat} <- fast_lstat(candidate) do
          put_file_cache(file_key, candidate, stat, now + 500)
          {:ok, candidate, stat}
        else
          _ ->
            with {:ok, canonical} <- canonicalize(normalized),
                 {:ok, stat} <- safe_stat(canonical) do
              {:ok, canonical, stat}
            end
        end
    end
  end

  @doc "Invalidates any cached path/stat entry for `path`."
  @spec invalidate_cache(String.t()) :: :ok
  def invalidate_cache(path) when is_binary(path) do
    if :ets.whereis(@path_cache_table) != :undefined do
      :ets.delete(@path_cache_table, {:file, path})
      :ets.delete(@path_cache_table, path)
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Verifies that an existing path resolves to a directory inside the actor's
  authorized scopes and worktree.
  """
  @spec verify_directory(String.t(), Context.t()) :: {:ok, String.t()} | {:error, guard_error()}
  def verify_directory(path, %Context{} = context) when is_binary(path) do
    with {:ok, normalized} <- normalize_input_path(path),
         {:ok, canonical} <- canonicalize_dir_cached(normalized),
         :ok <- verify_within_context(canonical, context),
         {:ok, stat} <- fast_stat(canonical) do
      if stat.type == :directory do
        {:ok, canonical}
      else
        {:error, :enotdir}
      end
    end
  end

  @doc """
  Verifies that a target path for a new file does not already exist (including
  as a dangling symlink) and that its existing ancestors do not escape the
  authorized scopes via symlinks.
  """
  @spec verify_new(String.t(), Context.t()) :: {:ok, String.t()} | {:error, guard_error()}
  def verify_new(path, %Context{} = context) when is_binary(path) do
    with {:ok, normalized} <- normalize_input_path(path),
         {:ok, canonical} <- canonicalize(normalized),
         :ok <- verify_within_context(canonical, context),
         :ok <- ensure_not_exists(normalized, canonical) do
      {:ok, canonical}
    end
  end

  @doc """
  Reads at most `max_bytes` bytes from `path` using a chunked raw read.

  Stops reading as soon as `max_bytes + 1` bytes are observed and returns
  `{:error, :file_too_large}` without allocating the rest of a growing or
  oversized file. Retries transient Windows sharing violations via
  `AB.Platform.Retry`.
  """
  @spec read_bounded(String.t(), non_neg_integer(), keyword()) ::
          {:ok, binary()} | {:error, guard_error()}
  def read_bounded(path, max_bytes, opts \\ [])
      when is_binary(path) and is_integer(max_bytes) and max_bytes >= 0 and is_list(opts) do
    open_fun = Keyword.get(opts, :open, fn p -> :file.open(p, [:read, :binary, :raw]) end)
    read_fun = Keyword.get(opts, :read, &:file.read/2)
    close_fun = Keyword.get(opts, :close, &:file.close/1)

    with {:ok, io} <- retry_fs(fn -> open_fun.(path) end, :read_open, opts) do
      try do
        read_chunks(io, max_bytes, 0, [], read_fun)
      after
        _ = close_fun.(io)
      end
    end
  end

  @doc """
  Runs `File.stat/1` with `AB.Platform.Retry` on Windows sharing violations.
  """
  @spec safe_stat(String.t(), keyword()) :: {:ok, File.Stat.t()} | {:error, File.posix()}
  def safe_stat(path, opts \\ []) when is_binary(path) and is_list(opts) do
    stat_fun = Keyword.get(opts, :stat, &File.stat/1)
    retry_fs(fn -> stat_fun.(path) end, :stat, opts)
  end

  @doc """
  Runs `File.lstat/1` with `AB.Platform.Retry` on Windows sharing violations.
  """
  @spec safe_lstat(String.t(), keyword()) :: {:ok, File.Stat.t()} | {:error, File.posix()}
  def safe_lstat(path, opts \\ []) when is_binary(path) and is_list(opts) do
    lstat_fun = Keyword.get(opts, :lstat, &File.lstat/1)
    retry_fs(fn -> lstat_fun.(path) end, :lstat, opts)
  end

  @doc """
  Canonicalizes `path` by resolving symlinks component-by-component from the
  filesystem root. Non-existent trailing segments are preserved lexically.
  """
  @spec canonicalize(String.t()) :: {:ok, String.t()} | {:error, guard_error()}
  def canonicalize(path) when is_binary(path) do
    with {:ok, normalized} <- ABPath.normalize(path),
         {:ok, root, segments} <- split_root(normalized) do
      walk(root, segments, 0)
    else
      {:error, _reason} -> {:error, :symlink_escape}
    end
  end

  @doc """
  Returns a display path relative to `worktree` when possible, using forward
  slashes across all operating systems.
  """
  @spec display_path(String.t(), String.t() | nil) :: String.t()
  def display_path(path, nil), do: path

  def display_path(path, worktree) when is_binary(path) and is_binary(worktree) do
    with {:ok, canon_wt} <- canonicalize_dir_cached(worktree),
         {:ok, canon_path} <- canonicalize_dir_cached(path),
         {:ok, true} <- ABPath.within?(canon_wt, canon_path) do
      if ABPath.equal?(canon_wt, canon_path) == {:ok, true} do
        "."
      else
        canon_path
        |> Path.relative_to(canon_wt)
        |> String.replace("\\", "/")
      end
    else
      _other -> String.replace(path, "\\", "/")
    end
  end

  defp read_chunks(io, max_bytes, total, acc, read_fun) do
    remaining = max_bytes - total + 1
    to_read = min(@read_chunk_bytes, remaining)

    case read_fun.(io, to_read) do
      {:ok, chunk} ->
        new_total = total + byte_size(chunk)

        if new_total > max_bytes do
          {:error, :file_too_large}
        else
          read_chunks(io, max_bytes, new_total, [chunk | acc], read_fun)
        end

      :eof ->
        {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary()}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp retry_fs(action, operation, opts) do
    os = Keyword.get(opts, :os, Platform.os_family())
    reasons = if operation == :read_open, do: [:enoent, :eacces, :ebusy], else: [:eacces, :ebusy]

    Retry.windows_fs(action,
      os: os,
      reasons: reasons,
      retries: Keyword.get(opts, :retries, @windows_retries),
      delay_ms: Keyword.get(opts, :delay_ms, @windows_delay_ms),
      sleep: Keyword.get(opts, :sleep, &:timer.sleep/1)
    )
  end

  defp normalize_input_path(path) do
    case ABPath.normalize(path) do
      {:ok, normalized} -> {:ok, normalized}
      {:error, _reason} -> {:error, {:invalid_path, "path"}}
    end
  end

  defp ensure_not_exists(normalized, canonical) do
    case safe_lstat(normalized) do
      {:error, :enoent} ->
        case safe_lstat(canonical) do
          {:error, :enoent} -> :ok
          {:ok, %File.Stat{type: :directory}} -> {:error, :eisdir}
          {:ok, %File.Stat{}} -> {:error, :eexist}
          {:error, reason} -> {:error, reason}
        end

      {:ok, %File.Stat{type: :directory}} ->
        {:error, :eisdir}

      {:ok, %File.Stat{}} ->
        {:error, :eexist}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp verify_within_context(canonical, %Context{
         worktree: worktree,
         actor: %{role: %{path_scopes: scopes}}
       }) do
    with :ok <- verify_within_scopes(canonical, scopes),
         :ok <- verify_within_worktree(canonical, worktree) do
      :ok
    end
  end

  defp verify_within_scopes(_canonical, []), do: {:error, :symlink_escape}

  defp verify_within_scopes(canonical, scopes) do
    if within_any_canonical_scope?(canonical, scopes) do
      :ok
    else
      {:error, :symlink_escape}
    end
  end

  defp verify_within_worktree(_canonical, nil), do: :ok

  defp verify_within_worktree(canonical, worktree) do
    with {:ok, canon_wt} <- canonicalize_dir_cached(worktree),
         {:ok, true} <- ABPath.within?(canon_wt, canonical) do
      :ok
    else
      _other -> {:error, :symlink_escape}
    end
  end

  defp within_any_canonical_scope?(canonical, scopes) do
    Enum.any?(scopes, fn scope ->
      with {:ok, canon_scope} <- canonicalize_dir_cached(scope),
           {:ok, true} <- ABPath.within?(canon_scope, canonical) do
        true
      else
        _other -> false
      end
    end)
  end

  defp canonicalize_dir_cached(path) do
    ensure_path_cache()
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@path_cache_table, path) do
      [{^path, canonical, expires_at}] when expires_at > now ->
        {:ok, canonical}

      _ ->
        with {:ok, canonical} <- canonicalize(path) do
          put_path_cache(path, canonical, now + @path_cache_ttl_ms)
          {:ok, canonical}
        end
    end
  end

  defp ensure_path_cache do
    if :ets.whereis(@path_cache_table) == :undefined do
      try do
        :ets.new(@path_cache_table, [:named_table, :public, :set, {:read_concurrency, true}])
      rescue
        ArgumentError -> :ok
      end
    end

    :ok
  end

  defp put_path_cache(path, canonical, expires_at) do
    if :ets.info(@path_cache_table, :size) >= @path_cache_max_entries do
      :ets.delete_all_objects(@path_cache_table)
    end

    :ets.insert(@path_cache_table, {path, canonical, expires_at})
  rescue
    ArgumentError -> :ok
  end

  defp put_file_cache(key, canonical, stat, expires_at) do
    if :ets.info(@path_cache_table, :size) >= @path_cache_max_entries do
      :ets.delete_all_objects(@path_cache_table)
    end

    :ets.insert(@path_cache_table, {key, canonical, stat, expires_at})
  rescue
    ArgumentError -> :ok
  end

  defp fast_lstat(path) do
    case File.lstat(path) do
      {:error, reason} when reason in [:eacces, :ebusy] -> safe_lstat(path)
      other -> other
    end
  end

  defp fast_stat(path) do
    case File.stat(path) do
      {:error, reason} when reason in [:eacces, :ebusy] -> safe_stat(path)
      other -> other
    end
  end

  defp walk(current, [], _hops), do: {:ok, current}

  defp walk(current, ["." | rest], hops), do: walk(current, rest, hops)

  defp walk(current, [".." | rest], hops) do
    walk(Path.dirname(current), rest, hops)
  end

  defp walk(current, [segment | rest], hops) do
    candidate = Path.join(current, segment)

    case safe_lstat(candidate) do
      {:ok, %File.Stat{type: :symlink}} ->
        follow_symlink(current, candidate, rest, hops)

      {:ok, %File.Stat{}} ->
        walk(candidate, rest, hops)

      {:error, :enoent} ->
        case ABPath.normalize(Path.join([current, segment | rest])) do
          {:ok, normalized} -> {:ok, normalized}
          {:error, _reason} -> {:error, :symlink_escape}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp follow_symlink(_current, _candidate, _rest, hops) when hops >= @max_symlink_hops do
    {:error, :eloop}
  end

  defp follow_symlink(current, candidate, rest, hops) do
    case File.read_link(candidate) do
      {:ok, raw_target} ->
        os = Platform.os_family()
        target = clean_link_target(raw_target, os)

        if unsafe_link_target?(raw_target, os) or unsafe_link_target?(target, os) do
          {:error, :symlink_escape}
        else
          resolved_target =
            case Path.type(target) do
              :absolute -> ABPath.normalize(target)
              :relative -> ABPath.normalize(Path.join(current, target))
              :volumerelative -> {:error, :symlink_escape}
            end

          with {:ok, norm_target} <- resolved_target,
               false <- unsafe_link_target?(norm_target, os),
               {:ok, new_root, target_segs} <- split_root(norm_target) do
            walk(new_root, target_segs ++ rest, hops + 1)
          else
            _other -> {:error, :symlink_escape}
          end
        end

      {:error, _reason} ->
        {:error, :symlink_escape}
    end
  end

  @doc false
  @spec clean_link_target(String.t(), Platform.os_family()) :: String.t()
  def clean_link_target(target, os \\ Platform.os_family()) when is_binary(target) do
    if os == :windows do
      down = String.downcase(target)

      cond do
        String.starts_with?(down, "\\\\?\\unc\\") ->
          "//" <> binary_part(target, 8, byte_size(target) - 8)

        String.starts_with?(down, "\\??\\unc\\") ->
          "//" <> binary_part(target, 8, byte_size(target) - 8)

        String.starts_with?(down, "//?/unc/") ->
          "//" <> binary_part(target, 8, byte_size(target) - 8)

        true ->
          target
          |> String.replace_prefix("\\\\?\\", "")
          |> String.replace_prefix("\\??\\", "")
          |> String.replace_prefix("//?/", "")
      end
    else
      target
    end
  end

  @doc false
  @spec unsafe_link_target?(String.t(), Platform.os_family()) :: boolean()
  def unsafe_link_target?(path, os \\ Platform.os_family()) when is_binary(path) do
    if os == :windows do
      down = String.downcase(path)

      String.starts_with?(down, "\\\\?\\unc\\") or
        String.starts_with?(down, "\\??\\unc\\") or
        String.starts_with?(down, "//?/unc/") or
        String.starts_with?(down, "\\\\?\\globalroot\\") or
        String.starts_with?(down, "\\??\\globalroot\\") or
        String.starts_with?(down, "//?/globalroot/") or
        ((String.starts_with?(path, "\\\\") or String.starts_with?(path, "//")) and
           not String.starts_with?(path, "\\\\?\\") and not String.starts_with?(path, "//?/"))
    else
      false
    end
  end

  defp split_root(path) do
    os = Platform.os_family()

    case Path.split(path) do
      ["/" | rest] when os != :windows ->
        {:ok, "/", rest}

      ["//", server, share | rest] when os == :windows ->
        {:ok, "//" <> server <> "/" <> share, rest}

      [<<drive, ?:, ?/>> = root | rest] when os == :windows and drive in ?a..?z ->
        {:ok, root, rest}

      _other ->
        {:error, :invalid_path}
    end
  end
end
