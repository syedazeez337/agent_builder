defmodule AB.Data.BlobStore do
  @moduledoc """
  Behaviour and facade for content-addressed blob storage.

  Blobs are immutable payloads addressed by their canonical lowercase SHA-256
  hex digest. Identical payloads deduplicate to a single stored blob after
  verifying existing content integrity.

  The default implementation is `AB.Data.BlobStore.Disk`, which publishes
  immutable blobs via `AB.Platform.Files.write_new/3` (fail-closed, hard-link
  no-replace, fsynced), streams large inputs in chunks, verifies existing blobs
  before acknowledging deduplication, and emits `:telemetry` events at every
  boundary. Other rungs can mock this behaviour or plug in custom stores via
  `{module, state}` handles.
  """

  alias AB.Data.BlobStore.Disk
  alias AB.Data.Hash
  alias AB.Data.JSON

  @typedoc "A disk store struct or a `{module, state}` pair implementing this behaviour."
  @type store :: Disk.t() | {module(), term()}

  @typedoc "Metadata returned by `put/2`, `put_stream/2`, and `put_file/2`."
  @type put_result :: %{
          digest: Hash.digest(),
          size: non_neg_integer(),
          status: :created | :existing
        }

  @typedoc "Metadata returned by `stat/2`."
  @type blob_info :: %{
          digest: Hash.digest(),
          size: non_neg_integer()
        }

  @typedoc "Options for `get/3`."
  @type get_option ::
          {:verify, boolean()}
          | {:max_bytes, pos_integer() | :infinity}

  @typedoc "Options for `reduce_verified/5`."
  @type stream_option :: {:chunk_size, pos_integer()}

  @typedoc "Digest reference accepted by read and query operations."
  @type digest_ref :: Hash.digest() | Hash.tagged_digest()

  @typedoc "Result of a write operation."
  @type put_response :: {:ok, put_result()} | {:error, term()}

  @typedoc "Result of streaming and verifying a blob through a reducer."
  @type verified_stream_result(acc) :: {:ok, acc} | {:halted, acc} | {:error, term()}

  @callback put(term(), iodata()) :: put_response()
  @callback put_stream(term(), Enumerable.t()) :: put_response()
  @callback put_file(term(), Path.t()) :: put_response()
  @callback get(term(), digest_ref(), [get_option()]) :: {:ok, binary()} | {:error, term()}
  @callback reduce_verified(
              term(),
              digest_ref(),
              acc,
              (binary(), acc -> {:cont, acc} | {:halt, acc}),
              [stream_option()]
            ) :: verified_stream_result(acc)
            when acc: var
  @callback exists?(term(), term()) :: boolean()
  @callback stat(term(), term()) :: {:ok, blob_info()} | {:error, term()}
  @callback verify(term(), term()) :: :ok | {:error, term()}
  @callback delete(term(), term()) :: :ok | {:error, term()}
  @callback list(term()) :: {:ok, [Hash.digest()]} | {:error, term()}

  @doc "Opens (and initializes if needed) a disk-backed content-addressed blob store."
  @spec open_disk(Path.t(), [Disk.open_option()]) :: {:ok, Disk.t()} | {:error, term()}
  def open_disk(root, opts \\ []) do
    Disk.open(root, opts)
  end

  @doc "Stores binary or iodata content, deduplicating verified identical payloads."
  @spec put(store(), iodata()) :: put_response()
  def put(%Disk{} = store, data), do: Disk.put(store, data)
  def put({mod, state}, data), do: mod.put(state, data)

  @doc "Streams chunks into the store while computing SHA-256 in a single pass."
  @spec put_stream(store(), Enumerable.t()) :: put_response()
  def put_stream(%Disk{} = store, enumerable), do: Disk.put_stream(store, enumerable)
  def put_stream({mod, state}, enumerable), do: mod.put_stream(state, enumerable)

  @doc "Ingests a regular file from disk into the blob store."
  @spec put_file(store(), Path.t()) :: put_response()
  def put_file(%Disk{} = store, path), do: Disk.put_file(store, path)
  def put_file({mod, state}, path), do: mod.put_file(state, path)

  @doc "Encodes `term` as canonical JSON and stores it as a deduplicated blob."
  @spec put_json(store(), term()) :: put_response()
  def put_json(store, term) do
    with {:ok, iodata} <- JSON.encode_to_iodata(term, canonical: true) do
      put(store, iodata)
    end
  end

  @doc "Reads a blob by digest, verifying SHA-256 integrity by default."
  @spec get(store(), digest_ref(), [get_option()]) :: {:ok, binary()} | {:error, term()}
  def get(store, digest, opts \\ [])
  def get(%Disk{} = store, digest, opts), do: Disk.get(store, digest, opts)
  def get({mod, state}, digest, opts), do: mod.get(state, digest, opts)

  @doc "Reads, verifies, and JSON-decodes a stored JSON blob."
  @spec get_json(store(), digest_ref(), [JSON.decode_option()]) ::
          {:ok, term()} | {:error, term()}
  def get_json(store, digest, opts \\ []) do
    with {:ok, bytes} <- get(store, digest, verify: true) do
      JSON.decode(bytes, opts)
    end
  end

  @doc """
  Streams a stored blob through `fun` while computing SHA-256 in a single pass.

  Returns `{:ok, acc}` only after reaching EOF and verifying the digest matches,
  `{:halted, acc}` if `fun` halts early (unverified), or `{:error, reason}` on
  I/O failure or digest corruption.
  """
  @spec reduce_verified(
          store(),
          digest_ref(),
          acc,
          (binary(), acc -> {:cont, acc} | {:halt, acc}),
          [stream_option()]
        ) :: verified_stream_result(acc)
        when acc: var
  def reduce_verified(store, digest, acc, fun, opts \\ [])

  def reduce_verified(%Disk{} = store, digest, acc, fun, opts) do
    Disk.reduce_verified(store, digest, acc, fun, opts)
  end

  def reduce_verified({mod, state}, digest, acc, fun, opts) do
    mod.reduce_verified(state, digest, acc, fun, opts)
  end

  @doc "Returns `true` if a blob with `digest` exists in the store."
  @spec exists?(store(), term()) :: boolean()
  def exists?(%Disk{} = store, digest), do: Disk.exists?(store, digest)
  def exists?({mod, state}, digest), do: mod.exists?(state, digest)

  @doc "Returns size and canonical digest metadata for a stored blob."
  @spec stat(store(), term()) :: {:ok, blob_info()} | {:error, term()}
  def stat(%Disk{} = store, digest), do: Disk.stat(store, digest)
  def stat({mod, state}, digest), do: mod.stat(state, digest)

  @doc "Streams a stored blob from disk and verifies its SHA-256 digest."
  @spec verify(store(), term()) :: :ok | {:error, term()}
  def verify(%Disk{} = store, digest), do: Disk.verify(store, digest)
  def verify({mod, state}, digest), do: mod.verify(state, digest)

  @doc "Deletes a stored blob by digest."
  @spec delete(store(), term()) :: :ok | {:error, term()}
  def delete(%Disk{} = store, digest), do: Disk.delete(store, digest)
  def delete({mod, state}, digest), do: mod.delete(state, digest)

  @doc "Lists all stored canonical digests in deterministic sorted order."
  @spec list(store()) :: {:ok, [Hash.digest()]} | {:error, term()}
  def list(%Disk{} = store), do: Disk.list(store)
  def list({mod, state}), do: mod.list(state)
end
