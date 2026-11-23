defmodule AB.Graph.Budget do
  @moduledoc """
  Work budgets and safe numeric bounds for graph validation, layout and SVG export.

  Bounds prevent oversized graphs, deep hierarchies, extreme numbers or huge SVG
  strings from exhausting memory or overflowing floating-point arithmetic.
  """

  defstruct max_nodes: 10_000,
            max_edges: 50_000,
            max_clusters: 5_000,
            max_id_bytes: 1_024,
            max_label_bytes: 4_096,
            max_depth: 512,
            max_iterations: 500,
            max_crossing_sweeps: 32,
            max_dummy_nodes: 6_000,
            max_svg_bytes: 16_777_216

  @typedoc "Enforceable work and size limits."
  @type t :: %__MODULE__{
          max_nodes: pos_integer(),
          max_edges: pos_integer(),
          max_clusters: pos_integer(),
          max_id_bytes: pos_integer(),
          max_label_bytes: pos_integer(),
          max_depth: pos_integer(),
          max_iterations: pos_integer(),
          max_crossing_sweeps: non_neg_integer(),
          max_dummy_nodes: non_neg_integer(),
          max_svg_bytes: pos_integer()
        }

  @budget_keys [
    :max_nodes,
    :max_edges,
    :max_clusters,
    :max_id_bytes,
    :max_label_bytes,
    :max_depth,
    :max_iterations,
    :max_crossing_sweeps,
    :max_dummy_nodes,
    :max_svg_bytes
  ]

  # Input limits are kept well below sqrt(float64_max) so squared distances and
  # areas never overflow. Layout output (canvas) may exceed a single node's limit
  # because many maximal nodes can sit side by side; it is bounded separately.
  @max_coordinate 1.0e6
  @max_canvas 1.0e9
  @max_dimension 1.0e6
  @max_weight 1.0e9
  @max_churn 1.0e9
  @max_edge_weight 1.0e6
  @max_id_bytes 1_024
  @max_label_bytes 4_096
  # Strictly positive inputs (sizes, spacings, edge weights, ideal lengths) must be
  # at least this large. Divisions by such values stay far from overflow.
  @min_positive 1.0e-6
  # Magnitudes below this are flushed to zero so subnormals never reach arithmetic.
  @min_magnitude 1.0e-12

  @doc "Returns the default work budget."
  @spec default() :: t()
  def default, do: %__MODULE__{}

  @doc "Returns the maximum allowed input coordinate magnitude (warm starts, positions)."
  @spec max_coordinate() :: float()
  def max_coordinate, do: @max_coordinate

  @doc """
  Returns the maximum coordinate magnitude or canvas extent a layout may emit.

  Every successful built-in layout result stays within this bound, and the SVG
  renderer accepts every value up to it.
  """
  @spec max_canvas() :: float()
  def max_canvas, do: @max_canvas

  @doc "Returns the smallest accepted strictly positive input value."
  @spec min_positive() :: float()
  def min_positive, do: @min_positive

  @doc "Returns the magnitude below which accepted values are flushed to zero."
  @spec min_magnitude() :: float()
  def min_magnitude, do: @min_magnitude

  @doc "Returns the maximum allowed node width or height."
  @spec max_dimension() :: float()
  def max_dimension, do: @max_dimension

  @doc "Returns the maximum allowed node weight."
  @spec max_weight() :: float()
  def max_weight, do: @max_weight

  @doc "Returns the maximum allowed churn metric."
  @spec max_churn() :: float()
  def max_churn, do: @max_churn

  @doc "Returns the maximum allowed edge weight."
  @spec max_edge_weight() :: float()
  def max_edge_weight, do: @max_edge_weight

  @doc "Returns the maximum allowed identifier byte length."
  @spec max_id_bytes() :: pos_integer()
  def max_id_bytes, do: @max_id_bytes

  @doc "Returns the maximum allowed label byte length."
  @spec max_label_bytes() :: pos_integer()
  def max_label_bytes, do: @max_label_bytes

  @doc """
  Builds and validates a budget from a struct, keyword list or map.
  """
  @spec new(t() | keyword() | map()) :: {:ok, t()} | {:error, term()}
  def new(%__MODULE__{} = budget), do: validate(budget)

  def new(attrs) when is_list(attrs) do
    if Keyword.keyword?(attrs) do
      attrs |> Map.new() |> new()
    else
      {:error, {:invalid_option, :budget, attrs}}
    end
  end

  def new(attrs) when is_map(attrs) do
    case Enum.find(Map.keys(attrs), fn key -> key not in @budget_keys end) do
      nil ->
        budget = struct(%__MODULE__{}, attrs)
        validate(budget)

      unknown ->
        {:error, {:invalid_option, :budget, {:unknown_key, unknown}}}
    end
  end

  def new(other), do: {:error, {:invalid_option, :budget, other}}

  @doc """
  Builds the effective budget from a keyword option list.

  Without a `:budget` option, top-level limit keys (for example `:max_nodes`)
  override the defaults. With a `:budget` option, top-level limit keys can only
  tighten it: each effective limit is the smaller of the two, so a caller-level
  option never loosens a stricter nested budget.
  """
  @spec from_opts(keyword()) :: {:ok, t()} | {:error, term()}
  def from_opts(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      overrides = Keyword.take(opts, @budget_keys)

      case Keyword.get(opts, :budget) do
        nil -> new(overrides)
        raw -> tighten(raw, overrides)
      end
    else
      {:error, {:invalid_options, opts}}
    end
  end

  def from_opts(other), do: {:error, {:invalid_options, other}}

  defp tighten(raw, overrides) do
    with {:ok, base} <- new(raw),
         {:ok, top} <- new(overrides) do
      tightened =
        Enum.reduce(overrides, base, fn {key, _value}, acc ->
          Map.put(acc, key, min(Map.fetch!(acc, key), Map.fetch!(top, key)))
        end)

      {:ok, tightened}
    end
  end

  @doc "Validates a budget struct."
  @spec validate(t()) :: {:ok, t()} | {:error, term()}
  def validate(%__MODULE__{} = b) do
    with :ok <- check_pos_int(:max_nodes, b.max_nodes),
         :ok <- check_pos_int(:max_edges, b.max_edges),
         :ok <- check_pos_int(:max_clusters, b.max_clusters),
         :ok <- check_pos_int(:max_id_bytes, b.max_id_bytes),
         :ok <- check_pos_int(:max_label_bytes, b.max_label_bytes),
         :ok <- check_pos_int(:max_depth, b.max_depth),
         :ok <- check_pos_int(:max_iterations, b.max_iterations),
         :ok <- check_non_neg_int(:max_crossing_sweeps, b.max_crossing_sweeps),
         :ok <- check_non_neg_int(:max_dummy_nodes, b.max_dummy_nodes),
         :ok <- check_pos_int(:max_svg_bytes, b.max_svg_bytes) do
      {:ok, b}
    end
  end

  def validate(other), do: {:error, {:invalid_option, :budget, other}}

  @doc "Checks a count against a budget ceiling."
  @spec check_limit(atom(), non_neg_integer(), non_neg_integer()) :: :ok | {:error, term()}
  def check_limit(_metric, actual, limit)
      when is_integer(actual) and is_integer(limit) and actual <= limit,
      do: :ok

  def check_limit(metric, actual, limit) when is_integer(actual) and is_integer(limit),
    do: {:error, {:budget_exceeded, metric, actual, limit}}

  def check_limit(metric, actual, limit),
    do: {:error, {:invalid_argument, :check_limit, {metric, actual, limit}}}

  @doc """
  Validates that `value` is a number in `[min_val, max_val]` before converting to float.

  Comparing integers against float bounds never overflows in Erlang/Elixir, so
  oversized integers are rejected cleanly instead of raising `ArithmeticError`.
  Accepted magnitudes below `min_magnitude/0` (including subnormals) are flushed
  to `0.0` when zero lies in the range, so they never reach later arithmetic.
  """
  @spec bounded_float(term(), number(), number(), term()) :: {:ok, float()} | {:error, term()}
  def bounded_float(value, min_val, max_val, error_reason)
      when is_number(value) and is_number(min_val) and is_number(max_val) do
    if value >= min_val and value <= max_val do
      {:ok, flush_tiny(value * 1.0, min_val, max_val)}
    else
      {:error, error_reason}
    end
  end

  def bounded_float(_value, _min_val, _max_val, error_reason), do: {:error, error_reason}

  @doc """
  Validates that `value` is a number in `[min_positive(), max_val]` before float conversion.

  Tiny positive values (including subnormals such as `1.0e-320`) are rejected,
  because they are used as sizes, spacings and divisors.
  """
  @spec positive_float(term(), number(), term()) :: {:ok, float()} | {:error, term()}
  def positive_float(value, max_val, error_reason) when is_number(value) and is_number(max_val) do
    if value >= @min_positive and value <= max_val do
      {:ok, value * 1.0}
    else
      {:error, error_reason}
    end
  end

  def positive_float(_value, _max_val, error_reason), do: {:error, error_reason}

  defp flush_tiny(value, min_val, max_val) do
    if abs(value) < @min_magnitude and min_val <= 0 and max_val >= 0, do: 0.0, else: value
  end

  @doc """
  Returns true when `id` is a valid non-empty UTF-8 identifier that serializes
  losslessly into XML attributes without control characters or line breaks.
  """
  @spec valid_id?(term(), pos_integer()) :: boolean()
  def valid_id?(id, max_bytes \\ @max_id_bytes)

  def valid_id?(id, max_bytes)
      when is_binary(id) and byte_size(id) > 0 and byte_size(id) <= max_bytes do
    String.valid?(id) and no_disallowed_id_chars?(id)
  end

  def valid_id?(_other, _max_bytes), do: false

  @doc """
  Checks that a laid-out coordinate or extent is a number within `max_canvas/0`.

  Returns `{:error, {:budget_exceeded, :max_canvas, value, limit}}` for finite
  values beyond the canvas limit and `{:error, error_reason}` for non-numbers or
  values below `min_val`.
  """
  @spec check_canvas(term(), number(), term()) :: :ok | {:error, term()}
  def check_canvas(value, min_val, error_reason) when is_number(value) and is_number(min_val) do
    cond do
      value < min_val and value >= -@max_canvas -> {:error, error_reason}
      abs(value) > @max_canvas -> {:error, {:budget_exceeded, :max_canvas, value, @max_canvas}}
      true -> :ok
    end
  end

  def check_canvas(_value, _min_val, error_reason), do: {:error, error_reason}

  defp no_disallowed_id_chars?(<<>>), do: true

  defp no_disallowed_id_chars?(<<cp::utf8, rest::binary>>) do
    allowed? =
      cp >= 0x20 and cp != 0x7F and not (cp >= 0x80 and cp <= 0x9F) and
        not (cp >= 0xFDD0 and cp <= 0xFDEF) and rem(cp, 0x10000) < 0xFFFE

    if allowed?, do: no_disallowed_id_chars?(rest), else: false
  end

  defp no_disallowed_id_chars?(_invalid), do: false

  defp check_pos_int(_key, val) when is_integer(val) and val > 0, do: :ok
  defp check_pos_int(key, val), do: {:error, {:invalid_option, key, val}}

  defp check_non_neg_int(_key, val) when is_integer(val) and val >= 0, do: :ok
  defp check_non_neg_int(key, val), do: {:error, {:invalid_option, key, val}}
end
