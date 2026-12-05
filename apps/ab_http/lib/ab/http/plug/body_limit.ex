defmodule AB.HTTP.Plug.BodyLimit do
  @moduledoc """
  Plug that enforces a strict maximum request body size for both fixed-length
  (`Content-Length`) and chunked/streaming bodies (weather W9).

  Requests whose `Content-Length` exceeds `:max_body_bytes` are halted
  immediately with `413 Payload Too Large` and `Connection: close`. Streaming
  or chunked requests have their `Plug.Conn` adapter wrapped so cumulative
  reads via `Plug.Conn.read_body/2` cannot exceed `:max_body_bytes`.

  ## Telemetry

    * `[:ab, :http, :body, :rejected]` with `%{count: 1}` and metadata
      `:reason` (`:content_length_too_large`, `:invalid_content_length`,
      `:body_too_large`, or `:body_timeout`) and `rung: 14`.
  """

  @behaviour Plug

  import Plug.Conn

  alias AB.Observe.Telemetry

  @default_max_body_bytes 1_048_576
  @default_read_timeout 15_000

  defmodule TooLargeError do
    @moduledoc "Raised when a streamed or chunked request body exceeds the configured byte limit."
    defexception message: "request body too large", plug_status: 413
  end

  defmodule TimeoutError do
    @moduledoc "Raised when reading a request body exceeds the total monotonic read deadline."
    defexception message: "request body timeout", plug_status: 408
  end

  defmodule Adapter do
    @moduledoc false
    @behaviour Plug.Conn.Adapter

    @impl Plug.Conn.Adapter
    def read_req_body({inner_mod, inner_state, remaining, deadline_ms}, opts) do
      remaining_ms = deadline_ms - System.monotonic_time(:millisecond)

      if remaining_ms <= 0 do
        emit_rejected(:body_timeout)
        raise TimeoutError
      end

      req_length = Keyword.get(opts, :length, 8_000_000)
      capped_length = min(req_length, remaining + 1)

      capped_timeout =
        case Keyword.get(opts, :read_timeout) do
          ms when is_integer(ms) and ms > 0 -> min(ms, remaining_ms)
          _ -> remaining_ms
        end

      capped_opts =
        opts
        |> Keyword.put(:length, capped_length)
        |> Keyword.put(:read_timeout, capped_timeout)

      try do
        case inner_mod.read_req_body(inner_state, capped_opts) do
          {:ok, body, next_inner} ->
            size = IO.iodata_length(body)

            if size > remaining do
              emit_rejected(:body_too_large)
              raise TooLargeError
            else
              {:ok, body, {inner_mod, next_inner, remaining - size, deadline_ms}}
            end

          {:more, body, next_inner} ->
            size = IO.iodata_length(body)

            if size > remaining do
              emit_rejected(:body_too_large)
              raise TooLargeError
            else
              # Allow remaining == 0 on :more so a chunked body exactly at the
              # limit can still read its terminating 0-byte chunk without a 413.
              {:more, body, {inner_mod, next_inner, remaining - size, deadline_ms}}
            end

          {:error, reason} ->
            {:error, reason}
        end
      rescue
        error in Bandit.HTTPError ->
          if error.plug_status in [:request_timeout, 408] do
            emit_rejected(:body_timeout)
          end

          reraise error, __STACKTRACE__
      end
    end

    @impl Plug.Conn.Adapter
    def send_resp({inner_mod, inner_state, remaining, deadline_ms}, status, headers, body) do
      with {:ok, sent, next_inner} <- inner_mod.send_resp(inner_state, status, headers, body) do
        {:ok, sent, {inner_mod, next_inner, remaining, deadline_ms}}
      end
    end

    @impl Plug.Conn.Adapter
    def send_file(
          {inner_mod, inner_state, remaining, deadline_ms},
          status,
          headers,
          path,
          offset,
          length
        ) do
      with {:ok, sent, next_inner} <-
             inner_mod.send_file(inner_state, status, headers, path, offset, length) do
        {:ok, sent, {inner_mod, next_inner, remaining, deadline_ms}}
      end
    end

    @impl Plug.Conn.Adapter
    def send_chunked({inner_mod, inner_state, remaining, deadline_ms}, status, headers) do
      with {:ok, sent, next_inner} <- inner_mod.send_chunked(inner_state, status, headers) do
        {:ok, sent, {inner_mod, next_inner, remaining, deadline_ms}}
      end
    end

    @impl Plug.Conn.Adapter
    def chunk({inner_mod, inner_state, remaining, deadline_ms}, chunk) do
      case inner_mod.chunk(inner_state, chunk) do
        :ok -> :ok
        {:ok, sent, next_inner} -> {:ok, sent, {inner_mod, next_inner, remaining, deadline_ms}}
        {:error, reason} -> {:error, reason}
      end
    end

    @impl Plug.Conn.Adapter
    def inform({inner_mod, inner_state, remaining, deadline_ms}, status, headers) do
      case inner_mod.inform(inner_state, status, headers) do
        {:ok, next_inner} -> {:ok, {inner_mod, next_inner, remaining, deadline_ms}}
        other -> other
      end
    end

    @impl Plug.Conn.Adapter
    def upgrade({inner_mod, inner_state, remaining, deadline_ms}, protocol, opts) do
      with {:ok, next_inner} <- inner_mod.upgrade(inner_state, protocol, opts) do
        {:ok, {inner_mod, next_inner, remaining, deadline_ms}}
      end
    end

    @impl Plug.Conn.Adapter
    def push({inner_mod, inner_state, _remaining, _deadline_ms}, path, headers) do
      if function_exported?(inner_mod, :push, 3) do
        inner_mod.push(inner_state, path, headers)
      else
        {:error, :not_supported}
      end
    end

    @impl Plug.Conn.Adapter
    def get_peer_data({inner_mod, inner_state, _remaining, _deadline_ms}) do
      inner_mod.get_peer_data(inner_state)
    end

    @impl Plug.Conn.Adapter
    def get_sock_data({inner_mod, inner_state, _remaining, _deadline_ms}) do
      if Code.ensure_loaded?(inner_mod) and function_exported?(inner_mod, :get_sock_data, 1) do
        inner_mod.get_sock_data(inner_state)
      else
        raise "get_sock_data not supported by #{inspect(inner_mod)}"
      end
    end

    @impl Plug.Conn.Adapter
    def get_ssl_data({inner_mod, inner_state, _remaining, _deadline_ms}) do
      if Code.ensure_loaded?(inner_mod) and function_exported?(inner_mod, :get_ssl_data, 1) do
        inner_mod.get_ssl_data(inner_state)
      else
        raise "get_ssl_data not supported by #{inspect(inner_mod)}"
      end
    end

    @impl Plug.Conn.Adapter
    def get_http_protocol({inner_mod, inner_state, _remaining, _deadline_ms}) do
      inner_mod.get_http_protocol(inner_state)
    end

    @doc "Unwraps the underlying adapter tuple."
    @spec unwrap({module(), term()}) :: {module(), term()}
    def unwrap({__MODULE__, {inner_mod, inner_state, _remaining, _deadline_ms}}),
      do: {inner_mod, inner_state}

    def unwrap(other), do: other

    defp emit_rejected(reason) do
      Telemetry.execute([:ab, :http, :body, :rejected], %{count: 1}, %{
        rung: 14,
        reason: reason
      })
    end
  end

  @type options :: [max_body_bytes: pos_integer(), read_timeout: pos_integer()]
  @type config :: %{max_body_bytes: pos_integer(), read_timeout: pos_integer()}

  @impl Plug
  @doc "Validates body limit options. Raises `ArgumentError` on invalid values."
  @spec init(options()) :: config()
  def init(opts \\ []) do
    opts =
      Keyword.validate!(opts,
        max_body_bytes: @default_max_body_bytes,
        read_timeout: @default_read_timeout
      )

    max_bytes = opts[:max_body_bytes]
    read_timeout = opts[:read_timeout]

    unless is_integer(max_bytes) and max_bytes > 0 do
      raise ArgumentError, "invalid :max_body_bytes: expected positive integer"
    end

    unless is_integer(read_timeout) and read_timeout > 0 do
      raise ArgumentError, "invalid :read_timeout: expected positive integer"
    end

    %{max_body_bytes: max_bytes, read_timeout: read_timeout}
  end

  @impl Plug
  @doc "Rejects oversized fixed-length bodies and wraps the adapter for chunked bodies."
  @spec call(Plug.Conn.t(), config()) :: Plug.Conn.t()
  def call(%Plug.Conn{} = conn, %{max_body_bytes: max_bytes, read_timeout: read_timeout}) do
    case get_req_header(conn, "content-length") do
      [] ->
        wrap_adapter(conn, max_bytes, read_timeout)

      [raw] ->
        case parse_content_length(raw) do
          {:ok, len} when len <= max_bytes ->
            wrap_adapter(conn, max_bytes, read_timeout)

          {:ok, _too_large} ->
            reject(conn, 413, :content_length_too_large, "payload_too_large")

          :error ->
            reject(conn, 400, :invalid_content_length, "invalid_content_length")
        end

      _multiple ->
        reject(conn, 400, :invalid_content_length, "invalid_content_length")
    end
  end

  defp wrap_adapter(%Plug.Conn{adapter: {Adapter, _}} = conn, _max, _timeout), do: conn

  defp wrap_adapter(
         %Plug.Conn{adapter: {inner_mod, inner_state}} = conn,
         max_bytes,
         read_timeout
       ) do
    _ = Code.ensure_loaded?(Adapter)
    deadline_ms = System.monotonic_time(:millisecond) + read_timeout
    %{conn | adapter: {Adapter, {inner_mod, inner_state, max_bytes, deadline_ms}}}
  end

  defp parse_content_length(raw) when is_binary(raw) and byte_size(raw) in 1..20 do
    if all_digits?(raw), do: {:ok, String.to_integer(raw)}, else: :error
  end

  defp parse_content_length(_other), do: :error

  defp all_digits?(<<>>), do: true
  defp all_digits?(<<d, rest::binary>>) when d in ?0..?9, do: all_digits?(rest)
  defp all_digits?(_other), do: false

  defp reject(conn, status, reason, code) do
    Telemetry.execute([:ab, :http, :body, :rejected], %{count: 1}, %{
      rung: 14,
      reason: reason
    })

    conn
    |> put_resp_header("connection", "close")
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_content_type("application/json")
    |> send_resp(status, JSON.encode!(%{"error" => code}))
    |> halt()
  end
end
