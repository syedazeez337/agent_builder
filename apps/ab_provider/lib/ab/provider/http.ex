defmodule AB.Provider.HTTP do
  @moduledoc false

  alias AB.HTTPC
  alias AB.HTTPC.{Error, SSE.Event, Stream}
  alias AB.Data.JSON
  alias AB.Observe.{Clock, Telemetry}
  alias AB.Provider.{Input, Request, Turn}
  alias AB.Provider.Error, as: ProviderError

  @tls_verification_reasons [
    :unknown_ca,
    :bad_certificate,
    :certificate_expired,
    :certificate_unknown,
    :unsupported_certificate,
    :certificate_revoked,
    :hostname_check_failed
  ]

  @type decoder ::
          (Event.t(), term() ->
             {:next | :stop, [Turn.command()], term()} | {:error, ProviderError.t()})

  @spec run(
          module(),
          Request.t(),
          keyword(),
          (Request.t(), keyword() -> {:ok, keyword(), map()} | {:error, ProviderError.t()}),
          decoder(),
          term()
        ) :: AB.Provider.outcome()
  def run(provider, request, overrides, build, decode, protocol) do
    opts = Keyword.merge(Application.get_env(:ab_provider, provider, []), overrides)

    Turn.run(provider, request, opts, fn turn ->
      with {:ok, config} <- options(opts),
           :ok <- validate_reasoning_models(Keyword.get(opts, :reasoning_models, [])),
           {:ok, request_opts, payload} <- build.(request, opts),
           {:ok, body} <- Input.encode(payload),
           :ok <- safe_endpoint(Keyword.fetch!(request_opts, :url), Keyword.get(opts, :api_key)) do
        request_opts = request_opts ++ [method: :post, body: body, retry: :never, redirect: false]
        deadline = Clock.monotonic_time(config.clock) + config.timeout
        config = Map.merge(config, %{deadline: deadline, provider: provider})

        with {:ok, stream} <- open(request_opts, config, config.retries, 0) do
          try do
            stream_outcome(consume(stream, config, turn, decode, protocol, 0, 0))
          after
            Stream.close(stream)
          end
        end
      else
        :error -> invalid(:invalid_payload)
        {:error, _} = error -> error
      end
    end)
  end

  @spec invalid(atom()) :: {:error, ProviderError.t()}
  def invalid(reason), do: {:error, %ProviderError{type: :invalid_request, reason: reason}}

  @spec auth_error() :: {:error, ProviderError.t()}
  def auth_error, do: {:error, %ProviderError{type: :authentication, reason: :invalid_api_key}}

  @spec valid_key?(term()) :: boolean()
  def valid_key?(key) when is_binary(key) and byte_size(key) in 1..8_192 do
    String.valid?(key) and not String.contains?(key, ["\r", "\n", <<0>>])
  end

  def valid_key?(_), do: false

  @spec provider_error(map(), non_neg_integer() | nil) :: {:error, ProviderError.t()}
  def provider_error(error, retry) do
    type =
      case Map.get(error, "type") do
        "overloaded_error" -> :overloaded
        "rate_limit_error" -> :rate_limited
        "rate_limit_exceeded" -> :rate_limited
        "authentication_error" -> :authentication
        "invalid_request_error" -> :invalid_request
        "permission_error" -> :authentication
        _ -> in_band_status(error)
      end

    {:error,
     %ProviderError{
       type: type,
       reason: :provider_stream_error,
       status: 200,
       retry_after_ms: retry,
       outcome: if(marked?(error, ["provider_unavailable"]), do: :not_processed)
     }}
  end

  defp marked?(error, markers) do
    nested =
      case Map.get(error, "metadata") do
        %{"error_type" => type} -> type
        _ -> nil
      end

    Enum.any?([nested, Map.get(error, "code"), Map.get(error, "type")], &(&1 in markers))
  end

  defp in_band_status(%{"metadata" => %{"error_type" => type}})
       when type in ["provider_overloaded", "account_capacity"], do: :overloaded

  defp in_band_status(%{"code" => code}) when code in [408, 504], do: :timeout_unknown_outcome
  defp in_band_status(%{"code" => code}) when code in [401, 403], do: :authentication
  defp in_band_status(%{"code" => 429}), do: :rate_limited
  defp in_band_status(%{"code" => 529}), do: :overloaded
  defp in_band_status(%{"code" => code}) when code in 400..499, do: :invalid_request
  defp in_band_status(_), do: :server_error

  defp options(opts) do
    timeout = Keyword.get(opts, :timeout_ms, 60_000)
    chunk = Keyword.get(opts, :chunk_timeout_ms, 45_000)
    retries = Keyword.get(opts, :max_retries, 1)

    if is_integer(timeout) and timeout in 1..600_000 and
         is_integer(chunk) and chunk in 1..600_000 and is_integer(retries) and retries in 0..5 do
      {:ok,
       %{
         timeout: timeout,
         chunk_timeout: chunk,
         retries: retries,
         client: Keyword.get(opts, :http_client, HTTPC),
         clock: Keyword.get(opts, :clock, Clock.system())
       }}
    else
      invalid(:invalid_deadline_or_retries)
    end
  end

  defp validate_reasoning_models(models) when is_list(models) and length(models) >= 0, do: :ok
  defp validate_reasoning_models(_), do: invalid(:unsupported_reasoning_effort)

  defp safe_endpoint(url, key) when is_binary(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: "https", host: host, userinfo: nil}} when is_binary(host) ->
        :ok

      {:ok, %URI{scheme: "http", host: host, userinfo: nil}}
      when is_binary(host) and (is_nil(key) or host in ["127.0.0.1", "::1", "localhost"]) ->
        :ok

      _ ->
        invalid(:invalid_endpoint)
    end
  end

  defp safe_endpoint(_, _), do: invalid(:invalid_endpoint)

  defp open(request, config, retries_left, attempt) do
    case Clock.remaining(config.clock, config.deadline) do
      0 ->
        unknown(:deadline)

      remaining ->
        opts = [
          open_timeout: remaining,
          request_timeout: remaining,
          chunk_timeout: config.chunk_timeout,
          client: config.client,
          fail_on_error_event: false
        ]

        case HTTPC.stream_sse(request, opts) do
          {:ok, stream} -> {:ok, stream}
          {:error, %Error{} = error} -> retry(request, config, retries_left, attempt, error)
        end
    end
  end

  defp retry(request, config, retries_left, attempt, error) do
    delay = retry_delay(error, attempt)
    remaining = Clock.remaining(config.clock, config.deadline)

    if retries_left > 0 and is_integer(delay) and delay < remaining do
      Telemetry.execute(
        [:ab, :provider, :turn, :retry],
        %{count: 1, delay_ms: delay, attempt: attempt + 1},
        %{
          provider: config.provider,
          status: error.status,
          type: error.type
        }
      )

      Clock.sleep(config.clock, delay)

      if Clock.remaining(config.clock, config.deadline) > 0 do
        open(request, config, retries_left - 1, attempt + 1)
      else
        map_open_error(error)
      end
    else
      map_open_error(error)
    end
  end

  defp retry_delay(%Error{type: :transport, reason: :econnrefused, status: nil}, attempt) do
    min(100 * Integer.pow(2, attempt), 5_000)
  end

  defp retry_delay(%Error{type: :transport, reason: reason, status: nil}, attempt)
       when reason in [:closed, :econnreset] do
    backoff_ms(attempt)
  end

  defp retry_delay(%Error{type: :http_status, status: status, retry_after_ms: delay}, _attempt)
       when status in [429, 503, 529] and is_integer(delay) and delay >= 0 do
    delay
  end

  defp retry_delay(%Error{type: :http_status, status: status}, attempt)
       when status in [429, 503, 529] do
    backoff_ms(attempt)
  end

  defp retry_delay(
         %Error{type: :http_status, status: status, body: body, retry_after_ms: delay},
         attempt
       )
       when status in [500, 502] do
    if not is_nil(gateway_rejection(status, body)) do
      if is_integer(delay) and delay >= 0, do: delay, else: backoff_ms(attempt)
    else
      nil
    end
  end

  defp retry_delay(_, _), do: nil

  defp backoff_ms(attempt), do: min(250 * Integer.pow(2, attempt), 10_000)

  defp consume(stream, config, turn, decode, protocol, total_bytes, total_events) do
    case Clock.remaining(config.clock, config.deadline) do
      0 ->
        unknown(:deadline)

      remaining ->
        case Stream.next(stream, remaining) do
          {:event, _} when protocol == :finished ->
            Turn.malformed()

          {:event, %Event{} = event} ->
            bytes = total_bytes + byte_size(event.data)
            count = total_events + 1

            if bytes <= 16 * 1024 * 1024 and count <= 100_000 do
              case decode.(event, protocol) do
                {:next, commands, next_protocol} ->
                  with {:ok, turn} <- Turn.push(turn, commands) do
                    consume(stream, config, turn, decode, next_protocol, bytes, count)
                  end

                {:stop, commands, _} ->
                  with {:ok, turn} <- Turn.push(turn, commands) do
                    consume(stream, config, turn, decode, :finished, bytes, count)
                  end

                {:error, %ProviderError{outcome: :not_processed} = error}
                when turn.content != [] or not is_nil(turn.usage) ->
                  {:error, %{error | outcome: :unknown}}

                {:error, _} = error ->
                  error
              end
            else
              {:error, %ProviderError{type: :server_error, reason: :response_too_large}}
            end

          :done ->
            Turn.finish(turn)

          {:error, %Error{type: :sse_parse}} ->
            Turn.malformed()

          {:error, %Error{type: :overload, reason: :stream_buffer_overflow}} ->
            {:error, %ProviderError{type: :overloaded, reason: :stream_buffer_overflow}}

          {:error, %Error{}} ->
            unknown(:stream_interrupted)
        end
    end
  end

  defp stream_outcome({:error, %ProviderError{outcome: nil} = error}),
    do: {:error, %{error | outcome: :unknown}}

  defp stream_outcome(result), do: result

  defp map_open_error(%Error{
         type: :http_status,
         status: status,
         retry_after_ms: delay,
         body: body
       }) do
    rejection = gateway_rejection(status, body)

    type =
      case status do
        429 -> :rate_limited
        529 -> :overloaded
        code when code in [408, 504] -> :timeout_unknown_outcome
        code when code in [401, 403] -> :authentication
        code when code in 400..499 -> :invalid_request
        _ -> rejection || :server_error
      end

    outcome =
      cond do
        type == :timeout_unknown_outcome -> :unknown
        status in [401, 403, 404, 429, 503, 529] or not is_nil(rejection) -> :not_processed
        true -> nil
      end

    {:error,
     %ProviderError{
       type: type,
       reason: :http_status,
       status: status,
       retry_after_ms: delay,
       outcome: outcome
     }}
  end

  defp map_open_error(%Error{type: :invalid_request}), do: invalid(:http_request)

  defp map_open_error(%Error{type: type, retry_after_ms: delay})
       when type in [:circuit_open, :overload, :rate_limited] do
    kind = if type == :rate_limited, do: :rate_limited, else: :overloaded

    {:error,
     %ProviderError{type: kind, reason: type, retry_after_ms: delay, outcome: :not_processed}}
  end

  defp map_open_error(%Error{type: :tls, reason: reason}) do
    if tls_verification_error?(reason) do
      {:error, %ProviderError{type: :transport, reason: :tls, outcome: :not_processed}}
    else
      unknown(:tls_outcome_unknown)
    end
  end

  defp map_open_error(%Error{type: :transport, reason: reason})
       when reason in [:econnrefused, :nxdomain],
       do: {:error, %ProviderError{type: :transport, reason: reason, outcome: :not_processed}}

  defp map_open_error(%Error{type: :timeout}), do: unknown(:request_timeout)
  defp map_open_error(%Error{}), do: unknown(:response_unavailable)

  defp gateway_rejection(status, body) when status in 500..599 and status != 504 do
    case JSON.decode_object(body) do
      {:ok, %{"error" => %{} = error}} ->
        cond do
          marked?(error, ["overloaded_error", "provider_overloaded"]) -> :overloaded
          marked?(error, ["provider_unavailable"]) -> :server_error
          true -> nil
        end

      _ ->
        nil
    end
  end

  defp gateway_rejection(_, _), do: nil

  defp tls_verification_error?({:bad_cert, _}), do: true

  # The HTTP client does not preserve Finch's connect/send phase for alerts.
  defp tls_verification_error?({:tls_alert, _}), do: false

  defp tls_verification_error?(reason),
    do: reason in [:handshake_failure | @tls_verification_reasons]

  defp unknown(reason),
    do:
      {:error, %ProviderError{type: :timeout_unknown_outcome, reason: reason, outcome: :unknown}}
end
