defmodule AB.Index.BenchAdapter do
  @moduledoc """
  Implements `AB.Bench.Adapter` for `AB.Index` (Rung 20), storing any scratch
  artifacts inside `root/.ab_bench_index` and releasing all ETS handles on `close/1`.
  """

  @doc "Builds a fresh index for the benchmark fixture repository at `root`."
  @spec index(Path.t()) :: {:ok, AB.Index.t()} | {:error, term()}
  def index(root) when is_binary(root) do
    AB.Index.build(root, respect_gitignore: false, exclude_dirs: [".ab_bench_index"])
  end

  @doc "Executes a benchmark query (`:definition`, `:callees`, `:dynamic_callers`, `:search`)."
  @spec query(AB.Index.t(), %{kind: atom(), input: String.t()}) ::
          {:ok, [String.t()]} | {:error, term()}
  def query(%AB.Index{} = idx, %{kind: :definition, input: symbol}) when is_binary(symbol) do
    case AB.Index.get_component(idx, symbol) do
      {:ok, %{callable?: true, id: id}} -> {:ok, [id]}
      _ -> {:ok, []}
    end
  end

  def query(%AB.Index{} = idx, %{kind: :callees, input: symbol}) when is_binary(symbol) do
    {:ok, AB.Index.callees(idx, symbol)}
  end

  def query(%AB.Index{} = idx, %{kind: :dynamic_callers, input: module_name})
      when is_binary(module_name) do
    {:ok, AB.Index.dynamic_callers(idx, module_name)}
  end

  def query(%AB.Index{} = idx, %{kind: :search, input: term}) when is_binary(term) do
    results =
      idx
      |> AB.Index.search(term, callable_only: true)
      |> Enum.map(& &1.component.id)

    {:ok, results}
  end

  def query(_idx, other), do: {:error, {:unsupported_query, other}}

  @doc "Incrementally refreshes the benchmark index after file changes."
  @spec refresh(AB.Index.t(), [AB.Index.change()]) :: {:ok, AB.Index.t()} | {:error, term()}
  def refresh(%AB.Index{} = idx, changes) when is_list(changes) do
    AB.Index.refresh(idx, changes)
  end

  @doc "Closes the benchmark index handle and releases ETS tables."
  @spec close(AB.Index.t()) :: :ok
  def close(%AB.Index{} = idx), do: AB.Index.close(idx)
end
