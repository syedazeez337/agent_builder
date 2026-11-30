defmodule AB.Graph.Layout do
  @moduledoc """
  Behaviour and dispatcher for pure-Elixir graph layout engines.

  Built-in engines:

    * `:layered` - `AB.Graph.Layout.Layered` (Sugiyama) for call and dependency graphs
    * `:tidy_tree` - `AB.Graph.Layout.TidyTree` for supervision and module trees
    * `:force` - `AB.Graph.Layout.Force` for general graphs
    * `:treemap` - `AB.Graph.Layout.Treemap` for size and churn treemaps

  Custom behaviour modules are intended for trusted callers inside the
  application. Untrusted explorer input should select only built-in engine names
  and run via `AB.Graph.Runner`.
  """

  alias AB.Graph
  alias AB.Graph.Budget
  alias AB.Graph.Layout.Force
  alias AB.Graph.Layout.Layered
  alias AB.Graph.Layout.Result
  alias AB.Graph.Layout.TidyTree
  alias AB.Graph.Layout.Treemap

  @builtin [Layered, TidyTree, Force, Treemap]

  @typedoc "Built-in layout name or a module implementing `AB.Graph.Layout`."
  @type engine :: :layered | :tidy_tree | :force | :treemap | module()

  @doc "Computes deterministic 2D positions and routed edges for `graph`."
  @callback layout(Graph.t(), keyword()) :: {:ok, Result.t()} | {:error, term()}

  @doc """
  Validates `graph` against work budgets and runs the requested layout `engine`.

  The engine's output is checked with `AB.Graph.Layout.Result.validate/2`, so a
  successful result always satisfies the SVG renderer's input contract. A layout
  whose canvas would exceed `AB.Graph.Budget.max_canvas/0` returns
  `{:error, {:budget_exceeded, :max_canvas, value, limit}}`.
  """
  @spec run(Graph.t(), engine(), keyword()) :: {:ok, Result.t()} | {:error, term()}
  def run(graph, engine, opts \\ [])

  def run(%Graph{} = graph, engine, opts) do
    with {:ok, module} <- resolve_engine(engine) do
      if module in @builtin do
        module.layout(graph, opts)
      else
        checked(graph, opts, fn _budget -> custom_layout(module, graph, opts) end)
      end
    end
  end

  def run(other, _engine, _opts), do: {:error, {:invalid_graph, other}}

  @doc """
  Runs `compute` between the shared input and output checks.

  Validates `opts` (keyword list), builds the effective `AB.Graph.Budget`,
  validates `graph` against it, calls `compute.(budget)` and validates the
  returned result with `AB.Graph.Layout.Result.validate/2`. Every built-in
  engine's `layout/2` goes through this function.
  """
  @spec checked(Graph.t(), keyword(), (Budget.t() -> {:ok, Result.t()} | {:error, term()})) ::
          {:ok, Result.t()} | {:error, term()}
  def checked(%Graph{} = graph, opts, compute) when is_function(compute, 1) do
    with :ok <- validate_opts(opts),
         {:ok, budget} <- Budget.from_opts(opts),
         :ok <- Graph.validate(graph, budget: budget),
         {:ok, %Result{} = result} <- compute.(budget),
         :ok <- Result.validate(result, budget) do
      {:ok, result}
    end
  end

  def checked(%Graph{}, _opts, compute), do: {:error, {:invalid_argument, :checked, compute}}
  def checked(other, _opts, _compute), do: {:error, {:invalid_graph, other}}

  defp custom_layout(module, graph, opts) do
    case module.layout(graph, opts) do
      {:ok, %Result{}} = ok -> ok
      {:error, _reason} = error -> error
      other -> {:error, {:invalid_layout_return, module, other}}
    end
  end

  @doc "Resolves a layout name or behaviour module."
  @spec resolve_engine(engine()) :: {:ok, module()} | {:error, {:unknown_layout, term()}}
  def resolve_engine(:layered), do: {:ok, Layered}
  def resolve_engine(:tidy_tree), do: {:ok, TidyTree}
  def resolve_engine(:force), do: {:ok, Force}
  def resolve_engine(:treemap), do: {:ok, Treemap}

  def resolve_engine(module) when is_atom(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :layout, 2) do
      {:ok, module}
    else
      {:error, {:unknown_layout, module}}
    end
  end

  def resolve_engine(other), do: {:error, {:unknown_layout, other}}

  defp validate_opts(opts) when is_list(opts) do
    if Keyword.keyword?(opts), do: :ok, else: {:error, {:invalid_options, opts}}
  end

  defp validate_opts(other), do: {:error, {:invalid_options, other}}

  @doc false
  @spec validate_enum(term(), term(), term()) :: {:ok, term()} | {:error, term()}
  def validate_enum(key, value, allowed) when is_list(allowed) do
    if value in allowed, do: {:ok, value}, else: {:error, {:invalid_option, key, value}}
  end

  def validate_enum(key, value, _allowed), do: {:error, {:invalid_option, key, value}}

  @doc false
  @spec validate_pos_num(term(), term(), term()) :: {:ok, float()} | {:error, term()}
  def validate_pos_num(key, val, max_val) do
    Budget.positive_float(val, max_val, {:invalid_option, key, val})
  end

  @doc false
  @spec validate_non_neg_num(term(), term(), term()) :: {:ok, float()} | {:error, term()}
  def validate_non_neg_num(key, val, max_val) do
    Budget.bounded_float(val, 0, max_val, {:invalid_option, key, val})
  end
end
