defmodule AB.Journal.Input do
  @moduledoc false

  @max_sequence 9_223_372_036_854_775_807
  @max_timeout 4_294_967_295
  @payload_budget 4_096

  @spec id(term()) :: boolean()
  def id(value), do: is_binary(value) and byte_size(value) <= 80 and AB.Data.ID.valid?(value)

  @spec name(term()) :: boolean()
  def name(value) when is_binary(value) and byte_size(value) in 1..128 do
    value =~ ~r/\A[a-z][a-z0-9_.-]*\z/
  end

  def name(_value), do: false

  @spec sequence(term()) :: boolean()
  def sequence(value), do: is_integer(value) and value in 1..@max_sequence

  @spec limit(term()) :: boolean()
  def limit(value), do: is_integer(value) and value in 1..128

  @spec timeout(term()) :: boolean()
  def timeout(value), do: is_integer(value) and value in 0..@max_timeout

  @spec payload(term()) :: boolean()
  def payload(value) when is_map(value) and not is_struct(value) do
    budget(value, @payload_budget, 16) >= 0 and
      AB.Data.JSON.validate_value(value, max_depth: 16, max_nodes: 256) == :ok
  end

  def payload(_value), do: false

  # Bound traversal before the shared JSON validator inspects text or materializes map entries.
  defp budget(_value, left, _depth) when left < 1, do: -1
  defp budget(_value, _left, depth) when depth < 0, do: -1
  defp budget(value, left, _depth) when is_binary(value), do: left - byte_size(value) - 1

  defp budget(value, left, depth) when is_map(value),
    do: map_budget(:maps.next(:maps.iterator(value)), left - 1, depth - 1)

  defp budget(value, left, depth) when is_list(value), do: list_budget(value, left - 1, depth - 1)

  defp budget(value, left, _depth)
       when is_integer(value) and value in -@max_sequence..@max_sequence,
       do: left - 1

  defp budget(value, left, _depth) when is_float(value) or is_boolean(value) or is_nil(value),
    do: left - 1

  defp budget(_value, _left, _depth), do: -1

  defp map_budget(:none, left, _depth), do: left
  defp map_budget(_entry, left, _depth) when left < 0, do: -1

  defp map_budget({key, value, iterator}, left, depth) when is_binary(key) do
    remaining = budget(value, left - byte_size(key) - 1, depth)
    map_budget(:maps.next(iterator), remaining, depth)
  end

  defp map_budget(_entry, _left, _depth), do: -1

  defp list_budget([], left, _depth), do: left
  defp list_budget(_items, left, _depth) when left < 0, do: -1

  defp list_budget([head | tail], left, depth),
    do: list_budget(tail, budget(head, left, depth), depth)

  defp list_budget(_tail, _left, _depth), do: -1
end
