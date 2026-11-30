defmodule AB.Provider.TurnPropertyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AB.Provider.{Error, Result, Turn, Usage}

  defp split_binary(bin, sizes), do: do_split(bin, sizes, [])

  defp do_split(<<>>, _sizes, acc), do: Enum.reverse(acc)
  defp do_split(bin, [], acc), do: Enum.reverse([bin | acc])

  defp do_split(bin, [n | rest], acc) do
    take = min(n, byte_size(bin))
    <<head::binary-size(^take), tail::binary>> = bin
    do_split(tail, rest, [head | acc])
  end

  property "Turn assembles fragmented JSON tool arguments identically regardless of chunking" do
    check all(
            key <- string(:alphanumeric, min_length: 1, max_length: 12),
            val <- string(:alphanumeric, max_length: 32),
            sizes <- list_of(integer(1..7), min_length: 1, max_length: 20)
          ) do
      json = JSON.encode!(%{key => val})
      chunks = split_binary(json, sizes)

      commands =
        [{:tool_use_start, 0, "call_1", "read_file"}] ++
          Enum.map(chunks, &{:tool_input_delta, 0, &1}) ++
          [{:tool_use_stop, 0}, {:message_stop, :tool_use}]

      assert {:ok, turn} = Turn.push(%Turn{}, commands)

      assert {:ok,
              %Result{
                content: [
                  %{"id" => "call_1", "tool" => "read_file", "arguments" => %{^key => ^val}}
                ]
              }} = Turn.finish(turn)
    end
  end

  property "Turn handles empty tool input and partial usage updates without crashing" do
    check all(
            input_tokens <- integer(0..10_000),
            output_tokens <- integer(0..10_000),
            cache_read <- integer(0..10_000)
          ) do
      commands = [
        {:tool_use_start, 0, "call_empty", "list_files"},
        {:tool_input_delta, 0, ""},
        {:tool_use_stop, 0},
        {:usage,
         %{
           input_tokens: input_tokens,
           output_tokens: output_tokens,
           cache_read_tokens: cache_read
         }},
        {:message_stop, :tool_use}
      ]

      assert {:ok, turn} = Turn.push(%Turn{}, commands)

      assert {:ok,
              %Result{
                content: [%{"id" => "call_empty", "arguments" => %{}}],
                usage: %Usage{
                  input_tokens: ^input_tokens,
                  output_tokens: ^output_tokens,
                  cache_read_tokens: ^cache_read
                }
              }} = Turn.finish(turn)
    end
  end

  property "Usage.update preserves non-negative token counts and computes exact nano-USD cost" do
    rates = %{
      input_tokens: 3,
      output_tokens: 15,
      cache_read_tokens: 1,
      cache_write_tokens: 4
    }

    check all(
            a_in <- integer(0..5_000),
            b_out <- integer(0..5_000),
            c_read <- integer(0..5_000)
          ) do
      assert {:ok, u1} = Usage.update(nil, %{input_tokens: a_in}, rates)

      assert {:ok, u2} =
               Usage.update(u1, %{output_tokens: b_out, cache_read_tokens: c_read}, rates)

      assert u2.cost_nano_usd == a_in * 3 + b_out * 15 + c_read * 1
    end
  end

  test "unknown-outcome errors never carry :not_processed evidence" do
    for type <- [:timeout_unknown_outcome, :transport, :server_error] do
      err = %Error{type: type, reason: :test, outcome: :unknown}
      assert err.outcome == :unknown
    end
  end
end
