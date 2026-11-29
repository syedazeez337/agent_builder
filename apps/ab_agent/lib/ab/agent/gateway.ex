defmodule AB.Agent.Gateway do
  @moduledoc false
  @behaviour AB.Provider

  alias AB.Observe.Clock
  alias AB.Provider.{Error, OpenAICompatible}

  @impl true
  def turn(request, opts) do
    {{target, clock, deadline, report}, opts} = Keyword.pop!(opts, :agent_gateway)
    remaining = Clock.remaining(clock, deadline)

    if remaining > 0 do
      timeout = min(Keyword.fetch!(opts, :timeout_ms), remaining)
      result = OpenAICompatible.turn(request, Keyword.put(opts, :timeout_ms, timeout))

      case result do
        {:error, %Error{outcome: :not_processed, status: status, type: type}} ->
          report.({:gateway_rejected, target, status, type})

        _ ->
          :ok
      end

      result
    else
      {:error, %Error{type: :unavailable, reason: :turn_deadline, outcome: :not_processed}}
    end
  end
end
