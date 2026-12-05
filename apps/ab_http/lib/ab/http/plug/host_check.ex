defmodule AB.HTTP.Plug.HostCheck do
  @moduledoc """
  Plug that rejects missing, malformed, foreign and DNS-rebinding `Host`
  headers, wrong ports and non-loopback peer addresses.

  Responses on failure:

    * `400 Bad Request` for missing, empty, duplicate, malformed or oversized
      `Host` headers.
    * `403 Forbidden` for foreign hosts, port mismatches or non-loopback peers.
    * `503 Service Unavailable` if the bound port table is still initializing
      (fail closed).

  On success, sets `conn.assigns.ab_http_host` to the validated host map from
  `AB.HTTP.Host`.

  ## Telemetry

    * `[:ab, :http, :host, :rejected]` with `%{count: 1}` and metadata
      `:reason` and `rung: 14`. Raw untrusted `Host` header values are never
      placed in telemetry or logs.
  """

  @behaviour Plug

  import Plug.Conn

  alias AB.HTTP.Host
  alias AB.Observe.Telemetry

  @bad_request_reasons [
    :missing_host,
    :empty_host,
    :multiple_hosts,
    :malformed_host,
    :host_too_long
  ]

  @type allowed_ports_opt ::
          Host.allowed_ports()
          | {:runtime_table, :ets.tid() | atom()}
          | {:runtime_table, :ets.tid() | atom(), term()}
  @type options :: [
          allowed_ports: allowed_ports_opt(),
          allow_localhost: boolean(),
          default_port: 1..65_535,
          max_bytes: pos_integer(),
          check_remote_ip: boolean()
        ]
  @type config :: %{
          allowed_ports: Host.allowed_ports(),
          allow_localhost: boolean(),
          default_port: 1..65_535,
          max_bytes: pos_integer(),
          check_remote_ip: boolean()
        }

  @impl Plug
  @doc "Validates and compiles host-check options. Raises `ArgumentError` on invalid options."
  @spec init(options()) :: config()
  def init(opts \\ []) do
    opts =
      Keyword.validate!(opts,
        allowed_ports: :any,
        allow_localhost: true,
        default_port: 80,
        max_bytes: 255,
        check_remote_ip: true
      )

    allowed_ports = normalize_allowed_ports!(opts[:allowed_ports])

    unless is_boolean(opts[:allow_localhost]) do
      raise ArgumentError, "invalid :allow_localhost option"
    end

    unless is_boolean(opts[:check_remote_ip]) do
      raise ArgumentError, "invalid :check_remote_ip option"
    end

    unless is_integer(opts[:default_port]) and opts[:default_port] in 1..65_535 do
      raise ArgumentError, "invalid :default_port option"
    end

    unless is_integer(opts[:max_bytes]) and opts[:max_bytes] > 0 do
      raise ArgumentError, "invalid :max_bytes option"
    end

    %{
      allowed_ports: allowed_ports,
      allow_localhost: opts[:allow_localhost],
      default_port: opts[:default_port],
      max_bytes: opts[:max_bytes],
      check_remote_ip: opts[:check_remote_ip]
    }
  end

  @impl Plug
  @doc "Validates the incoming request's `Host` header and peer IP."
  @spec call(Plug.Conn.t(), config()) :: Plug.Conn.t()
  def call(%Plug.Conn{} = conn, config) do
    validate_opts = [
      allowed_ports: config.allowed_ports,
      allow_localhost: config.allow_localhost,
      default_port: config.default_port,
      max_bytes: config.max_bytes,
      check_remote_ip: config.check_remote_ip
    ]

    case Host.validate_conn(conn, validate_opts) do
      {:ok, parsed} ->
        assign(conn, :ab_http_host, parsed)

      {:error, reason} ->
        reject(conn, reason)
    end
  end

  defp reject(conn, reason) do
    Telemetry.execute([:ab, :http, :host, :rejected], %{count: 1}, %{
      rung: 14,
      reason: reason
    })

    {status, code} =
      cond do
        reason == :initializing -> {503, "server_initializing"}
        reason in @bad_request_reasons -> {400, "invalid_host"}
        true -> {403, "forbidden_host"}
      end

    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_content_type("application/json")
    |> send_resp(status, JSON.encode!(%{"error" => code}))
    |> halt()
  end

  defp normalize_allowed_ports!(:any), do: :any

  defp normalize_allowed_ports!(port) when is_integer(port) and port in 1..65_535 do
    MapSet.new([port])
  end

  defp normalize_allowed_ports!(%MapSet{} = ports) do
    if Enum.all?(ports, &(is_integer(&1) and &1 in 1..65_535)) do
      ports
    else
      raise ArgumentError, "invalid :allowed_ports MapSet"
    end
  end

  defp normalize_allowed_ports!(ports) when is_list(ports) do
    if Enum.all?(ports, &(is_integer(&1) and &1 in 1..65_535)) do
      MapSet.new(ports)
    else
      raise ArgumentError, "invalid :allowed_ports list"
    end
  end

  defp normalize_allowed_ports!(fun) when is_function(fun, 0), do: fun

  defp normalize_allowed_ports!({:runtime_table, table})
       when is_reference(table) or is_atom(table) do
    fn -> lookup_runtime_ports(table, :ports) end
  end

  defp normalize_allowed_ports!({:runtime_table, table, prefix})
       when is_reference(table) or is_atom(table) do
    fn -> lookup_runtime_ports(table, {prefix, :ports}) end
  end

  defp normalize_allowed_ports!(other) do
    raise ArgumentError, "invalid :allowed_ports option: #{inspect(other)}"
  end

  defp lookup_runtime_ports(table, key) do
    case :ets.lookup(table, key) do
      [{^key, %MapSet{} = ports}] -> ports
      _ -> :initializing
    end
  rescue
    ArgumentError -> :initializing
  end
end
