defmodule AB.Agent.Gateway do
  @moduledoc false
  @behaviour AB.Provider

  alias AB.Observe.Clock
  alias AB.Provider.{Error, OpenAICompatible}

  @default_max_retries 3
  @max_backoff_ms 15_000
  @retryable_types [:rate_limited, :overloaded, :unavailable, :server_error]

  @impl true
  def turn(request, opts) do
    {{target, clock, deadline, report}, opts} = Keyword.pop!(opts, :agent_gateway)
    {retry_429?, opts} = Keyword.pop(opts, :retry_429?, false)
    {retry_transient?, opts} = Keyword.pop(opts, :retry_transient?, retry_429?)
    {max_retries, opts} = Keyword.pop(opts, :gateway_max_retries, nil)

    max_retries =
      if is_integer(max_retries) and max_retries in 0..5,
        do: max_retries,
        else: @default_max_retries

    {sleep_fn, opts} = Keyword.pop(opts, :retry_sleep, fn ms -> Clock.sleep(clock, ms) end)
    {adapter, opts} = Keyword.pop(opts, :gateway_adapter, OpenAICompatible)

    do_turn(
      adapter,
      request,
      opts,
      target,
      clock,
      deadline,
      report,
      retry_transient?,
      max_retries,
      sleep_fn,
      0
    )
  end

  defp do_turn(
         adapter,
         request,
         opts,
         target,
         clock,
         deadline,
         report,
         retry_transient?,
         max_retries,
         sleep_fn,
         attempt
       ) do
    remaining = Clock.remaining(clock, deadline)

    if remaining > 0 do
      timeout = min(Keyword.fetch!(opts, :timeout_ms), remaining)
      result = adapter.turn(request, Keyword.put(opts, :timeout_ms, timeout))

      case result do
        {:error, %Error{outcome: :not_processed, status: status, type: type} = err}
        when retry_transient? and attempt < max_retries and type in @retryable_types ->
          report.({:gateway_rejected, target, status, type})
          after_call_remaining = Clock.remaining(clock, deadline)
          delay = retry_wait_ms(err, attempt, after_call_remaining)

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
              retry_transient?,
              max_retries,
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

  defp retry_wait_ms(%Error{retry_after_ms: ms}, _attempt, remaining)
       when is_integer(ms) and ms > 0 do
    min(ms, max(remaining - 1_000, 0))
  end

  defp retry_wait_ms(_err, attempt, remaining) do
    backoff = min(1_000 * Integer.pow(2, attempt), @max_backoff_ms)
    min(backoff, max(remaining - 1_000, 0))
  end
end
