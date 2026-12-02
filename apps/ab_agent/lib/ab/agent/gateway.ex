defmodule AB.Agent.Gateway do
  @moduledoc false
  @behaviour AB.Provider

  alias AB.Observe.Clock
  alias AB.Provider.{Error, OpenAICompatible}

  @max_429_retries 3
  @default_429_wait_ms 15_000

  @impl true
  def turn(request, opts) do
    {{target, clock, deadline, report}, opts} = Keyword.pop!(opts, :agent_gateway)
    {retry_429?, opts} = Keyword.pop(opts, :retry_429?, false)
    {sleep_fn, opts} = Keyword.pop(opts, :retry_sleep, &wait_ms/1)
    {adapter, opts} = Keyword.pop(opts, :gateway_adapter, OpenAICompatible)
    do_turn(adapter, request, opts, target, clock, deadline, report, retry_429?, sleep_fn, 0)
  end

  defp do_turn(
         adapter,
         request,
         opts,
         target,
         clock,
         deadline,
         report,
         retry_429?,
         sleep_fn,
         attempt
       ) do
    remaining = Clock.remaining(clock, deadline)

    if remaining > 0 do
      timeout = min(Keyword.fetch!(opts, :timeout_ms), remaining)
      result = adapter.turn(request, Keyword.put(opts, :timeout_ms, timeout))

      case result do
        {:error, %Error{outcome: :not_processed, status: 429, type: :rate_limited} = err}
        when retry_429? and attempt < @max_429_retries ->
          report.({:gateway_rejected, target, 429, :rate_limited})
          after_call_remaining = Clock.remaining(clock, deadline)
          delay = retry_wait_ms(err, after_call_remaining)

          if delay > 0 do
            sleep_fn.(delay)

            do_turn(
              adapter,
              request,
              opts,
              target,
              clock,
              deadline,
              report,
              retry_429?,
              sleep_fn,
              attempt + 1
            )
          else
            result
          end

        {:error, %Error{outcome: :not_processed, status: status, type: type}} ->
          report.({:gateway_rejected, target, status, type})
          result

        _ ->
          result
      end
    else
      {:error, %Error{type: :unavailable, reason: :turn_deadline, outcome: :not_processed}}
    end
  end

  defp retry_wait_ms(%Error{retry_after_ms: ms}, remaining) when is_integer(ms) and ms > 0 do
    min(ms, max(remaining - 1_000, 0))
  end

  defp retry_wait_ms(_err, remaining) do
    min(@default_429_wait_ms, max(remaining - 1_000, 0))
  end

  defp wait_ms(ms) when is_integer(ms) and ms > 0 do
    ref = make_ref()
    Process.send_after(self(), {:gateway_retry_429, ref}, ms)

    receive do
      {:gateway_retry_429, ^ref} -> :ok
    after
      ms + 100 -> :ok
    end
  end
end
