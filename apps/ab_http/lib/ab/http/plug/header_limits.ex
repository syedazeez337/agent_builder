defmodule AB.HTTP.Plug.HeaderLimits do
  @moduledoc """
  Plug that enforces strict bounds on request header count, per-header byte
  size, total header byte size and request target length (weather W9).

  Exceeding header limits halts with `431 Request Header Fields Too Large`.
  Exceeding the request target limit halts with `414 URI Too Long`.

  ## Telemetry

    * `[:ab, :http, :headers, :rejected]` with `%{count: 1}` and metadata
      `:reason` (`:too_many_headers`, `:header_too_large`,
      `:headers_too_large` or `:request_target_too_long`) and `rung: 14`.
  """

  @behaviour Plug

  import Plug.Conn

  alias AB.Observe.Telemetry

  @default_max_header_count 50
  @default_max_header_bytes 4_096
  @default_max_total_header_bytes 16_384
  @default_max_request_path_bytes 2_048

  @type options :: [
          max_header_count: pos_integer(),
          max_header_bytes: pos_integer(),
          max_total_header_bytes: pos_integer(),
          max_request_path_bytes: pos_integer()
        ]

  @type config :: %{
          max_header_count: pos_integer(),
          max_header_bytes: pos_integer(),
          max_total_header_bytes: pos_integer(),
          max_request_path_bytes: pos_integer()
        }

  @impl Plug
  @doc "Validates and compiles header limit options. Raises `ArgumentError` on invalid values."
  @spec init(options()) :: config()
  def init(opts \\ []) do
    opts =
      Keyword.validate!(opts,
        max_header_count: @default_max_header_count,
        max_header_bytes: @default_max_header_bytes,
        max_total_header_bytes: @default_max_total_header_bytes,
        max_request_path_bytes: @default_max_request_path_bytes
      )

    for {key, value} <- opts do
      unless is_integer(value) and value > 0 do
        raise ArgumentError, "invalid #{inspect(key)}: expected positive integer"
      end
    end

    Map.new(opts)
  end

  @impl Plug
  @doc "Checks request target and header limits, halting with 414 or 431 on violation."
  @spec call(Plug.Conn.t(), config()) :: Plug.Conn.t()
  def call(%Plug.Conn{} = conn, config) do
    with :ok <- check_request_target(conn, config.max_request_path_bytes),
         :ok <- check_headers(conn.req_headers, config) do
      conn
    else
      {:error, :request_target_too_long} ->
        reject(conn, 414, :request_target_too_long, "uri_too_long")

      {:error, reason} ->
        reject(conn, 431, reason, "request_header_fields_too_large")
    end
  end

  defp check_request_target(conn, max_bytes) do
    query_len =
      case conn.query_string do
        "" -> 0
        query -> byte_size(query) + 1
      end

    if byte_size(conn.request_path) + query_len <= max_bytes do
      :ok
    else
      {:error, :request_target_too_long}
    end
  end

  defp check_headers(headers, config) do
    if length(headers) > config.max_header_count do
      {:error, :too_many_headers}
    else
      check_header_sizes(headers, config.max_header_bytes, config.max_total_header_bytes)
    end
  end

  defp check_header_sizes(headers, max_single, max_total) do
    Enum.reduce_while(headers, 0, fn {name, value}, total ->
      size = byte_size(name) + byte_size(value)

      cond do
        size > max_single -> {:halt, {:error, :header_too_large}}
        total + size > max_total -> {:halt, {:error, :headers_too_large}}
        true -> {:cont, total + size}
      end
    end)
    |> case do
      {:error, reason} -> {:error, reason}
      _total -> :ok
    end
  end

  defp reject(conn, status, reason, code) do
    Telemetry.execute([:ab, :http, :headers, :rejected], %{count: 1}, %{
      rung: 14,
      reason: reason
    })

    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_content_type("application/json")
    |> send_resp(status, JSON.encode!(%{"error" => code}))
    |> halt()
  end
end
