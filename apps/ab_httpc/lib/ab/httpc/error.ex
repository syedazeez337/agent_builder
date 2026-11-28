defmodule AB.HTTPC.Error do
  @moduledoc """
  Structured error returned by `AB.HTTPC` operations.

  All module boundaries return `{:error, %AB.HTTPC.Error{}}`. Errors classify
  failures into a stable `:type` atom, indicate whether the failure is
  `:retryable?`, and redact sensitive response headers before storing them.
  """

  alias AB.HTTPC.SSE.Event
  alias AB.HTTPC.Telemetry
  alias AB.HTTPC.TLS

  @typedoc "High-level error category."
  @type error_type ::
          :transport
          | :tls
          | :timeout
          | :http_status
          | :circuit_open
          | :rate_limited
          | :overload
          | :stream
          | :sse_error
          | :sse_parse
          | :response_too_large
          | :redirect
          | :invalid_request

  @type t :: %__MODULE__{
          type: error_type(),
          reason: term(),
          message: String.t(),
          host: String.t() | nil,
          status: pos_integer() | nil,
          headers: %{optional(String.t()) => [String.t()]} | nil,
          body: binary() | nil,
          event: Event.t() | nil,
          data: term(),
          retry_after_ms: non_neg_integer() | nil,
          retryable?: boolean(),
          attempts: non_neg_integer()
        }

  @enforce_keys [:type, :reason, :message]
  defexception [
    :type,
    :reason,
    :message,
    :host,
    :status,
    :headers,
    :body,
    :event,
    :data,
    :retry_after_ms,
    retryable?: false,
    attempts: 0
  ]

  @retryable_transport_reasons [
    :closed,
    :timeout,
    :econnrefused,
    :econnreset,
    :ehostunreach,
    :enetunreach,
    :econnaborted,
    :etimedout,
    :nxdomain,
    :checkout_timeout
  ]

  @doc "Builds a structured error struct."
  @spec new(error_type(), term(), keyword()) :: t()
  def new(type, reason, opts \\ []) when is_atom(type) and is_list(opts) do
    headers =
      case Keyword.get(opts, :headers) do
        nil -> nil
        map when is_map(map) -> Telemetry.redact_headers(map)
      end

    message = Keyword.get_lazy(opts, :message, fn -> format_message(type, reason, opts) end)

    %__MODULE__{
      type: type,
      reason: reason,
      message: message,
      host: Keyword.get(opts, :host),
      status: Keyword.get(opts, :status),
      headers: headers,
      body: Keyword.get(opts, :body),
      event: Keyword.get(opts, :event),
      data: Keyword.get(opts, :data),
      retry_after_ms: Keyword.get(opts, :retry_after_ms),
      retryable?: Keyword.get(opts, :retryable?, false),
      attempts: Keyword.get(opts, :attempts, 0)
    }
  end

  @doc """
  Classifies a transport, TLS, timeout, or protocol failure returned by `Req`,
  `Finch`, `Mint`, or injected faults into `%AB.HTTPC.Error{}`.
  """
  @spec from_transport(term(), String.t() | nil, non_neg_integer()) :: t()
  def from_transport(error, host \\ nil, attempts \\ 1)

  def from_transport(%__MODULE__{} = error, host, attempts) do
    %{error | host: error.host || host, attempts: max(error.attempts, attempts)}
  end

  def from_transport(%Req.TransportError{reason: reason}, host, attempts) do
    classify_transport_reason(reason, host, attempts)
  end

  def from_transport(%Mint.TransportError{reason: reason}, host, attempts) do
    classify_transport_reason(reason, host, attempts)
  end

  def from_transport(%Mint.HTTPError{reason: reason}, host, attempts) do
    safe_reason = sanitize_protocol_reason(reason)

    new(:transport, {:http_protocol_error, safe_reason},
      host: host,
      attempts: attempts,
      retryable?: false,
      message: "HTTP protocol error for #{host || "unknown host"}: #{inspect(safe_reason)}"
    )
  end

  def from_transport(%{__exception__: true, reason: reason}, host, attempts) do
    classify_transport_reason(sanitize_protocol_reason(reason), host, attempts)
  end

  def from_transport(%{__exception__: true, __struct__: mod}, host, attempts) do
    new(:transport, {:exception, mod},
      host: host,
      attempts: attempts,
      retryable?: false,
      message: "HTTP error (#{inspect(mod)}) for #{host || "unknown host"}"
    )
  end

  def from_transport(reason, host, attempts) do
    classify_transport_reason(sanitize_protocol_reason(reason), host, attempts)
  end

  # Strip raw header/credential binaries from Mint or transport error tuples so
  # logging or inspecting `%AB.HTTPC.Error{}` never exposes secrets.
  defp sanitize_protocol_reason(reason) when is_atom(reason), do: reason
  defp sanitize_protocol_reason({:tls_alert, _} = tls), do: tls
  defp sanitize_protocol_reason({:bad_cert, _} = tls), do: tls
  defp sanitize_protocol_reason({tag, _detail}) when is_atom(tag), do: {tag, :redacted}

  defp sanitize_protocol_reason(tuple) when is_tuple(tuple) and tuple_size(tuple) > 0 do
    case elem(tuple, 0) do
      tag when is_atom(tag) -> {tag, :redacted}
      _ -> :protocol_error
    end
  end

  defp sanitize_protocol_reason(_other), do: :protocol_error

  @doc """
  Builds a structured error for an SSE error event received after HTTP 200.
  """
  @spec from_sse_error_event(Event.t(), String.t() | nil, pos_integer()) :: t()
  def from_sse_error_event(%Event{} = event, host, status \\ 200) do
    data =
      case Event.decode_json(event) do
        {:ok, decoded} -> decoded
        {:error, _} -> event.data
      end

    new(:sse_error, :sse_error_event,
      host: host,
      status: status,
      event: event,
      data: data,
      retryable?: false,
      message: "SSE error event received after HTTP #{status} from #{host || "unknown host"}"
    )
  end

  defp classify_transport_reason(reason, host, attempts) do
    cond do
      TLS.tls_error?(reason) ->
        new(:tls, reason,
          host: host,
          attempts: attempts,
          retryable?: false,
          message: "TLS verification failed for #{host || "unknown host"}: #{inspect(reason)}"
        )

      reason in [:timeout, :etimedout, :checkout_timeout, :request_timeout, :chunk_timeout] ->
        new(:timeout, reason,
          host: host,
          attempts: attempts,
          retryable?: reason != :chunk_timeout and reason != :request_timeout,
          message: "HTTP timeout (#{inspect(reason)}) for #{host || "unknown host"}"
        )

      true ->
        new(:transport, reason,
          host: host,
          attempts: attempts,
          retryable?: reason in @retryable_transport_reasons,
          message: "HTTP transport error for #{host || "unknown host"}: #{inspect(reason)}"
        )
    end
  end

  defp format_message(:http_status, _reason, opts) do
    status = Keyword.get(opts, :status)
    host = Keyword.get(opts, :host) || "unknown host"
    "HTTP #{status} response from #{host}"
  end

  defp format_message(:circuit_open, _reason, opts) do
    host = Keyword.get(opts, :host) || "unknown host"
    "Circuit breaker open for #{host}"
  end

  defp format_message(:rate_limited, _reason, opts) do
    host = Keyword.get(opts, :host) || "unknown host"
    "Rate limit exceeded for #{host}"
  end

  defp format_message(:overload, reason, opts) do
    host = Keyword.get(opts, :host) || "unknown host"
    "Overload (#{inspect(reason)}) for #{host}"
  end

  defp format_message(type, reason, opts) do
    host = Keyword.get(opts, :host)

    if host do
      "HTTP #{type} error for #{host}: #{inspect(reason)}"
    else
      "HTTP #{type} error: #{inspect(reason)}"
    end
  end
end
