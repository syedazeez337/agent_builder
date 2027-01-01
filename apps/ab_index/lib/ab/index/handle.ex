defmodule AB.Index.Handle do
  @moduledoc """
  Lightweight, zero-copy ETS generation handle for `AB.Index` (#165, Phase 3).

  Allows `inspect` and agent tools to query symbol definitions, references,
  file outlines, BM25 full-text search, and call-graph neighbors directly from
  the concurrent ETS read model in <5 ms with zero GenServer serialization and
  zero OS process spawns.
  """

  alias AB.Index.{BM25, Component}

  @type t :: %__MODULE__{
          repo_id: String.t(),
          root: String.t(),
          generation: pos_integer(),
          ets: :ets.table()
        }

  @enforce_keys [:repo_id, :root, :generation, :ets]
  defstruct [:repo_id, :root, :generation, :ets]

  @doc "Looks up a component by exact canonical ID."
  @spec get_component(t(), String.t()) :: {:ok, Component.t()} | :error
  def get_component(%__MODULE__{ets: ets}, id) when is_binary(id) do
    ets_lookup(ets, {:component, id})
  end

  @doc "Finds symbol definitions matching `symbol` (by exact ID or short name)."
  @spec definitions(t(), String.t()) :: [Component.t()]
  def definitions(%__MODULE__{ets: ets}, symbol) when is_binary(symbol) do
    case ets_lookup(ets, {:component, symbol}) do
      {:ok, comp} ->
        [comp]

      :error ->
        case ets_lookup(ets, {:by_name, symbol}) do
          {:ok, comps} -> comps
          :error -> []
        end
    end
  end

  @doc "Returns sorted components defined in `rel_path` (file outline)."
  @spec file_outline(t(), String.t()) :: [Component.t()]
  def file_outline(%__MODULE__{ets: ets}, rel_path) when is_binary(rel_path) do
    norm = rel_path |> String.replace("\\", "/") |> String.trim_leading("./")

    case ets_lookup(ets, {:file_components, norm}) do
      {:ok, comps} -> comps
      :error -> []
    end
  end

  @doc "Returns direct call-graph references to `symbol_id`."
  @spec references(t(), String.t()) :: [
          %{from: String.t(), path: String.t() | nil, line: pos_integer() | nil, kind: atom()}
        ]
  def references(%__MODULE__{ets: ets}, symbol_id) when is_binary(symbol_id) do
    case ets_lookup(ets, {:references, symbol_id}) do
      {:ok, refs} -> refs
      :error -> []
    end
  end

  @doc "Returns direct callers of `symbol_id`."
  @spec callers(t(), String.t()) :: [String.t()]
  def callers(%__MODULE__{ets: ets}, symbol_id) when is_binary(symbol_id) do
    case ets_lookup(ets, {:callers, symbol_id}) do
      {:ok, list} -> list
      :error -> []
    end
  end

  @doc "Returns direct callees of `symbol_id`."
  @spec callees(t(), String.t()) :: [String.t()]
  def callees(%__MODULE__{ets: ets}, symbol_id) when is_binary(symbol_id) do
    case ets_lookup(ets, {:callees, symbol_id}) do
      {:ok, list} -> list
      :error -> []
    end
  end

  @doc "Runs BM25 symbol search directly against the handle's ETS table."
  @spec search(t(), String.t(), keyword()) :: [%{component: Component.t(), score: float()}]
  def search(%__MODULE__{ets: ets}, query, opts \\ []) when is_binary(query) and is_list(opts) do
    limit = Keyword.get(opts, :limit, 20)
    path_prefix = Keyword.get(opts, :path)
    callable_only = Keyword.get(opts, :callable_only, false)

    case ets_lookup(ets, :bm25) do
      {:ok, %BM25{} = bm25} ->
        bm25
        |> BM25.search(query, limit: limit * 4)
        |> Enum.flat_map(fn {id, score} ->
          case ets_lookup(ets, {:component, id}) do
            {:ok, %Component{} = comp} ->
              if (is_nil(path_prefix) or String.starts_with?(comp.path, path_prefix)) and
                   (not callable_only or comp.callable?) do
                [%{component: comp, score: score}]
              else
                []
              end

            :error ->
              []
          end
        end)
        |> Enum.take(limit)

      :error ->
        []
    end
  end

  defp ets_lookup(ets, key) do
    case :ets.lookup(ets, key) do
      [{^key, val}] -> {:ok, val}
      [] -> :error
    end
  rescue
    ArgumentError -> :error
  end
end
