defmodule AB.Harness.Event do
  @moduledoc """
  Normalized streaming event emitted by any `AB.Harness.Plugin`.
  """

  @enforce_keys [:type, :plugin, :run_id, :timestamp_ms]
  defstruct [:type, :plugin, :run_id, :timestamp_ms, payload: %{}]

  @type kind ::
          :started
          | :text
          | :tool_call
          | :tool_result
          | :status
          | :usage
          | :error
          | :completed

  @type t :: %__MODULE__{
          type: kind(),
          plugin: String.t(),
          run_id: String.t(),
          timestamp_ms: integer(),
          payload: map()
        }

  @doc "Constructs a normalized harness event."
  @spec new(kind(), String.t(), String.t(), map(), integer()) :: t()
  def new(type, plugin, run_id, payload \\ %{}, timestamp_ms \\ System.system_time(:millisecond))
      when is_atom(type) and is_binary(plugin) and is_binary(run_id) and is_map(payload) do
    %__MODULE__{
      type: type,
      plugin: plugin,
      run_id: run_id,
      payload: payload,
      timestamp_ms: timestamp_ms
    }
  end
end
