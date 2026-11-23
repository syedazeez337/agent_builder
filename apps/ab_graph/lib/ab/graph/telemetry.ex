defmodule AB.Graph.Telemetry do
  @moduledoc """
  Telemetry emission bridge for `ab_graph` boundaries.

  Emits standard `:telemetry.execute/3` events and invokes an optional callback
  hook when supplied by a runner or test.
  """

  @typedoc "Optional telemetry hook invoked with `(event, measurements, metadata)`."
  @type hook :: ([atom()], map(), map() -> any()) | nil

  @doc "Emits a telemetry event through `:telemetry.execute/3` and an optional `hook`."
  @spec emit([atom()], map(), map(), hook()) :: :ok | {:error, term()}
  def emit(event, measurements, metadata, hook \\ nil)

  def emit(event, measurements, metadata, hook)
      when is_list(event) and event != [] and is_map(measurements) and is_map(metadata) and
             (is_nil(hook) or is_function(hook, 3)) do
    if Enum.all?(event, &is_atom/1) do
      execute_telemetry(event, measurements, metadata)
      call_hook(hook, event, measurements, metadata)
      :ok
    else
      {:error, {:invalid_argument, :emit, event}}
    end
  end

  def emit(event, measurements, metadata, hook) do
    {:error, {:invalid_argument, :emit, {event, measurements, metadata, hook}}}
  end

  # An unavailable telemetry table during teardown must not break the layout path.
  defp execute_telemetry(event, measurements, metadata) do
    :telemetry.execute(event, measurements, metadata)
  rescue
    ArgumentError -> :ok
  end

  # A failing observer hook must never break the instrumented code path.
  defp call_hook(hook, event, measurements, metadata) when is_function(hook, 3) do
    hook.(event, measurements, metadata)
  catch
    _kind, _reason -> :ok
  end

  defp call_hook(nil, _event, _measurements, _metadata), do: :ok
end
