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
         {:ok, _} <- encode(%{"messages" => history(request), "tools" => request.tools}) do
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
end
