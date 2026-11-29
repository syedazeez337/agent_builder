defmodule AB.Provider.Failover do
  @moduledoc """
  Tries ordered model targets only after an adapter explicitly reports that a
  request was not processed. Each target owns its destination, model, credential
  environment variable and price table. A target's outcome is independent of
  cooldown state.
  """

  @behaviour AB.Provider

  alias AB.Observe.{Clock, Log, Telemetry}
  alias AB.Provider.{Error, HTTP, Request, Result, Usage}
  alias AB.Provider.Failover.Cooldowns

  @max_targets 8
  @default_cooldown_ms 2_000
  @max_cooldown_ms 600_000
  @event [:ab, :provider, :failover]

  @typedoc """
  An adapter and its options. Requires `:name`, `:model`, `:api_key_env`, and an
  explicit `:base_url` or `:endpoint`. Anthropic requires a complete endpoint.
  """
  @type target :: {module(), keyword()}

  @doc """
  Runs one turn using `:targets` in order. Request history and limits come from
  the request. The model is resolved per target. A chain attempts each eligible
  target once. `:cooldown_ms` defaults to 2,000 and can be set on each target.
  Final usage and stop events describe the selected result.
  """
  @impl AB.Provider
  @spec turn(Request.t(), keyword()) :: AB.Provider.outcome()
  def turn(request, opts \\ []) do
    opts = Keyword.merge(Application.get_env(:ab_provider, __MODULE__, []), opts)
    emit = Keyword.get(opts, :on_event)

    Log.with_context(%{rung: 7}, fn ->
      result =
        with %Request{} <- request,
             true <- is_nil(emit) or is_function(emit, 1),
             {:ok, targets} <-
               targets(
                 Keyword.get(opts, :targets),
                 Keyword.get(opts, :cooldown_ms, @default_cooldown_ms)
               ),
             clock = Keyword.get(opts, :clock, Clock.system()),
             true <- valid_clock?(clock) do
          attempt(targets, request, {clock, digest(clock)}, emit, [])
        else
          _ -> HTTP.invalid(:invalid_failover_options)
        end

      publish(result, emit)
    end)
  end

  defp targets([_ | _] = targets, default) when length(targets) <= @max_targets do
    Enum.reduce_while(targets, {:ok, [], MapSet.new()}, fn config, {:ok, acc, names} ->
      with {:ok, target} <- target(config, default),
           false <- MapSet.member?(names, target.name) do
        {:cont, {:ok, [target | acc], MapSet.put(names, target.name)}}
      else
        _ -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, targets, _} -> {:ok, Enum.reverse(targets)}
      :error -> :error
    end
  end

  defp targets(_, _), do: :error

  defp target({adapter, opts}, default) when is_atom(adapter) do
    with true <- Keyword.keyword?(opts),
         true <- Code.ensure_loaded?(adapter) and function_exported?(adapter, :turn, 2),
         name when is_atom(name) and not is_nil(name) <- Keyword.get(opts, :name),
         model when is_binary(model) and byte_size(model) in 1..512 <- Keyword.get(opts, :model),
         env when is_binary(env) and byte_size(env) in 1..128 <- Keyword.get(opts, :api_key_env),
         true <- Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, env),
         cooldown when is_integer(cooldown) and cooldown in 0..@max_cooldown_ms <-
           Keyword.get(opts, :cooldown_ms, default),
         {:ok, destination} <- destination(adapter, opts) do
      adapter_opts = Keyword.drop(opts, [:name, :model, :api_key_env, :cooldown_ms, :api_key])

      key = digest({name, adapter, destination, model, env})

      {:ok,
       %{
         name: name,
         adapter: adapter,
         model: model,
         env: env,
         cooldown: cooldown,
         key: key,
         opts: adapter_opts
       }}
    else
      _ -> :error
    end
  end

  defp target(_, _), do: :error

  defp destination(adapter, opts) do
    url =
      case Keyword.get(opts, :endpoint) do
        nil when adapter != AB.Provider.Anthropic -> Keyword.get(opts, :base_url)
        endpoint -> endpoint
      end

    if is_binary(url) and byte_size(url) in 1..4096, do: {:ok, url}, else: :error
  end

  defp valid_clock?({module, _}),
    do:
      is_atom(module) and Code.ensure_loaded?(module) and
        function_exported?(module, :monotonic_time, 2)

  defp valid_clock?(_), do: false

  defp attempt([], _request, _clock, _emit, attempts) do
    {:error,
     %Error{
       type: :unavailable,
       reason: :targets_exhausted,
       outcome: :not_processed,
       attempts: Enum.reverse(attempts)
     }}
  end

  defp attempt([target | rest], request, {clock, clock_id} = timing, emit, attempts) do
    key = {clock_id, target.key}
    now = Clock.monotonic_time(clock)

    case Cooldowns.remaining(key, now) do
      delay when delay > 0 ->
        telemetry(:skip, target.name, %{retry_after_ms: delay}, %{reason: :cooldown})

        error = %Error{
          type: :overloaded,
          reason: :cooldown,
          retry_after_ms: delay,
          outcome: :not_processed
        }

        attempt(rest, request, timing, emit, [{target.name, error} | attempts])

      0 ->
        telemetry(:attempt, target.name, %{count: 1})

        case call(target, request, emit) do
          {:ok, %Result{} = result} ->
            telemetry(:success, target.name, usage_measurements(result.usage))
            {:ok, %{result | target: target.name}}

          {:error, %Error{} = error} ->
            telemetry(:failure, target.name, %{count: 1}, %{
              type: error.type,
              reason: error.reason
            })

            case error do
              %Error{type: :timeout_unknown_outcome} ->
                {:error, %{error | outcome: :unknown, target: target.name}}

              %Error{outcome: :not_processed} ->
                cool_down(key, target, clock, error)
                attempt(rest, request, timing, emit, [{target.name, error} | attempts])

              %Error{outcome: :unknown} ->
                {:error, %{error | type: :timeout_unknown_outcome, target: target.name}}

              %Error{} ->
                {:error, %{error | target: target.name}}
            end
        end
    end
  end

  defp call(target, request, emit) do
    key = System.get_env(target.env)

    if HTTP.valid_key?(key) do
      opts =
        Keyword.merge(target.opts,
          api_key: key,
          max_retries: 0,
          price_table: Keyword.get(target.opts, :price_table, %{}),
          on_event: fn
            {kind, _} when kind in [:error, :usage, :message_stop] -> :ok
            event -> emit_event(emit, event)
          end
        )

      target.adapter.turn(%{request | model: target.model}, opts)
    else
      {:error,
       %Error{type: :authentication, reason: :missing_or_invalid_api_key, outcome: :not_processed}}
    end
  end

  defp cool_down(key, target, clock, error) do
    if error.type in [:rate_limited, :overloaded, :server_error, :transport] do
      delay = min(max(target.cooldown, error.retry_after_ms || 0), @max_cooldown_ms)
      if delay > 0, do: Cooldowns.put(key, Clock.monotonic_time(clock), delay)
    end
  end

  defp publish({:ok, result} = outcome, emit) do
    if result.usage, do: emit_event(emit, {:usage, result.usage})
    emit_event(emit, {:message_stop, result.stop_reason})
    outcome
  end

  defp publish({:error, error} = outcome, emit) do
    emit_event(emit, {:error, error})
    outcome
  end

  defp emit_event(emit, event) when is_function(emit, 1), do: emit.(event)
  defp emit_event(_, _), do: :ok

  defp digest(term), do: :crypto.hash(:sha256, :erlang.term_to_binary(term))

  defp usage_measurements(nil), do: %{count: 1}

  defp usage_measurements(%Usage{} = usage) do
    usage
    |> Map.from_struct()
    |> Map.delete(:provider_reported_cost)
    |> Map.reject(fn {_, value} -> is_nil(value) end)
    |> Map.put(:count, 1)
  end

  defp telemetry(event, target, measurements, metadata \\ %{}) do
    Telemetry.execute(@event ++ [event], measurements, Map.put(metadata, :target, target))
  end
end
