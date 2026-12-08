defmodule AB.Team.Ownership do
  @moduledoc """
  Disjoint write-ownership validation and runtime write guard for team workers (Rung 18).

  Normalizes relative repository paths across Windows, macOS, and Linux (W11),
  prevents overlapping directory prefixes or case-colliding paths between workers,
  and enforces that every file modified by a worker falls strictly inside its
  declared ownership set.
  """

  alias AB.Platform

  @type ownership_map :: %{String.t() => [String.t()]}

  @doc """
  Normalizes a relative ownership path (forward slashes, no leading `./`, rejects `..`).
  """
  @spec normalize_path(String.t()) :: {:ok, String.t()} | {:error, :invalid_path}
  def normalize_path(path) when is_binary(path) do
    cleaned =
      path
      |> String.trim()
      |> String.replace("\\", "/")
      |> String.trim_leading("./")
      |> String.trim_trailing("/")

    segments = String.split(cleaned, "/", trim: true)

    cond do
      cleaned == "" -> {:error, :invalid_path}
      String.starts_with?(cleaned, "/") -> {:error, :invalid_path}
      Regex.match?(~r/^[A-Za-z]:/, cleaned) -> {:error, :invalid_path}
      Enum.any?(segments, &(&1 in [".", ".."])) -> {:error, :invalid_path}
      true -> {:ok, Enum.join(segments, "/")}
    end
  end

  def normalize_path(_), do: {:error, :invalid_path}

  @doc """
  Validates that every worker's ownership paths are valid and pairwise disjoint
  (no equal paths, no ancestor/descendant overlap, and no case collision on
  case-insensitive platforms).
  """
  @spec validate_disjoint(ownership_map(), keyword()) ::
          {:ok, ownership_map()} | {:error, term()}
  def validate_disjoint(ownership, opts \\ []) when is_map(ownership) do
    case_sensitive? = Keyword.get(opts, :case_sensitive, Platform.os_family() == :linux)

    with {:ok, normalized} <- normalize_all(ownership) do
      pairs =
        for {worker, paths} <- normalized, path <- paths do
          {worker, path, compare_key(path, case_sensitive?)}
        end

      case find_overlap(pairs) do
        nil -> {:ok, normalized}
        conflict -> {:error, {:overlapping_ownership, conflict}}
      end
    end
  end

  @doc """
  Checks whether `worker_id` is permitted to write to `rel_path` under `ownership`.
  """
  @spec check_write_allowed(ownership_map(), String.t(), String.t(), keyword()) ::
          :ok | {:error, {:ownership_violation, String.t(), String.t()} | :invalid_path}
  def check_write_allowed(ownership, worker_id, rel_path, opts \\ [])
      when is_map(ownership) and is_binary(worker_id) and is_binary(rel_path) do
    case_sensitive? = Keyword.get(opts, :case_sensitive, Platform.os_family() == :linux)

    with {:ok, norm_target} <- normalize_path(rel_path) do
      target_key = compare_key(norm_target, case_sensitive?)
      owned = Map.get(ownership, worker_id, [])

      allowed? =
        Enum.any?(owned, fn owned_path ->
          case normalize_path(owned_path) do
            {:ok, norm_owned} ->
              owned_key = compare_key(norm_owned, case_sensitive?)
              covered?(owned_key, target_key)

            _ ->
              false
          end
        end)

      if allowed?, do: :ok, else: {:error, {:ownership_violation, worker_id, norm_target}}
    end
  end

  @doc "Checks whether every path in `touched_paths` is owned by `worker_id`."
  @spec verify_touched_paths(ownership_map(), String.t(), [String.t()], keyword()) ::
          :ok | {:error, term()}
  def verify_touched_paths(ownership, worker_id, touched_paths, opts \\ [])
      when is_list(touched_paths) do
    Enum.reduce_while(touched_paths, :ok, fn path, :ok ->
      case check_write_allowed(ownership, worker_id, path, opts) do
        :ok -> {:cont, :ok}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp normalize_all(ownership) do
    Enum.reduce_while(ownership, {:ok, %{}}, fn {worker, paths}, {:ok, acc} ->
      if is_binary(worker) and worker != "" and is_list(paths) and paths != [] do
        case normalize_path_list(paths) do
          {:ok, norm_list} -> {:cont, {:ok, Map.put(acc, worker, Enum.uniq(norm_list))}}
          {:error, reason} -> {:halt, {:error, {:invalid_worker_paths, worker, reason}}}
        end
      else
        {:halt, {:error, {:invalid_worker_ownership, worker}}}
      end
    end)
  end

  defp normalize_path_list(paths) do
    Enum.reduce_while(paths, {:ok, []}, fn p, {:ok, acc} ->
      case normalize_path(p) do
        {:ok, norm} -> {:cont, {:ok, [norm | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      err -> err
    end
  end

  defp find_overlap(entries) do
    indexed = Enum.with_index(entries)

    Enum.find_value(indexed, fn {{w1, p1, k1}, i} ->
      Enum.find_value(indexed, fn {{w2, p2, k2}, j} ->
        if j > i and w1 != w2 and (covered?(k1, k2) or covered?(k2, k1)) do
          %{worker_a: w1, path_a: p1, worker_b: w2, path_b: p2}
        else
          nil
        end
      end)
    end)
  end

  defp covered?(prefix, target) do
    target == prefix or String.starts_with?(target, prefix <> "/")
  end

  defp compare_key(path, true), do: path
  defp compare_key(path, false), do: String.downcase(path)
end
