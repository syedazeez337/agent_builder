defmodule AB.Forge.Telemetry do
  @moduledoc """
  Telemetry events emitted by `ab_forge`.

  All events carry redacted metadata only: tokens, authorization headers, and
  request/response bodies are never included.
  """

  alias AB.Observe.Telemetry

  @events [
    [:ab, :forge, :request, :start],
    [:ab, :forge, :request, :stop],
    [:ab, :forge, :request, :exception],
    [:ab, :forge, :rate_limit, :wait],
    [:ab, :forge, :rate_limit, :exceeded],
    [:ab, :forge, :effect, :intent],
    [:ab, :forge, :effect, :outcome],
    [:ab, :forge, :reconcile, :check]
  ]

  @doc "Returns the list of telemetry event names emitted by `ab_forge`."
  @spec events() :: [[atom(), ...]]
  def events, do: @events

  @doc "Runs `fun` inside an `[:ab, :forge, :request]` telemetry span."
  @spec span_request(map(), (-> result)) :: result when result: var
  def span_request(metadata, fun) when is_map(metadata) and is_function(fun, 0) do
    started = System.monotonic_time()

    Telemetry.execute(
      [:ab, :forge, :request, :start],
      %{system_time: System.system_time(), monotonic_time: started},
      metadata
    )

    try do
      result = fun.()
      duration = System.monotonic_time() - started

      stop_meta =
        case result do
          {:ok, _value} ->
            Map.put(metadata, :outcome, :ok)

          {:error, %{type: type, status: status}} ->
            metadata
            |> Map.put(:outcome, :error)
            |> Map.put(:error_type, type)
            |> Map.put(:status, status)

          {:error, reason} ->
            metadata
            |> Map.put(:outcome, :error)
            |> Map.put(:error_type, error_tag(reason))
        end

      Telemetry.execute([:ab, :forge, :request, :stop], %{duration: duration}, stop_meta)
      result
    rescue
      exception ->
        duration = System.monotonic_time() - started

        Telemetry.execute(
          [:ab, :forge, :request, :exception],
          %{duration: duration},
          Map.merge(metadata, %{kind: :error, reason: exception.__struct__})
        )

        reraise exception, __STACKTRACE__
    end
  end

  @doc "Emits a single `ab_forge` telemetry event."
  @spec emit([atom(), ...], map(), map()) :: :ok
  def emit(event, measurements, metadata \\ %{})
      when is_list(event) and is_map(measurements) and is_map(metadata) do
    Telemetry.execute(event, measurements, metadata)
  end

  defp error_tag(reason) when is_atom(reason), do: reason
  defp error_tag({tag, _}) when is_atom(tag), do: tag
  defp error_tag(_other), do: :error
end
