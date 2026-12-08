defmodule AB.Team.Store do
  @moduledoc """
  Durable schema-versioned checkpoint store for team runs using `AB.Data.BlobStore`
  and `AB.Platform.Files` (B3, W1, W2, W10).

  Every `:gen_statem` phase transition, frozen plan, acknowledgement, objection,
  task outcome, verification receipt, and verdict is persisted atomically before
  replying so a process crash or node restart resumes at the exact phase without
  repeating completed tasks.
  """

  alias AB.Data.BlobStore
  alias AB.Platform.Files

  @schema_version 1

  @doc "Persists a team run state snapshot under `root/.ab_team/<run_id>/`."
  @spec save(Path.t(), String.t(), atom(), map()) :: {:ok, String.t()} | {:error, term()}
  def save(root, run_id, phase, data)
      when is_binary(root) and is_binary(run_id) and is_atom(phase) and is_map(data) do
    dir = run_dir(root, run_id)
    blobs_dir = Path.join(dir, "blobs")
    checkpoint_path = Path.join(dir, "checkpoint.json")

    # Strip non-serializable transient fields (pids/refs) before persisting.
    clean_data = Map.drop(data, [:active_tasks, :task_monitors, :worker_runner])

    with :ok <- File.mkdir_p(dir),
         {:ok, store} <- BlobStore.open_disk(blobs_dir),
         payload =
           :erlang.term_to_binary(%{
             schema_version: @schema_version,
             phase: phase,
             data: clean_data
           }),
         {:ok, %{digest: digest}} <- BlobStore.put(store, payload),
         manifest =
           JSON.encode!(%{
             "schema_version" => @schema_version,
             "run_id" => run_id,
             "phase" => Atom.to_string(phase),
             "digest" => digest
           }),
         {:ok, _} <- Files.write(checkpoint_path, manifest) do
      {:ok, digest}
    end
  end

  @doc "Loads the last persisted `{phase, data}` checkpoint for `run_id`."
  @spec load(Path.t(), String.t()) :: {:ok, {atom(), map()}} | {:error, term()}
  def load(root, run_id) when is_binary(root) and is_binary(run_id) do
    dir = run_dir(root, run_id)
    blobs_dir = Path.join(dir, "blobs")
    checkpoint_path = Path.join(dir, "checkpoint.json")

    with {:ok, raw} <- Files.read(checkpoint_path, retries: 1),
         {:ok, %{"schema_version" => @schema_version, "digest" => digest}} <- decode_json(raw),
         {:ok, store} <- BlobStore.open_disk(blobs_dir),
         {:ok, payload} <- BlobStore.get(store, digest, verify: true),
         {:ok, %{schema_version: @schema_version, phase: phase, data: data}} <-
           safe_decode_term(payload) do
      {:ok, {phase, data}}
    else
      {:ok, %{"schema_version" => other}} -> {:error, {:unsupported_schema_version, other}}
      {:error, _} = err -> err
      _ -> {:error, :corrupt_checkpoint}
    end
  end

  @doc "Returns the storage directory for `run_id`."
  @spec run_dir(Path.t(), String.t()) :: Path.t()
  def run_dir(root, run_id), do: Path.join([root, ".ab_team", run_id])

  defp decode_json(raw) do
    {:ok, JSON.decode!(raw)}
  rescue
    _ -> {:error, :corrupt_checkpoint}
  end

  defp safe_decode_term(bin) do
    {:ok, :erlang.binary_to_term(bin, [:safe])}
  rescue
    _ -> {:error, :corrupt_checkpoint}
  end
end
