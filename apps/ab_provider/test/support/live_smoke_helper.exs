defmodule AB.Provider.Test.LiveSmoke do
  @moduledoc false

  import ExUnit.Assertions, only: [flunk: 1]

  alias AB.Provider.{Error, Result, Usage}

  @error_messages %{
    authentication: "The gateway rejected authentication.",
    invalid_request: "The gateway or adapter rejected the request.",
    overloaded: "The gateway or adapter was overloaded.",
    rate_limited: "The gateway or adapter reported a rate limit.",
    server_error: "The turn failed with a server or adapter error.",
    timeout_unknown_outcome: "The outcome of the request is unknown.",
    transport: "The request failed at the transport layer.",
    unavailable: "No configured target completed the turn."
  }

  @spec guard!() :: :ok
  def guard! do
    if Enum.any?([[:finch], [:mint]], &(:telemetry.list_handlers(&1) != [])) do
      flunk("Run the live smoke with Finch and Mint telemetry collectors disabled")
    end

    :ok
  end

  @spec assert_turn!((-> AB.Provider.outcome()), keyword()) :: atom() | nil
  def assert_turn!(turn, opts \\ []) do
    result = safe_turn(turn)
    targets = Keyword.get(opts, :targets)
    require_usage? = Keyword.get(opts, :require_usage, true)

    with {:ok, %Result{} = answer} <- result,
         true <- answer.stop_reason != :error,
         true <- is_nil(targets) or answer.target in targets,
         true <- not require_usage? or match?(%Usage{}, answer.usage),
         true <- contains_blue?(answer.content) do
      answer.target
    else
      _ -> flunk("Live smoke did not meet its expectations. " <> diagnostics(result))
    end
  end

  defp safe_turn(turn) do
    turn.()
  catch
    _, _ -> {:error, %Error{type: :server_error, reason: :unexpected_adapter_failure}}
  end

  defp contains_blue?(parts) when is_list(parts) do
    parts
    |> Enum.filter(&is_binary/1)
    |> Enum.join()
    |> String.upcase()
    |> String.contains?("BLUE")
  end

  defp contains_blue?(_), do: false

  defp diagnostics({:ok, %Result{} = result}) do
    kinds = if is_list(result.content), do: Enum.map(result.content, &part_kind/1), else: []
    usage = if match?(%Usage{}, result.usage), do: result.usage

    inspect(
      stop_reason: atom_or_nil(result.stop_reason),
      content_part_count: length(kinds),
      content_part_kinds: kinds,
      cost_present:
        not is_nil(usage) and
          (is_number(usage.provider_reported_cost) or is_number(usage.cost_nano_usd)),
      input_tokens: usage && integer_or_nil(usage.input_tokens),
      output_tokens: usage && integer_or_nil(usage.output_tokens)
    )
  end

  defp diagnostics({:error, %Error{attempts: []} = error}), do: inspect(error_fields(error))

  defp diagnostics({:error, %Error{} = error}) do
    attempts = for {_, %Error{} = rejected} <- error.attempts, do: error_fields(rejected)
    inspect([error_fields(error) | attempts])
  end

  defp diagnostics(_) do
    inspect(error_fields(%Error{type: :server_error, reason: :unexpected_adapter_result}))
  end

  defp error_fields(error) do
    [
      type: atom_or_nil(error.type),
      status: integer_or_nil(error.status),
      reason: atom_or_nil(error.reason),
      message: Map.get(@error_messages, error.type, "The provider returned an error.")
    ]
  end

  defp part_kind(part) when is_binary(part), do: :text
  defp part_kind(part) when is_map(part), do: :tool_use
  defp part_kind(_), do: :other

  defp integer_or_nil(value) when is_integer(value), do: value
  defp integer_or_nil(_), do: nil

  defp atom_or_nil(value) when is_atom(value), do: value
  defp atom_or_nil(_), do: nil
end
