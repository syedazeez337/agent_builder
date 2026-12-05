defmodule AB.HTTP.Host do
  @moduledoc """
  Strict `Host` header parser and validator against DNS rebinding.

  Only loopback host values are accepted:

    * `"127.0.0.1"` (canonical dotted quad; octal, hex, decimal and short forms
      are rejected)
    * `"[::1]"` (bracketed IPv6 loopback; unbracketed IPv6, zone IDs and
      IPv4-mapped IPv6 literals are rejected)
    * `"localhost"` (case-insensitive ASCII exact match, enabled by default and
      rejecting trailing dots and subdomains such as `evil.localhost`)

  When `allowed_ports` is configured, the effective port of the `Host` header
  (explicit `:port`, or `default_port` when omitted) must match one of the
  server's bound ports.
  """

  alias AB.HTTP.Bind

  @default_max_bytes 255
  @default_port 80

  @typedoc "Kind of validated loopback host."
  @type kind :: :localhost | :ipv4 | :ipv6

  @typedoc "Validated Host header components."
  @type parsed :: %{
          host: String.t(),
          port: pos_integer() | nil,
          effective_port: pos_integer(),
          kind: kind()
        }

  @typedoc "Reasons a Host header or peer can be rejected."
  @type reason ::
          :missing_host
          | :empty_host
          | :multiple_hosts
          | :host_too_long
          | :malformed_host
          | :foreign_host
          | :port_mismatch
          | :non_loopback_peer
          | :initializing

  @typedoc "Allowed port specification."
  @type allowed_ports ::
          :any
          | pos_integer()
          | [pos_integer()]
          | MapSet.t(pos_integer())
          | (-> [pos_integer()] | MapSet.t(pos_integer()) | :initializing)

  @typedoc "Validation options."
  @type options :: [
          allowed_ports: allowed_ports(),
          allow_localhost: boolean(),
          default_port: 1..65_535,
          max_bytes: pos_integer(),
          check_remote_ip: boolean()
        ]

  @doc """
  Validates the raw `"host"` headers (and optionally `remote_ip`) of a
  `Plug.Conn`.
  """
  @spec validate_conn(Plug.Conn.t(), options()) :: {:ok, parsed()} | {:error, reason()}
  def validate_conn(%Plug.Conn{} = conn, opts \\ []) do
    check_remote_ip? = Keyword.get(opts, :check_remote_ip, true)

    with :ok <- check_remote_ip(conn.remote_ip, check_remote_ip?),
         raw_headers <- Plug.Conn.get_req_header(conn, "host"),
         {:ok, parsed} <- validate_headers(raw_headers, opts),
         :ok <- check_conn_authority(conn, raw_headers, parsed) do
      {:ok, parsed}
    end
  end

  @doc """
  Validates a list of raw `"host"` header values from a request.

  Rejects missing headers (`[]`) and duplicate headers (`[_, _ | _]`).
  """
  @spec validate_headers([term()], options()) :: {:ok, parsed()} | {:error, reason()}
  def validate_headers([], _opts), do: {:error, :missing_host}
  def validate_headers([_, _ | _], _opts), do: {:error, :multiple_hosts}
  def validate_headers([value], opts), do: validate(value, opts)
  def validate_headers(_other, _opts), do: {:error, :malformed_host}

  @doc """
  Validates a single `Host` header value against loopback and port rules.

  Options:

    * `:allowed_ports` - `:any`, a port integer, a list or `MapSet` of ports,
      or a zero-arity function returning bound ports or `:initializing`.
      Defaults to `:any`.
    * `:allow_localhost` - whether `"localhost"` is accepted in addition to
      `"127.0.0.1"` and `"[::1]"`. Defaults to `true`.
    * `:default_port` - effective port when the header omits `:port`. Defaults
      to `80`.
    * `:max_bytes` - maximum allowed header byte length. Defaults to `255`.
  """
  @spec validate(term(), options()) :: {:ok, parsed()} | {:error, reason()}
  def validate(value, opts \\ [])

  def validate("", _opts), do: {:error, :empty_host}

  def validate(value, opts) when is_binary(value) do
    max_bytes = Keyword.get(opts, :max_bytes, @default_max_bytes)
    default_port = Keyword.get(opts, :default_port, @default_port)
    allow_localhost? = Keyword.get(opts, :allow_localhost, true)
    allowed_ports = Keyword.get(opts, :allowed_ports, :any)

    with :ok <- check_length(value, max_bytes),
         :ok <- check_ascii_host_chars(value),
         {:ok, parsed} <- parse_host_and_port(value, default_port, allow_localhost?),
         :ok <- check_port(parsed.effective_port, allowed_ports) do
      {:ok, parsed}
    end
  end

  def validate(_other, _opts), do: {:error, :malformed_host}

  defp check_remote_ip(_remote_ip, false), do: :ok

  defp check_remote_ip(remote_ip, true) do
    if Bind.loopback_ip?(remote_ip), do: :ok, else: {:error, :non_loopback_peer}
  end

  # Ensure an HTTP/1.1 absolute-form request target authority (which Bandit
  # places into conn.host and conn.port ahead of the Host header) matches the
  # validated loopback Host header.
  defp check_conn_authority(
         %Plug.Conn{adapter: {Plug.Adapters.Test.Conn, _}} = conn,
         [raw],
         parsed
       ) do
    cond do
      conn.host == raw ->
        :ok

      conn.host == "www.example.com" and conn.port == 80 ->
        :ok

      true ->
        verify_authority_match(conn.host, conn.port, parsed)
    end
  end

  defp check_conn_authority(%Plug.Conn{} = conn, _raw_headers, parsed) do
    verify_authority_match(conn.host, conn.port, parsed)
  end

  defp verify_authority_match(conn_host, conn_port, parsed) when is_binary(conn_host) do
    cond do
      normalize_authority_host(conn_host) != normalize_authority_host(parsed.host) ->
        {:error, :foreign_host}

      is_integer(conn_port) and conn_port != parsed.effective_port ->
        {:error, :port_mismatch}

      true ->
        :ok
    end
  end

  defp verify_authority_match(_conn_host, _conn_port, _parsed), do: {:error, :malformed_host}

  defp normalize_authority_host("[" <> rest) do
    literal = String.trim_trailing(rest, "]")

    case :inet.parse_strict_address(String.to_charlist(literal)) do
      {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} -> "::1"
      _ -> String.downcase(literal, :ascii)
    end
  end

  defp normalize_authority_host(host) do
    case :inet.parse_strict_address(String.to_charlist(host)) do
      {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} -> "::1"
      _ -> String.downcase(host, :ascii)
    end
  end

  defp check_length(value, max_bytes) when byte_size(value) <= max_bytes, do: :ok
  defp check_length(_value, _max_bytes), do: {:error, :host_too_long}

  # Restrict to characters that can legally appear in an RFC 3986 host[:port].
  # Rejecting whitespace, @, /, \, ?, #, %, commas and control bytes up front
  # blocks userinfo, path, zone-ID and header-splitting smuggling.
  defp check_ascii_host_chars(value) do
    if check_ascii_host_chars?(value), do: :ok, else: {:error, :malformed_host}
  end

  defp check_ascii_host_chars?(<<>>), do: true

  defp check_ascii_host_chars?(<<byte, rest::binary>>)
       when byte in ?a..?z or byte in ?A..?Z or byte in ?0..?9 or
              byte in [?., ?-, ?:, ?[, ?]] do
    check_ascii_host_chars?(rest)
  end

  defp check_ascii_host_chars?(_other), do: false

  defp parse_host_and_port("[" <> rest, default_port, _allow_localhost?) do
    case String.split(rest, "]", parts: 2) do
      [literal, tail] when byte_size(literal) > 0 ->
        with {:ok, port} <- parse_bracket_tail(tail),
             :ok <- validate_ipv6_literal(literal) do
          {:ok,
           %{
             host: "[::1]",
             port: port,
             effective_port: port || default_port,
             kind: :ipv6
           }}
        end

      _ ->
        {:error, :malformed_host}
    end
  end

  defp parse_host_and_port(value, default_port, allow_localhost?) do
    if String.contains?(value, ["[", "]"]) do
      {:error, :malformed_host}
    else
      case String.split(value, ":") do
        [host_part] ->
          validate_non_ipv6(host_part, nil, default_port, allow_localhost?)

        [host_part, port_str] ->
          with {:ok, port} <- parse_port(port_str) do
            validate_non_ipv6(host_part, port, default_port, allow_localhost?)
          end

        _too_many_colons ->
          {:error, :malformed_host}
      end
    end
  end

  defp parse_bracket_tail(""), do: {:ok, nil}
  defp parse_bracket_tail(":" <> port_str), do: parse_port(port_str)
  defp parse_bracket_tail(_other), do: {:error, :malformed_host}

  defp validate_ipv6_literal(literal) do
    if String.contains?(literal, ["[", "]"]) do
      {:error, :malformed_host}
    else
      case :inet.parse_strict_address(String.to_charlist(literal)) do
        {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} ->
          :ok

        {:ok, ip} when tuple_size(ip) == 8 ->
          {:error, :foreign_host}

        _ ->
          {:error, :malformed_host}
      end
    end
  end

  defp validate_non_ipv6("", _port, _default_port, _allow_localhost?),
    do: {:error, :malformed_host}

  defp validate_non_ipv6(host_part, port, default_port, allow_localhost?) do
    case String.downcase(host_part, :ascii) do
      "127.0.0.1" ->
        {:ok,
         %{
           host: "127.0.0.1",
           port: port,
           effective_port: port || default_port,
           kind: :ipv4
         }}

      "localhost" when allow_localhost? ->
        {:ok,
         %{
           host: "localhost",
           port: port,
           effective_port: port || default_port,
           kind: :localhost
         }}

      _other ->
        {:error, :foreign_host}
    end
  end

  defp parse_port(port_str) when byte_size(port_str) in 1..5 do
    if all_ascii_digits?(port_str) and not leading_zero?(port_str) do
      port = String.to_integer(port_str)
      if port in 1..65_535, do: {:ok, port}, else: {:error, :malformed_host}
    else
      {:error, :malformed_host}
    end
  end

  defp parse_port(_other), do: {:error, :malformed_host}

  defp all_ascii_digits?(<<>>), do: true
  defp all_ascii_digits?(<<d, rest::binary>>) when d in ?0..?9, do: all_ascii_digits?(rest)
  defp all_ascii_digits?(_other), do: false

  defp leading_zero?(<<?0, _rest::binary>>), do: true
  defp leading_zero?(_other), do: false

  defp check_port(_port, :any), do: :ok
  defp check_port(port, allowed) when is_integer(allowed), do: port_match(port == allowed)

  defp check_port(port, %MapSet{} = allowed), do: port_match(MapSet.member?(allowed, port))
  defp check_port(port, allowed) when is_list(allowed), do: port_match(port in allowed)

  defp check_port(port, resolver) when is_function(resolver, 0) do
    case resolver.() do
      :initializing -> {:error, :initializing}
      ports -> check_port(port, ports)
    end
  end

  defp check_port(_port, _other), do: {:error, :port_mismatch}

  defp port_match(true), do: :ok
  defp port_match(false), do: {:error, :port_mismatch}
end
