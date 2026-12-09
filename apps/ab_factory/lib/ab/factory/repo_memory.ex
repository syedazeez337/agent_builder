defmodule AB.Factory.RepoMemory do
  @moduledoc """
  Proof-gated compound repository execution memory (#137).

  Persists a verified per-repository execution profile (toolchain environment,
  fast targeted test template, full verification command, and empirical
  source-to-test file mappings) atomically via `AB.Platform.Files`.

  Memory entries are **only** promoted when backed by a passing
  `AB.Factory.Proof` receipt, preventing hallucinated or stale commands from
  polluting future runs.
  """

  alias AB.Factory.Proof
  alias AB.Observe.Telemetry
  alias AB.Platform.Files

  @type profile :: %{
          required(String.t()) => term()
        }

  @doc "Loads the verified repo memory profile for `repo_key` under `root`, or returns an empty profile."
  @spec load(Path.t(), String.t()) :: {:ok, profile()} | {:error, term()}
  def load(root, repo_key) when is_binary(root) and is_binary(repo_key) do
    path = memory_path(root, repo_key)

    case File.read(path) do
      {:ok, raw} ->
        case JSON.decode(raw) do
          {:ok, %{} = map} ->
            Telemetry.execute([:ab, :factory, :repo_memory, :hit], %{count: 1}, %{
              repo: repo_key
            })

            {:ok, map}

          _ ->
            {:error, :corrupt_repo_memory}
        end

      {:error, :enoent} ->
        {:ok, default_profile(repo_key)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Promotes `updates` into `repo_key`'s memory **only** if `proof` has passed
  every recorded check (`Proof.all_passed?(proof) == true`).
  """
  @spec promote(Path.t(), String.t(), map(), Proof.t()) ::
          {:ok, profile()} | {:error, :unverified_proof | term()}
  def promote(root, repo_key, updates, %Proof{} = proof)
      when is_binary(root) and is_binary(repo_key) and is_map(updates) do
    if Proof.all_passed?(proof) do
      with {:ok, current} <- load(root, repo_key),
           merged = merge_profile(current, updates),
           path = memory_path(root, repo_key),
           :ok <- File.mkdir_p(Path.dirname(path)),
           {:ok, _} <- Files.write(path, JSON.encode!(merged)) do
        Telemetry.execute([:ab, :factory, :repo_memory, :promote], %{count: 1}, %{
          repo: repo_key
        })

        {:ok, merged}
      end
    else
      {:error, :unverified_proof}
    end
  end

  @doc """
  Renders a deterministic `<250`-token prompt block suitable for `snapshot["base"]`
  (zero cache busting across issues on the same repo).
  """
  @spec render_context(profile()) :: String.t()
  def render_context(%{} = profile) do
    parts =
      []
      |> maybe_add("Fast test command", profile["fast_test_cmd"])
      |> maybe_add("Full verification command", profile["full_check_cmd"])
      |> maybe_add_env(profile["toolchain_env"])
      |> maybe_add_map(profile["source_to_tests"])
      |> Enum.reverse()

    if parts == [] do
      ""
    else
      ["[Verified Repo Execution Profile]" | parts]
      |> Enum.join("\n")
      |> String.slice(0, 1_000)
    end
  end

  defp default_profile(repo_key) do
    %{
      "schema_version" => 1,
      "repo" => repo_key,
      "fast_test_cmd" => nil,
      "full_check_cmd" => nil,
      "toolchain_env" => %{},
      "source_to_tests" => %{}
    }
  end

  defp merge_profile(current, updates) do
    env = Map.merge(current["toolchain_env"] || %{}, Map.get(updates, "toolchain_env", %{}))

    src_map =
      Map.merge(current["source_to_tests"] || %{}, Map.get(updates, "source_to_tests", %{}), fn
        _k, v1, v2 -> Enum.uniq(List.wrap(v1) ++ List.wrap(v2)) |> Enum.take(5)
      end)

    current
    |> Map.put("fast_test_cmd", Map.get(updates, "fast_test_cmd") || current["fast_test_cmd"])
    |> Map.put("full_check_cmd", Map.get(updates, "full_check_cmd") || current["full_check_cmd"])
    |> Map.put("toolchain_env", env)
    |> Map.put("source_to_tests", src_map)
  end

  defp memory_path(root, repo_key) do
    safe = String.replace(repo_key, ~r/[^a-zA-Z0-9._-]/, "_")
    Path.join([root, "repo_memory", "#{safe}.json"])
  end

  defp maybe_add(acc, _label, nil), do: acc
  defp maybe_add(acc, _label, ""), do: acc
  defp maybe_add(acc, label, val), do: ["- #{label}: `#{val}`" | acc]

  defp maybe_add_env(acc, env) when is_map(env) and map_size(env) > 0 do
    rendered = Enum.sort(env) |> Enum.map_join(", ", fn {k, v} -> "#{k}=#{v}" end)
    ["- Toolchain env: `#{rendered}`" | acc]
  end

  defp maybe_add_env(acc, _), do: acc

  defp maybe_add_map(acc, map) when is_map(map) and map_size(map) > 0 do
    sample =
      map
      |> Enum.sort()
      |> Enum.take(6)
      |> Enum.map_join("; ", fn {src, tests} ->
        "#{src} -> #{Enum.join(List.wrap(tests), ",")}"
      end)

    ["- Known source->test map: #{sample}" | acc]
  end

  defp maybe_add_map(acc, _), do: acc
end
