defmodule AB.Data.BlobStore.Disk do
  @moduledoc """
  Cross-platform, streaming, content-addressed blob store on disk.

  Blobs are stored as immutable files under `<root>/blobs/<d0..1>/<d2..3>/<digest>`
  using strictly lowercase hexadecimal ASCII paths. The store root must be a
  service-controlled directory without untrusted parent symlinks. Shard and
  target links are rejected via `lstat/1`.

  Reads are verified: `get/3` checks the digest by default and
  `reduce_verified/5` returns `{:ok, acc}` only after the digest matched at
  end of file. There is no unverified read stream.

  ## Publication and durability guarantees

    * `put/2` publishes blobs using `AB.Platform.Files.write_new/3`, which stages
      in the target shard directory, flushes bytes with `sync/1`, verifies
      `close/1`, and publishes with a same-filesystem hard link that never
      replaces an existing blob.
    * `put_stream/2` and `put_file/2` stream large inputs in fixed-size chunks
      through `<root>/tmp/`, track active staging files so `prune_tmp/1` never
      deletes a live writer's file, check both `sync/1` and `close/1` before
      publication, and publish with the same fail-closed hard-link no-replace
      semantics.
    * On any deduplication path (pre-existing target or `{:error, :eexist}` after
      publication), the existing blob's SHA-256 digest is verified on disk before
      returning `:existing`; corrupted files return `{:error, {:corrupted, ...}}`.
    * Power-loss guarantee: staged blob bytes are flushed with `sync/1` before
      publication. Visibility of the published directory entry after sudden power
      loss depends on filesystem crash recovery, matching `AB.Platform.Files`.

  Emits `:telemetry` events `[:ab, :data, :blob, :put]`,
  `[:ab, :data, :blob, :get]`, `[:ab, :data, :blob, :stream]`,
  `[:ab, :data, :blob, :verify]`, `[:ab, :data, :blob, :delete]`,
  `[:ab, :data, :blob, :prune]`, `[:ab, :data, :blob, :retry]`, and
  `[:ab, :data, :blob, :cleanup_failed]`.
  """

  @behaviour AB.Data.BlobStore

  require Logger

  alias AB.Data.BlobStore
  alias AB.Data.BlobStore.FS.Local
  alias AB.Data.BlobStore.TmpTracker
  alias AB.Data.Hash
  alias AB.Data.Telemetry
  alias AB.Platform
  alias AB.Platform.Files, as: PlatformFiles
  alias AB.Platform.Files.Adapter, as: PlatformAdapter
  alias AB.Platform.Path, as: PlatformPath

  @default_chunk_size 65_536
  @default_max_get_bytes 16 * 1024 * 1024
  @default_max_retries 3
  @default_retry_base_ms 10
  @default_retry_max_ms 200
  @windows_lock_errors [:eacces, :ebusy, :etxtbsy]
  @unix_lock_errors [:ebusy, :etxtbsy]

  @enforce_keys [:root, :blobs_dir, :tmp_dir]
  defstruct [
    :root,
    :blobs_dir,
    :tmp_dir,
    chunk_size: @default_chunk_size,
    max_blob_bytes: :infinity,
    max_get_bytes: @default_max_get_bytes,
    max_retries: @default_max_retries,
    retry_base_ms: @default_retry_base_ms,
    retry_max_ms: @default_retry_max_ms,
    sleep_fn: &:timer.sleep/1,
    os_family: &Platform.os_family/0,
    fs: Local
  ]

  @typedoc "Disk blob store handle."
  @type t :: %__MODULE__{
          root: Path.t(),
          blobs_dir: Path.t(),
          tmp_dir: Path.t(),
          chunk_size: pos_integer(),
          max_blob_bytes: pos_integer() | :infinity,
          max_get_bytes: pos_integer() | :infinity,
          max_retries: non_neg_integer(),
          retry_base_ms: non_neg_integer(),
          retry_max_ms: non_neg_integer(),
          sleep_fn: (non_neg_integer() -> term()),
          os_family: (-> Platform.os_family()),
          fs: module()
        }

  @typedoc "Options for `open/2`."
  @type open_option ::
          {:chunk_size, pos_integer()}
          | {:max_blob_bytes, pos_integer() | :infinity}
          | {:max_get_bytes, pos_integer() | :infinity}
          | {:max_retries, non_neg_integer()}
          | {:retry_base_ms, non_neg_integer()}
          | {:retry_max_ms, non_neg_integer()}
          | {:sleep_fn, (non_neg_integer() -> term())}
          | {:os_family, (-> Platform.os_family())}
          | {:fs, module()}

  @doc "Returns the default in-memory read limit for `get/3` (16 MiB)."
  @spec default_max_get_bytes() :: pos_integer()
  def default_max_get_bytes, do: @default_max_get_bytes

  @doc """
  Opens a disk blob store at `root`, creating `<root>/blobs` and `<root>/tmp`
  when absent.
  """
  @spec open(Path.t(), [open_option()]) :: {:ok, t()} | {:error, term()}
  def open(root, opts \\ []) when is_list(opts) do
    with :ok <- validate_root(root),
         {:ok, normalized_root} <- PlatformPath.normalize(root),
         {:ok, cfg} <- parse_open_opts(opts) do
      init_dirs(normalized_root, cfg)
    end
  end

  @doc "Returns the on-disk path for a validated digest, or `{:error, :invalid_digest}`."
  @spec path_for(t(), term()) :: {:ok, Path.t()} | {:error, :invalid_digest}
  def path_for(%__MODULE__{} = store, digest) do
    with {:ok, canonical} <- Hash.parse(digest) do
      {:ok, blob_path(store, canonical)}
    end
  end

  @impl AB.Data.BlobStore
  @spec put(t(), iodata()) :: BlobStore.put_response()
  def put(%__MODULE__{} = store, data) when is_binary(data) or is_list(data) do
    start = System.monotonic_time()

    result =
      with {:ok, size} <- measure_iodata(data),
           :ok <- check_max_blob_bytes(size, store.max_blob_bytes) do
        digest = Hash.sha256(data)
        target = blob_path(store, digest)
        publish_iodata(store, data, target, digest, size)
      end

    emit_put_telemetry(start, :iodata, result)
    result
  end

  def put(%__MODULE__{}, _other) do
    Telemetry.emit(
      [:ab, :data, :blob, :put],
      %{duration: 0, bytes: 0},
      %{result: :error, status: nil, source: :iodata, reason: :invalid_data}
    )

    {:error, :invalid_data}
  end

  @impl AB.Data.BlobStore
  @spec put_stream(t(), Enumerable.t()) :: BlobStore.put_response()
  def put_stream(%__MODULE__{} = store, enumerable) do
    start = System.monotonic_time()
    result = do_put_stream(store, enumerable)
    emit_put_telemetry(start, :stream, result)
    result
  end

  @impl AB.Data.BlobStore
  @spec put_file(t(), Path.t()) :: BlobStore.put_response()
  def put_file(%__MODULE__{} = store, source_path) when is_binary(source_path) do
    start = System.monotonic_time()

    result =
      case with_lock_retry(store, :stat, fn -> store.fs.stat(source_path) end) do
        {:ok, %File.Stat{type: :regular, size: file_size}} ->
          with :ok <- check_max_blob_bytes(file_size, store.max_blob_bytes) do
            ingest_regular_file(store, source_path)
          end

        {:ok, %File.Stat{type: :directory}} ->
          {:error, :eisdir}

        {:ok, %File.Stat{type: _other}} ->
          {:error, :einval}

        {:error, reason} ->
          {:error, reason}
      end

    emit_put_telemetry(start, :file, result)
    result
  end

  def put_file(%__MODULE__{}, _other) do
    Telemetry.emit(
      [:ab, :data, :blob, :put],
      %{duration: 0, bytes: 0},
      %{result: :error, status: nil, source: :file, reason: :invalid_path}
    )

    {:error, :invalid_path}
  end

  @impl AB.Data.BlobStore
  @spec get(t(), BlobStore.digest_ref(), [BlobStore.get_option()]) ::
          {:ok, binary()} | {:error, term()}
  def get(%__MODULE__{} = store, digest, opts \\ []) when is_list(opts) do
    start = System.monotonic_time()
    verify? = Keyword.get(opts, :verify, true)
    max_bytes = Keyword.get(opts, :max_bytes, store.max_get_bytes)
    result = do_get(store, digest, verify?, max_bytes)
    emit_get_telemetry(start, verify?, result)
    result
  end

  @impl AB.Data.BlobStore
  @spec reduce_verified(
          t(),
          BlobStore.digest_ref(),
          acc,
          (binary(), acc -> {:cont, acc} | {:halt, acc}),
          [BlobStore.stream_option()]
        ) :: BlobStore.verified_stream_result(acc)
        when acc: var
  def reduce_verified(%__MODULE__{} = store, digest, acc, fun, opts \\ [])
      when is_function(fun, 2) and is_list(opts) do
    start = System.monotonic_time()
    chunk_size = Keyword.get(opts, :chunk_size, store.chunk_size)

    {result, bytes, verified?} =
      if is_integer(chunk_size) and chunk_size >= 1 do
        do_reduce_verified(store, digest, acc, fun, chunk_size)
      else
        {{:error, {:invalid_option, :chunk_size}}, 0, false}
      end

    {status, reason_tag} =
      case result do
        {:ok, _final} -> {:ok, nil}
        {:halted, _partial} -> {:halted, nil}
        {:error, reason} -> {:error, Telemetry.error_tag(reason)}
      end

    Telemetry.emit(
      [:ab, :data, :blob, :stream],
      %{duration: Telemetry.duration_since(start), bytes: bytes},
      %{result: status, verified: verified?, reason: reason_tag}
    )

    result
  end

  @impl AB.Data.BlobStore
  @spec exists?(t(), term()) :: boolean()
  def exists?(%__MODULE__{} = store, digest) do
    match?({:ok, _info}, stat(store, digest))
  end

  @impl AB.Data.BlobStore
  @spec stat(t(), term()) :: {:ok, BlobStore.blob_info()} | {:error, term()}
  def stat(%__MODULE__{} = store, digest) do
    with {:ok, canonical} <- Hash.parse(digest),
         {:ok, _target, size} <- stat_regular_blob(store, canonical) do
      {:ok, %{digest: canonical, size: size}}
    end
  end

  @impl AB.Data.BlobStore
  @spec verify(t(), term()) :: :ok | {:error, term()}
  def verify(%__MODULE__{} = store, digest) do
    start = System.monotonic_time()

    result =
      with {:ok, canonical} <- Hash.parse(digest),
           {:ok, target, _size} <- stat_regular_blob(store, canonical),
           {:ok, actual} <- hash_path(store, target) do
        if :crypto.hash_equals(actual, canonical) do
          :ok
        else
          log_corruption(canonical, actual)
          {:error, {:corrupted, canonical, actual}}
        end
      end

    {status, reason_tag} =
      case result do
        :ok -> {:ok, nil}
        {:error, reason} -> {:error, Telemetry.error_tag(reason)}
      end

    Telemetry.emit(
      [:ab, :data, :blob, :verify],
      %{duration: Telemetry.duration_since(start)},
      %{result: status, reason: reason_tag}
    )

    result
  end

  @impl AB.Data.BlobStore
  @spec delete(t(), term()) :: :ok | {:error, term()}
  def delete(%__MODULE__{} = store, digest) do
    start = System.monotonic_time()

    result =
      with {:ok, canonical} <- Hash.parse(digest),
           :ok <- verify_store_tree_no_symlinks(store, canonical) do
        target = blob_path(store, canonical)

        case with_lock_retry(store, :delete, fn -> store.fs.rm(target) end) do
          :ok -> :ok
          {:error, :enoent} -> {:error, :not_found}
          {:error, reason} -> {:error, reason}
        end
      end

    {status, reason_tag} =
      case result do
        :ok -> {:ok, nil}
        {:error, reason} -> {:error, Telemetry.error_tag(reason)}
      end

    Telemetry.emit(
      [:ab, :data, :blob, :delete],
      %{duration: Telemetry.duration_since(start)},
      %{result: status, reason: reason_tag}
    )

    result
  end

  @impl AB.Data.BlobStore
  @spec list(t()) :: {:ok, [Hash.digest()]} | {:error, term()}
  def list(%__MODULE__{} = store) do
    with {:ok, level1} <- ls_dir(store, store.blobs_dir),
         {:ok, digests} <- collect_level1_digests(store, level1, []) do
      {:ok, Enum.sort(digests)}
    end
  end

  @doc """
  Removes orphaned staging files from `<root>/tmp/` (`*.tmp`) and shard
  directories under `<root>/blobs/` (`.ab-write-*`), for example after a crash.

  Skips any staging file owned by a live writer process. Returns
  `{:ok, removed_count}`.
  """
  @spec prune_tmp(t()) :: {:ok, non_neg_integer()} | {:error, File.posix()}
  def prune_tmp(%__MODULE__{} = store) do
    start = System.monotonic_time()

    result =
      with {:ok, tmp_removed} <- prune_tmp_dir(store),
           {:ok, shard_removed} <- prune_shard_stages(store) do
        {:ok, tmp_removed + shard_removed}
      end

    {status, removed_count, reason_tag} =
      case result do
        {:ok, count} -> {:ok, count, nil}
        {:error, reason} -> {:error, 0, Telemetry.error_tag(reason)}
      end

    Telemetry.emit(
      [:ab, :data, :blob, :prune],
      %{duration: Telemetry.duration_since(start), removed: removed_count},
      %{result: status, reason: reason_tag}
    )

    result
  end

  # --- Option Validation & Setup ---

  defp validate_root(root) when is_binary(root) and byte_size(root) > 0, do: :ok
  defp validate_root(_other), do: {:error, :invalid_root}

  defp parse_open_opts(opts) do
    cfg = %{
      chunk_size: Keyword.get(opts, :chunk_size, @default_chunk_size),
      max_blob_bytes: Keyword.get(opts, :max_blob_bytes, :infinity),
      max_get_bytes: Keyword.get(opts, :max_get_bytes, @default_max_get_bytes),
      max_retries: Keyword.get(opts, :max_retries, @default_max_retries),
      retry_base_ms: Keyword.get(opts, :retry_base_ms, @default_retry_base_ms),
      retry_max_ms: Keyword.get(opts, :retry_max_ms, @default_retry_max_ms),
      sleep_fn: Keyword.get(opts, :sleep_fn, &:timer.sleep/1),
      os_family: Keyword.get(opts, :os_family, &Platform.os_family/0),
      fs: Keyword.get(opts, :fs, Local)
    }

    cond do
      not is_integer(cfg.chunk_size) or cfg.chunk_size < 1 ->
        {:error, {:invalid_option, :chunk_size}}

      not valid_byte_limit?(cfg.max_blob_bytes) ->
        {:error, {:invalid_option, :max_blob_bytes}}

      not valid_byte_limit?(cfg.max_get_bytes) ->
        {:error, {:invalid_option, :max_get_bytes}}

      not is_integer(cfg.max_retries) or cfg.max_retries < 0 ->
        {:error, {:invalid_option, :max_retries}}

      not is_integer(cfg.retry_base_ms) or cfg.retry_base_ms < 0 ->
        {:error, {:invalid_option, :retry_base_ms}}

      not is_integer(cfg.retry_max_ms) or cfg.retry_max_ms < 0 ->
        {:error, {:invalid_option, :retry_max_ms}}

      not is_function(cfg.sleep_fn, 1) ->
        {:error, {:invalid_option, :sleep_fn}}

      not is_function(cfg.os_family, 0) ->
        {:error, {:invalid_option, :os_family}}

      not is_atom(cfg.fs) ->
        {:error, {:invalid_option, :fs}}

      true ->
        {:ok, cfg}
    end
  end

  defp valid_byte_limit?(:infinity), do: true
  defp valid_byte_limit?(n) when is_integer(n) and n >= 1, do: true
  defp valid_byte_limit?(_other), do: false

  defp init_dirs(root, cfg) do
    blobs_dir = Path.join(root, "blobs")
    tmp_dir = Path.join(root, "tmp")

    store = %__MODULE__{
      root: root,
      blobs_dir: blobs_dir,
      tmp_dir: tmp_dir,
      chunk_size: cfg.chunk_size,
      max_blob_bytes: cfg.max_blob_bytes,
      max_get_bytes: cfg.max_get_bytes,
      max_retries: cfg.max_retries,
      retry_base_ms: cfg.retry_base_ms,
      retry_max_ms: cfg.retry_max_ms,
      sleep_fn: cfg.sleep_fn,
      os_family: cfg.os_family,
      fs: cfg.fs
    }

    case with_lock_retry(store, :lstat, fn -> store.fs.lstat(root) end) do
      {:ok, %File.Stat{type: :regular}} ->
        {:error, :enotdir}

      {:ok, %File.Stat{type: :symlink}} ->
        {:error, :symlink_not_allowed}

      {:ok, %File.Stat{type: :directory}} ->
        create_store_dirs(store)

      {:ok, %File.Stat{}} ->
        {:error, :enotdir}

      {:error, :enoent} ->
        create_store_dirs(store)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp create_store_dirs(store) do
    with :ok <- with_lock_retry(store, :mkdir_p, fn -> store.fs.mkdir_p(store.blobs_dir) end),
         :ok <- with_lock_retry(store, :mkdir_p, fn -> store.fs.mkdir_p(store.tmp_dir) end) do
      {:ok, store}
    end
  end

  # --- Core Write & Publication Paths ---

  defp publish_iodata(store, data, target, digest, size) do
    with :ok <- verify_store_tree_no_symlinks(store, digest) do
      case probe_existing_blob(store, target, digest, size) do
        :absent ->
          write_new_blob(store, data, target, digest, size)

        other ->
          other
      end
    end
  end

  defp write_new_blob(store, data, target, digest, size) do
    with :ok <- ensure_shard_dir(store, Path.dirname(target)) do
      stage_token = make_ref()

      write_result =
        try do
          PlatformFiles.write_new(target, data, platform_file_opts(store, stage_token))
        after
          TmpTracker.unregister_token(stage_token)
        end

      case write_result do
        {:ok, _published} ->
          {:ok, %{digest: digest, size: size, status: :created}}

        {:error, :eexist} ->
          verify_existing_blob(store, target, digest, size)

        {:error, reason} ->
          log_write_failure(:put, reason)
          {:error, reason}
      end
    end
  end

  defp platform_file_opts(store, stage_token) do
    fs = store.fs

    open = fn path, modes ->
      TmpTracker.register(path, stage_token)

      case fs.open(path, modes) do
        {:ok, io} ->
          {:ok, io}

        {:error, reason} ->
          TmpTracker.unregister(path)
          {:error, reason}
      end
    end

    remove = fn path ->
      result = fs.rm(path)
      if result in [:ok, {:error, :enoent}], do: TmpTracker.unregister(path)
      result
    end

    # write_new/3 never reads or renames, so those adapter fields keep defaults.
    adapter = %PlatformAdapter{
      os_family: store.os_family,
      lstat: &fs.lstat/1,
      open: open,
      write: &fs.write/2,
      sync: &fs.sync/1,
      close: &fs.close/1,
      chmod: &fs.chmod/2,
      link: &fs.link/2,
      remove: remove,
      sleep: store.sleep_fn
    }

    [
      adapter: adapter,
      retries: min(store.max_retries, 8),
      delay_ms: min(store.retry_base_ms, 250)
    ]
  end

  defp do_put_stream(store, enumerable) do
    with {:ok, tmp_path, io} <- open_tmp(store) do
      try do
        stream_result = write_stream_and_close(store, io, enumerable)

        case stream_result do
          {:ok, digest, size} ->
            target = blob_path(store, digest)
            publish_staged_tmp(store, tmp_path, target, digest, size)

          {:error, reason} ->
            log_write_failure(:put_stream, reason)
            {:error, reason}
        end
      after
        cleanup_tmp_file(store, tmp_path, :put_stream)
      end
    end
  end

  defp write_stream_and_close(store, io, enumerable) do
    result =
      try do
        write_stream_chunks(store, io, enumerable)
      rescue
        error -> {:error, {:stream_error, Exception.message(error)}}
      catch
        kind, reason ->
          _ = store.fs.close(io)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    closed = store.fs.close(io)

    case {result, closed} do
      {{:ok, digest, size}, :ok} -> {:ok, digest, size}
      {{:ok, _digest, _size}, {:error, close_reason}} -> {:error, close_reason}
      {{:error, reason}, _closed} -> {:error, reason}
    end
  end

  defp ingest_regular_file(store, source_path) do
    open_fun = fn -> store.fs.open(source_path, [:read, :binary, :raw]) end

    with {:ok, src} <- with_lock_retry(store, :open, open_fun) do
      try do
        copy_handle_to_store(store, src)
      after
        _ = store.fs.close(src)
      end
    end
  end

  defp copy_handle_to_store(store, src) do
    with {:ok, tmp_path, dst} <- open_tmp(store) do
      try do
        copy_result = pump_and_close_dst(store, src, dst, store.max_blob_bytes)

        case copy_result do
          {:ok, digest, size} ->
            publish_staged_tmp(store, tmp_path, blob_path(store, digest), digest, size)

          {:error, reason} ->
            log_write_failure(:put_file, reason)
            {:error, reason}
        end
      after
        cleanup_tmp_file(store, tmp_path, :put_file)
      end
    end
  end

  defp pump_and_close_dst(store, src, dst, max_bytes) do
    result =
      try do
        pump_io(store, src, dst, Hash.init(), 0, max_bytes)
      catch
        kind, reason ->
          _ = store.fs.close(dst)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    closed = store.fs.close(dst)

    case {result, closed} do
      {{:ok, digest, size}, :ok} -> {:ok, digest, size}
      {{:ok, _digest, _size}, {:error, close_reason}} -> {:error, close_reason}
      {{:error, reason}, _closed} -> {:error, reason}
    end
  end

  defp publish_staged_tmp(store, tmp_path, target, digest, size) do
    with :ok <- verify_store_tree_no_symlinks(store, digest) do
      case probe_existing_blob(store, target, digest, size) do
        :absent ->
          with :ok <- ensure_shard_dir(store, Path.dirname(target)) do
            link_into_place(store, tmp_path, target, digest, size)
          end

        other ->
          other
      end
    end
  end

  defp link_into_place(store, tmp_path, target, digest, size) do
    case with_lock_retry(store, :link, fn -> store.fs.link(tmp_path, target) end) do
      :ok ->
        {:ok, %{digest: digest, size: size, status: :created}}

      {:error, :eexist} ->
        verify_existing_blob(store, target, digest, size)

      {:error, reason} when reason in [:enotsup, :eopnotsupp, :enosys, :eperm] ->
        {:error, {:hard_links_unavailable, reason}}

      {:error, :einval} ->
        if store.os_family.() == :windows do
          {:error, {:hard_links_unavailable, :einval}}
        else
          {:error, :einval}
        end

      {:error, reason} ->
        log_write_failure(:link, reason)
        {:error, reason}
    end
  end

  defp probe_existing_blob(store, target, digest, size) do
    case with_lock_retry(store, :lstat, fn -> store.fs.lstat(target) end) do
      {:ok, %File.Stat{type: :regular}} ->
        verify_existing_blob(store, target, digest, size)

      {:ok, %File.Stat{type: :symlink}} ->
        {:error, :symlink_not_allowed}

      {:ok, %File.Stat{type: :directory}} ->
        {:error, :eisdir}

      {:ok, %File.Stat{}} ->
        {:error, :einval}

      {:error, :enoent} ->
        :absent

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp verify_existing_blob(store, target, digest, size) do
    case hash_path(store, target) do
      {:ok, actual} ->
        if :crypto.hash_equals(actual, digest) do
          {:ok, %{digest: digest, size: size, status: :existing}}
        else
          log_corruption(digest, actual)
          {:error, {:corrupted, digest, actual}}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # --- Core Read & Stream Paths ---

  defp do_get(store, digest, verify?, max_bytes) do
    if valid_byte_limit?(max_bytes) do
      with {:ok, canonical} <- Hash.parse(digest),
           {:ok, target, size} <- stat_regular_blob(store, canonical),
           :ok <- check_max_get_bytes(size, max_bytes),
           {:ok, bytes, actual_digest} <- read_bounded_blob(store, target, max_bytes, verify?) do
        if verify? do
          if :crypto.hash_equals(actual_digest, canonical) do
            {:ok, bytes}
          else
            log_corruption(canonical, actual_digest)
            {:error, {:corrupted, canonical, actual_digest}}
          end
        else
          {:ok, bytes}
        end
      end
    else
      {:error, {:invalid_option, :max_bytes}}
    end
  end

  defp read_bounded_blob(store, target, max_bytes, hash?) do
    open_fun = fn -> store.fs.open(target, [:read, :binary, :raw]) end

    with {:ok, io} <- with_lock_retry(store, :open, open_fun) do
      try do
        hash_state = if hash?, do: Hash.init(), else: nil
        read_chunks_bounded(store, io, max_bytes, 0, [], hash_state)
      after
        _ = store.fs.close(io)
      end
    end
  end

  defp read_chunks_bounded(store, io, max_bytes, total, chunks, hash_state) do
    read_size = bounded_chunk_size(store.chunk_size, max_bytes, total)

    case with_lock_retry(store, :read, fn -> store.fs.read_chunk(io, read_size) end) do
      {:ok, chunk} ->
        next_total = total + byte_size(chunk)

        case check_max_get_bytes(next_total, max_bytes) do
          :ok ->
            next_hash = if hash_state, do: Hash.update(hash_state, chunk), else: nil
            read_chunks_bounded(store, io, max_bytes, next_total, [chunk | chunks], next_hash)

          {:error, reason} ->
            {:error, reason}
        end

      :eof ->
        bytes = chunks |> Enum.reverse() |> IO.iodata_to_binary()
        digest = if hash_state, do: Hash.final(hash_state), else: nil
        {:ok, bytes, digest}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp bounded_chunk_size(chunk_size, :infinity, _total), do: chunk_size

  defp bounded_chunk_size(chunk_size, max_bytes, total) do
    # Read at most one byte past remaining allowance so oversized files are
    # detected immediately without buffering unbounded data in memory.
    min(chunk_size, max(max_bytes - total + 1, 1))
  end

  defp do_reduce_verified(store, digest, acc, fun, chunk_size) do
    with {:ok, canonical} <- Hash.parse(digest),
         {:ok, target, _size} <- stat_regular_blob(store, canonical),
         open_fun = fn -> store.fs.open(target, [:read, :binary, :raw]) end,
         {:ok, io} <- with_lock_retry(store, :open, open_fun) do
      try do
        reduce_io_verified(store, io, canonical, chunk_size, acc, fun, Hash.init(), 0)
      after
        _ = store.fs.close(io)
      end
    else
      {:error, reason} -> {{:error, reason}, 0, false}
    end
  end

  defp reduce_io_verified(store, io, canonical, chunk_size, acc, fun, hash_state, bytes) do
    case with_lock_retry(store, :read, fn -> store.fs.read_chunk(io, chunk_size) end) do
      {:ok, chunk} ->
        next_bytes = bytes + byte_size(chunk)
        next_hash = Hash.update(hash_state, chunk)

        case fun.(chunk, acc) do
          {:cont, next_acc} ->
            reduce_io_verified(
              store,
              io,
              canonical,
              chunk_size,
              next_acc,
              fun,
              next_hash,
              next_bytes
            )

          {:halt, final_acc} ->
            {{:halted, final_acc}, next_bytes, false}
        end

      :eof ->
        actual = Hash.final(hash_state)

        if :crypto.hash_equals(actual, canonical) do
          {{:ok, acc}, bytes, true}
        else
          log_corruption(canonical, actual)
          {{:error, {:corrupted, canonical, actual}}, bytes, false}
        end

      {:error, reason} ->
        {{:error, reason}, bytes, false}
    end
  end

  # --- Shared Filesystem & Integrity Helpers ---

  defp stat_regular_blob(store, canonical) do
    with :ok <- verify_store_tree_no_symlinks(store, canonical) do
      target = blob_path(store, canonical)

      case with_lock_retry(store, :lstat, fn -> store.fs.lstat(target) end) do
        {:ok, %File.Stat{type: :regular, size: size}} -> {:ok, target, size}
        {:ok, %File.Stat{type: :symlink}} -> {:error, :symlink_not_allowed}
        {:ok, %File.Stat{}} -> {:error, :not_found}
        {:error, :enoent} -> {:error, :not_found}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp verify_store_tree_no_symlinks(store, canonical) do
    <<shard1::binary-size(2), shard2::binary-size(2), _rest::binary>> = canonical
    p1 = Path.join(store.blobs_dir, shard1)
    p2 = Path.join(p1, shard2)

    Enum.reduce_while([store.blobs_dir, p1, p2], :ok, fn dir, :ok ->
      case with_lock_retry(store, :lstat, fn -> store.fs.lstat(dir) end) do
        {:ok, %File.Stat{type: :symlink}} -> {:halt, {:error, :symlink_not_allowed}}
        {:ok, %File.Stat{type: :directory}} -> {:cont, :ok}
        {:ok, %File.Stat{}} -> {:halt, {:error, :enotdir}}
        {:error, :enoent} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp ensure_shard_dir(store, dir) do
    case with_lock_retry(store, :mkdir_p, fn -> store.fs.mkdir_p(dir) end) do
      :ok ->
        :ok

      {:error, reason} ->
        log_write_failure(:mkdir_p, reason)
        {:error, reason}
    end
  end

  defp check_max_blob_bytes(_size, :infinity), do: :ok
  defp check_max_blob_bytes(size, max) when size <= max, do: :ok
  defp check_max_blob_bytes(size, max), do: {:error, {:blob_too_large, size, max}}

  defp check_max_get_bytes(_size, :infinity), do: :ok
  defp check_max_get_bytes(size, max) when size <= max, do: :ok
  defp check_max_get_bytes(size, max), do: {:error, {:blob_too_large, size, max}}

  defp blob_path(store, canonical_digest) do
    <<shard1::binary-size(2), shard2::binary-size(2), _rest::binary>> = canonical_digest
    Path.join([store.blobs_dir, shard1, shard2, canonical_digest])
  end

  defp regular_blob?(store, path) do
    match?(
      {:ok, %File.Stat{type: :regular}},
      with_lock_retry(store, :lstat, fn -> store.fs.lstat(path) end)
    )
  end

  defp measure_iodata(data) do
    try do
      {:ok, IO.iodata_length(data)}
    rescue
      ArgumentError -> {:error, :invalid_data}
    end
  end

  defp write_stream_chunks(store, io, enumerable) do
    result =
      Enum.reduce_while(enumerable, {:ok, Hash.init(), 0}, fn chunk, {:ok, hash_state, size} ->
        with {:ok, chunk_len} <- iodata_len(chunk),
             :ok <- check_max_blob_bytes(size + chunk_len, store.max_blob_bytes),
             :ok <- store.fs.write(io, chunk) do
          {:cont, {:ok, Hash.update(hash_state, chunk), size + chunk_len}}
        else
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)

    case result do
      {:ok, hash_state, size} ->
        with :ok <- sync_file(store, io) do
          {:ok, Hash.final(hash_state), size}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp iodata_len(chunk) when is_binary(chunk) or is_list(chunk) do
    try do
      {:ok, IO.iodata_length(chunk)}
    rescue
      ArgumentError -> {:error, :invalid_chunk}
    end
  end

  defp iodata_len(_other), do: {:error, :invalid_chunk}

  defp pump_io(store, src, dst, hash_state, size, max_bytes) do
    case with_lock_retry(store, :read, fn -> store.fs.read_chunk(src, store.chunk_size) end) do
      {:ok, chunk} ->
        next_size = size + byte_size(chunk)

        with :ok <- check_max_blob_bytes(next_size, max_bytes),
             :ok <- store.fs.write(dst, chunk) do
          next_hash = Hash.update(hash_state, chunk)
          pump_io(store, src, dst, next_hash, next_size, max_bytes)
        end

      :eof ->
        with :ok <- sync_file(store, dst) do
          {:ok, Hash.final(hash_state), size}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp open_tmp(store) do
    with :ok <- with_lock_retry(store, :mkdir_p, fn -> store.fs.mkdir_p(store.tmp_dir) end) do
      tmp_name = "blob-" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower) <> ".tmp"
      tmp_path = Path.join(store.tmp_dir, tmp_name)
      TmpTracker.register(tmp_path)
      open_fun = fn -> store.fs.open(tmp_path, [:write, :exclusive, :binary, :raw]) end

      case with_lock_retry(store, :stage_open, open_fun) do
        {:ok, io} ->
          case maybe_restrict_tmp_mode(store, tmp_path) do
            :ok ->
              {:ok, tmp_path, io}

            {:error, reason} ->
              _ = store.fs.close(io)
              cleanup_tmp_file(store, tmp_path, :stage_open)
              {:error, reason}
          end

        {:error, reason} ->
          TmpTracker.unregister(tmp_path)
          {:error, reason}
      end
    end
  end

  defp maybe_restrict_tmp_mode(store, tmp_path) do
    if store.os_family.() == :windows do
      :ok
    else
      store.fs.chmod(tmp_path, 0o600)
    end
  end

  defp cleanup_tmp_file(store, tmp_path, operation) do
    _ = remove_tmp_with_telemetry(store, tmp_path, operation)
    TmpTracker.unregister(tmp_path)
    :ok
  end

  defp remove_tmp_with_telemetry(store, tmp_path, operation) do
    case with_lock_retry(store, :stage_cleanup, fn -> store.fs.rm(tmp_path) end) do
      :ok ->
        :ok

      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        Telemetry.emit(
          [:ab, :data, :blob, :cleanup_failed],
          %{count: 1},
          %{operation: operation, reason: Telemetry.error_tag(reason)}
        )

        Logger.warning("blob staging file cleanup failed",
          rung: :ab_data,
          operation: operation,
          reason: reason
        )

        {:error, reason}
    end
  end

  defp hash_path(store, path) do
    open_fun = fn -> store.fs.open(path, [:read, :binary, :raw]) end

    case with_lock_retry(store, :open, open_fun) do
      {:ok, io} ->
        try do
          hash_io(store, io, Hash.init())
        after
          _ = store.fs.close(io)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp hash_io(store, io, state) do
    case with_lock_retry(store, :read, fn -> store.fs.read_chunk(io, store.chunk_size) end) do
      {:ok, chunk} -> hash_io(store, io, Hash.update(state, chunk))
      :eof -> {:ok, Hash.final(state)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp with_lock_retry(store, operation, fun) do
    lock_errors =
      if store.os_family.() == :windows, do: @windows_lock_errors, else: @unix_lock_errors

    do_lock_retry(store, operation, fun, lock_errors, 0)
  end

  defp do_lock_retry(store, operation, fun, lock_errors, attempt) do
    case fun.() do
      {:error, reason} ->
        if reason in lock_errors do
          if attempt < store.max_retries do
            delay = retry_delay_ms(store, attempt)

            Telemetry.emit(
              [:ab, :data, :blob, :retry],
              %{attempt: attempt + 1, delay_ms: delay},
              %{operation: operation, reason: reason}
            )

            store.sleep_fn.(delay)
            do_lock_retry(store, operation, fun, lock_errors, attempt + 1)
          else
            Logger.warning("blob store operation failed after lock retries",
              rung: :ab_data,
              operation: operation,
              reason: reason,
              attempts: attempt + 1
            )

            {:error, reason}
          end
        else
          {:error, reason}
        end

      other ->
        other
    end
  end

  defp retry_delay_ms(store, attempt) do
    delay = store.retry_base_ms * Integer.pow(2, min(attempt, 30))
    min(delay, store.retry_max_ms)
  end

  defp collect_level1_digests(_store, [], acc), do: {:ok, acc}

  defp collect_level1_digests(store, [d1 | rest], acc) do
    if two_lower_hex?(d1) do
      p1 = Path.join(store.blobs_dir, d1)

      case lstat_entry(store, p1) do
        {:ok, :directory} ->
          with {:ok, level2} <- ls_dir(store, p1),
               {:ok, next_acc} <- collect_level2_digests(store, d1, p1, level2, acc) do
            collect_level1_digests(store, rest, next_acc)
          end

        {:ok, _other} ->
          collect_level1_digests(store, rest, acc)

        {:error, reason} ->
          {:error, reason}
      end
    else
      collect_level1_digests(store, rest, acc)
    end
  end

  defp collect_level2_digests(_store, _d1, _p1, [], acc), do: {:ok, acc}

  defp collect_level2_digests(store, d1, p1, [d2 | rest], acc) do
    if two_lower_hex?(d2) do
      p2 = Path.join(p1, d2)

      case lstat_entry(store, p2) do
        {:ok, :directory} ->
          with {:ok, entries} <- ls_dir(store, p2),
               {:ok, next_acc} <- collect_shard_digests(store, d1 <> d2, p2, entries, acc) do
            collect_level2_digests(store, d1, p1, rest, next_acc)
          end

        {:ok, _other} ->
          collect_level2_digests(store, d1, p1, rest, acc)

        {:error, reason} ->
          {:error, reason}
      end
    else
      collect_level2_digests(store, d1, p1, rest, acc)
    end
  end

  defp collect_shard_digests(_store, _prefix, _p2, [], acc), do: {:ok, acc}

  defp collect_shard_digests(store, prefix, p2, [entry | rest], acc) do
    if Hash.valid?(entry) and String.starts_with?(entry, prefix) do
      case lstat_entry(store, Path.join(p2, entry)) do
        {:ok, :regular} ->
          collect_shard_digests(store, prefix, p2, rest, [entry | acc])

        {:ok, _other} ->
          collect_shard_digests(store, prefix, p2, rest, acc)

        {:error, reason} ->
          {:error, reason}
      end
    else
      collect_shard_digests(store, prefix, p2, rest, acc)
    end
  end

  defp prune_tmp_dir(store) do
    with {:ok, entries} <- ls_dir(store, store.tmp_dir) do
      removed =
        Enum.reduce(entries, 0, fn entry, count ->
          if String.ends_with?(entry, ".tmp") do
            maybe_prune_file(store, Path.join(store.tmp_dir, entry), count)
          else
            count
          end
        end)

      {:ok, removed}
    end
  end

  defp prune_shard_stages(store) do
    with {:ok, level1} <- ls_dir(store, store.blobs_dir) do
      prune_level1_shards(store, level1, 0)
    end
  end

  defp prune_level1_shards(_store, [], count), do: {:ok, count}

  defp prune_level1_shards(store, [d1 | rest], count) do
    if two_lower_hex?(d1) do
      p1 = Path.join(store.blobs_dir, d1)

      case lstat_entry(store, p1) do
        {:ok, :directory} ->
          with {:ok, level2} <- ls_dir(store, p1),
               {:ok, next_count} <- prune_level2_shards(store, p1, level2, count) do
            prune_level1_shards(store, rest, next_count)
          end

        {:ok, _other} ->
          prune_level1_shards(store, rest, count)

        {:error, reason} ->
          {:error, reason}
      end
    else
      prune_level1_shards(store, rest, count)
    end
  end

  defp prune_level2_shards(_store, _p1, [], count), do: {:ok, count}

  defp prune_level2_shards(store, p1, [d2 | rest], count) do
    if two_lower_hex?(d2) do
      p2 = Path.join(p1, d2)

      case lstat_entry(store, p2) do
        {:ok, :directory} ->
          with {:ok, entries} <- ls_dir(store, p2) do
            next_count =
              Enum.reduce(entries, count, fn entry, acc ->
                if String.starts_with?(entry, ".ab-write-") do
                  maybe_prune_file(store, Path.join(p2, entry), acc)
                else
                  acc
                end
              end)

            prune_level2_shards(store, p1, rest, next_count)
          end

        {:ok, _other} ->
          prune_level2_shards(store, p1, rest, count)

        {:error, reason} ->
          {:error, reason}
      end
    else
      prune_level2_shards(store, p1, rest, count)
    end
  end

  defp maybe_prune_file(store, full, count) do
    if not TmpTracker.active?(full) and regular_blob?(store, full) do
      case with_lock_retry(store, :prune, fn -> store.fs.rm(full) end) do
        :ok -> count + 1
        _other -> count
      end
    else
      count
    end
  end

  defp sync_file(store, io) do
    store.fs.sync(io)
  end

  defp ls_dir(store, dir) do
    case with_lock_retry(store, :ls, fn -> store.fs.ls(dir) end) do
      {:ok, entries} -> {:ok, entries}
      {:error, reason} when reason in [:enoent, :enotdir] -> {:ok, []}
      {:error, reason} -> {:error, reason}
    end
  end

  defp lstat_entry(store, path) do
    case with_lock_retry(store, :lstat, fn -> store.fs.lstat(path) end) do
      {:ok, %File.Stat{type: type}} -> {:ok, type}
      {:error, :enoent} -> {:ok, :missing}
      {:error, reason} -> {:error, reason}
    end
  end

  defp two_lower_hex?(<<a, b>>), do: lower_hex_char?(a) and lower_hex_char?(b)
  defp two_lower_hex?(_other), do: false
  defp lower_hex_char?(c), do: c in ?0..?9 or c in ?a..?f

  defp emit_put_telemetry(start, source, result) do
    {status_atom, blob_status, bytes, reason_tag} =
      case result do
        {:ok, %{size: size, status: s}} -> {:ok, s, size, nil}
        {:error, reason} -> {:error, nil, 0, Telemetry.error_tag(reason)}
      end

    Telemetry.emit(
      [:ab, :data, :blob, :put],
      %{duration: Telemetry.duration_since(start), bytes: bytes},
      %{result: status_atom, status: blob_status, source: source, reason: reason_tag}
    )
  end

  defp emit_get_telemetry(start, verify?, result) do
    {status_atom, bytes, reason_tag} =
      case result do
        {:ok, bin} -> {:ok, byte_size(bin), nil}
        {:error, reason} -> {:error, 0, Telemetry.error_tag(reason)}
      end

    Telemetry.emit(
      [:ab, :data, :blob, :get],
      %{duration: Telemetry.duration_since(start), bytes: bytes},
      %{result: status_atom, verify: verify?, reason: reason_tag}
    )
  end

  defp log_corruption(expected, actual) do
    Logger.warning("blob integrity mismatch detected",
      rung: :ab_data,
      expected_digest: expected,
      actual_digest: actual
    )
  end

  defp log_write_failure(operation, reason)
       when reason in [:enospc, :erofs, :eio, :eacces, :ebusy, :etxtbsy] do
    Logger.warning("blob store write failed",
      rung: :ab_data,
      operation: operation,
      reason: reason
    )
  end

  defp log_write_failure(_operation, _reason), do: :ok
end
