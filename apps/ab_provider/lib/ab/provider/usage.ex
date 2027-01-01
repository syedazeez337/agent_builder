defmodule AB.Provider.Usage do
  @moduledoc """
  Cumulative mutually exclusive token counts. Cost is in integer nano-US dollars.
  A price table maps a model ID to a rate for each category in nano-US dollars
  per token. Missing model prices leave cost unknown. Provider-reported cost
  is an optional diagnostic in the provider's billing currency.
  """

  @fields [:input_tokens, :output_tokens, :cache_read_tokens, :cache_write_tokens]

  defstruct Enum.map(@fields, &{&1, 0}) ++
              [reasoning_tokens: nil, cost_nano_usd: nil, provider_reported_cost: nil]

  @type t :: %__MODULE__{
          input_tokens: non_neg_integer(),
          output_tokens: non_neg_integer(),
          cache_read_tokens: non_neg_integer(),
          cache_write_tokens: non_neg_integer(),
          reasoning_tokens: non_neg_integer() | nil,
          cost_nano_usd: non_neg_integer() | nil,
          provider_reported_cost: non_neg_integer() | float() | nil
        }

  @type rates :: %{
          required(:input_tokens) => non_neg_integer(),
          required(:output_tokens) => non_neg_integer(),
          required(:cache_read_tokens) => non_neg_integer(),
          required(:cache_write_tokens) => non_neg_integer()
        }

  @type price_table :: %{optional(String.t()) => rates()}

  @doc "Checks that the selected model's prices cover every token category."
  @spec rates(price_table(), String.t()) :: {:ok, rates() | nil} | :error
  def rates(table, model) when is_map(table) do
    case Map.fetch(table, model) do
      :error ->
        {:ok, nil}

      {:ok, rates} when is_map(rates) ->
        if Enum.all?(@fields, &count?(Map.get(rates, &1))), do: {:ok, rates}, else: :error

      _ ->
        :error
    end
  end

  def rates(_, _), do: :error

  @doc "Applies a partial cumulative usage update and calculates the cost."
  @spec update(t() | nil, map(), rates() | nil) :: {:ok, t()} | :error
  def update(previous, counts, rates) do
    if Enum.all?(counts, &valid_update?/1) do
      usage = struct!(previous || %__MODULE__{}, counts)
      cost = rates && Enum.sum_by(@fields, &(Map.fetch!(usage, &1) * Map.fetch!(rates, &1)))
      {:ok, %{usage | cost_nano_usd: cost}}
    else
      :error
    end
  end

  @doc "Returns total input tokens including cached reads (`input_tokens + cache_read_tokens`)."
  @spec total_input_tokens(t()) :: non_neg_integer()
  def total_input_tokens(%__MODULE__{input_tokens: input, cache_read_tokens: cached}) do
    input + cached
  end

  @doc "Returns the prompt-cache hit ratio in `[0.0, 1.0]` (`cache_read_tokens / total_input_tokens`)."
  @spec cache_hit_ratio(t()) :: float()
  def cache_hit_ratio(%__MODULE__{cache_read_tokens: cached} = usage) do
    total = total_input_tokens(usage)
    if total == 0, do: 0.0, else: cached / total
  end

  defp valid_update?({:provider_reported_cost, cost}), do: is_number(cost) and cost >= 0
  defp valid_update?({:reasoning_tokens, count}), do: is_nil(count) or count?(count)
  defp valid_update?({key, value}), do: key in @fields and count?(value)

  defp count?(value), do: is_integer(value) and value >= 0
end
