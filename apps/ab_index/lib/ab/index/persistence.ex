defmodule AB.Index.Persistence do
  @moduledoc """
  Schema-versioned persistence for code indexes using `AB.Data.BlobStore`
  and `AB.Platform.Files` (W5, W6, W10).
  """

  alias AB.Data.BlobStore
  alias AB.Platform.Files

  @schema_version 1
  @manifest_file "manifest.json"

  @doc "Saves an index snapshot inside `storage_dir` (content-addressed blob + manifest)."
  @spec save(Path.t(), map()) :: {:ok, String.t()} | {:error, term()}
  def save(storage_dir, snapshot) when is_binary(storage_dir) and is_map(snapshot) do
    blobs_dir = Path.join(storage_dir, "blobs")
    manifest_path = Path.join(storage_dir, @manifest_file)

    with :ok <- File.mkdir_p(storage_dir),
         {:ok, store} <- BlobStore.open_disk(blobs_dir),
         payload = :erlang.term_to_binary(%{schema_version: @schema_version, data: snapshot}),
         {:ok, %{digest: digest}} <- BlobStore.put(store, payload),
         manifest =
           JSON.encode!(%{
             "schema_version" => @schema_version,
             "snapshot_digest" => digest
           }),
         {:ok, _} <- Files.write(manifest_path, manifest) do
      {:ok, digest}
    end
  end

  @doc "Loads a previously saved index snapshot from `storage_dir` using safe term decoding."
  @spec load(Path.t()) :: {:ok, map()} | {:error, term()}
  def load(storage_dir) when is_binary(storage_dir) do
    blobs_dir = Path.join(storage_dir, "blobs")
    manifest_path = Path.join(storage_dir, @manifest_file)

    with {:ok, raw_manifest} <- Files.read(manifest_path, retries: 1),
         {:ok, %{"schema_version" => @schema_version, "snapshot_digest" => digest}} <-
           decode_manifest(raw_manifest),
         {:ok, store} <- BlobStore.open_disk(blobs_dir),
         {:ok, payload} <- BlobStore.get(store, digest, verify: true),
         {:ok, %{schema_version: @schema_version, data: data}} <- safe_decode_term(payload) do
      {:ok, data}
    else
      {:ok, %{"schema_version" => other}} -> {:error, {:unsupported_schema_version, other}}
      {:error, _} = err -> err
      _ -> {:error, :corrupt_manifest}
    end
  end

  defp decode_manifest(raw) do
    {:ok, JSON.decode!(raw)}
  rescue
    _ -> {:error, :corrupt_manifest}
  end

  defp safe_decode_term(bin) do
    {:ok, :erlang.binary_to_term(bin, [:safe])}
  rescue
    _ -> {:error, :corrupt_snapshot}
  end
end
