defmodule AB.Provider.Input do
  @moduledoc false

  alias AB.Data.JSON
  alias AB.Provider.Request

  @efforts [:none, :minimal, :low, :medium, :high, :xhigh, :max]
  @max_messages 10_000
  @max_tools 1_024
  @max_bytes 10 * 1024 * 1024

  @spec validate(term()) :: :ok | :error
  def validate(%Request{} = request) do
    with true <- nonempty?(request.model),
         true <- is_integer(request.max_tokens) and request.max_tokens > 0,
         true <- request.reasoning_effort in [nil | @efforts],
         true <-
           request.messages != [] and bounded_list?(request.messages, @max_messages, &message?/1),
         true <- bounded_list?(request.tools, @max_tools, &tool?/1),
         payload = %{"messages" => history(request), "tools" => request.tools},
         :ok <- JSON.validate_value(payload),
         true <- within_byte_budget?(payload, @max_bytes) do
      :ok
    else
      _ -> :error
    end
  end

  def validate(_), do: :error

  @spec history(Request.t()) :: [list()]
  def history(%Request{messages: messages}) do
    Enum.map(messages, fn
      {role, value} -> [Atom.to_string(role), value]
      {:tool_result, id, value} -> ["tool_result", id, value]
    end)
  end

  @spec encode(map()) :: {:ok, binary()} | :error
  def encode(payload) do
    with :ok <- JSON.validate_value(payload),
         {:ok, iodata} <- JSON.encode_to_iodata(payload),
         true <- IO.iodata_length(iodata) <= @max_bytes do
      {:ok, IO.iodata_to_binary(iodata)}
    else
      _ -> :error
    end
  end

  defp tool?(%{"name" => name, "description" => description, "input_schema" => schema}),
    do: nonempty?(name) and nonempty?(description) and is_map(schema)

  defp tool?(_), do: false

  defp message?({:system, text}), do: is_binary(text)
  defp message?({:user, text}) when is_binary(text), do: true

  defp message?({:user, [_ | _] = parts}),
    do: bounded_list?(parts, JSON.default_max_nodes(), &user_part?/1)

  defp message?({:assistant, [_ | _] = content}),
    do: bounded_list?(content, JSON.default_max_nodes(), &content?/1)

  defp message?({:tool_result, id, text}), do: nonempty?(id) and is_binary(text)
  defp message?(_), do: false

  defp user_part?(%{"image_url" => url}), do: nonempty?(url)
  defp user_part?(text), do: is_binary(text)

  defp content?(%{"id" => id, "tool" => tool, "arguments" => arguments}),
    do: nonempty?(id) and nonempty?(tool) and is_map(arguments)

  defp content?(%{"reasoning" => text}), do: is_binary(text)
  defp content?(%{"image_url" => url}), do: nonempty?(url)

  defp content?(text), do: is_binary(text)
  defp nonempty?(value), do: is_binary(value) and byte_size(value) > 0

  defp bounded_list?([], _, _), do: true

  defp bounded_list?([head | tail], limit, predicate) when limit > 0,
    do: predicate.(head) and bounded_list?(tail, limit - 1, predicate)

  defp bounded_list?(_, _, _), do: false

  defp within_byte_budget?(value, limit) do
    case count_bytes(value, limit) do
      {:ok, _rem} -> true
      :exceeded -> false
    end
  end

  defp count_bytes(_value, rem) when rem < 0, do: :exceeded
  defp count_bytes(v, rem) when is_binary(v), do: check_rem(rem - byte_size(v) - 2)

  defp count_bytes(v, rem) when is_integer(v),
    do: check_rem(rem - byte_size(Integer.to_string(v)))

  defp count_bytes(v, rem) when is_float(v), do: check_rem(rem - 24)
  defp count_bytes(v, rem) when is_boolean(v) or is_nil(v), do: check_rem(rem - 5)

  defp count_bytes(v, rem) when is_atom(v),
    do: check_rem(rem - byte_size(Atom.to_string(v)) - 2)

  defp count_bytes(list, rem) when is_list(list) do
    Enum.reduce_while(list, {:ok, rem - 2}, fn item, {:ok, r} ->
      case count_bytes(item, r - 1) do
        {:ok, next} -> {:cont, {:ok, next}}
        :exceeded -> {:halt, :exceeded}
      end
    end)
  end

  defp count_bytes(map, rem) when is_map(map) do
    Enum.reduce_while(map, {:ok, rem - 2}, fn {k, v}, {:ok, r} ->
      with {:ok, r1} <- count_bytes(k, r - 2),
           {:ok, r2} <- count_bytes(v, r1) do
        {:cont, {:ok, r2}}
      else
        :exceeded -> {:halt, :exceeded}
      end
    end)
  end

  defp count_bytes(_other, rem), do: check_rem(rem - 8)

  defp check_rem(rem) when rem < 0, do: :exceeded
  defp check_rem(rem), do: {:ok, rem}
end
