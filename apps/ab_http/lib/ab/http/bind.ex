defmodule AB.HTTP.Bind do
  @moduledoc """
  Loopback-only bind address and port validation.

  The local HTTP server binds strictly to IPv4 loopback (`127.0.0.1`) or IPv6
  loopback (`::1`). Wildcard addresses (`0.0.0.0`, `::`), other `127.0.0.0/8`
  addresses, IPv4-mapped IPv6 addresses, and network interface addresses are
  rejected before any socket is opened.
  """

  @ipv4_loopback {127, 0, 0, 1}
  @ipv6_loopback {0, 0, 0, 0, 0, 0, 0, 1}
  @max_ip_bytes 64

  @typedoc "A validated loopback IP address tuple."
  @type ip :: {127, 0, 0, 1} | {0, 0, 0, 0, 0, 0, 0, 1}

  @typedoc "Accepted IP input forms."
  @type ip_input :: ip() | :ipv4 | :ipv6 | String.t()

  @typedoc "A TCP port number, where 0 requests an ephemeral OS-assigned port."
  @type port_number :: 0..65_535

  @typedoc "Validation failure reasons."
  @type error_reason :: :non_loopback_ip | :invalid_ip | :empty_ips | :invalid_port

  @doc "Returns the IPv4 loopback tuple `{127, 0, 0, 1}`."
  @spec ipv4_loopback() :: {127, 0, 0, 1}
  def ipv4_loopback, do: @ipv4_loopback

  @doc "Returns the IPv6 loopback tuple `{0, 0, 0, 0, 0, 0, 0, 1}`."
  @spec ipv6_loopback() :: {0, 0, 0, 0, 0, 0, 0, 1}
  def ipv6_loopback, do: @ipv6_loopback

  @doc "Returns true only for `{127, 0, 0, 1}` and `{0, 0, 0, 0, 0, 0, 0, 1}`."
  @spec loopback_ip?(term()) :: boolean()
  def loopback_ip?(@ipv4_loopback), do: true
  def loopback_ip?(@ipv6_loopback), do: true
  def loopback_ip?(_other), do: false

  @doc """
  Validates and normalizes a bind address to a loopback IP tuple.

  Accepts `{127, 0, 0, 1}`, `{0, 0, 0, 0, 0, 0, 0, 1}`, `:ipv4`, `:ipv6`,
  `"127.0.0.1"`, `"::1"` and `"[::1]"`. Valid non-loopback IP addresses and
  `:any` return `{:error, :non_loopback_ip}`. Malformed values return
  `{:error, :invalid_ip}`.
  """
  @spec validate_ip(term()) :: {:ok, ip()} | {:error, :non_loopback_ip | :invalid_ip}
  def validate_ip(@ipv4_loopback), do: {:ok, @ipv4_loopback}
  def validate_ip(@ipv6_loopback), do: {:ok, @ipv6_loopback}
  def validate_ip(:ipv4), do: {:ok, @ipv4_loopback}
  def validate_ip(:ipv6), do: {:ok, @ipv6_loopback}
  def validate_ip(:any), do: {:error, :non_loopback_ip}

  def validate_ip({a, b, c, d})
      when a in 0..255 and b in 0..255 and c in 0..255 and d in 0..255 do
    {:error, :non_loopback_ip}
  end

  def validate_ip({a, b, c, d, e, f, g, h})
      when a in 0..0xFFFF and b in 0..0xFFFF and c in 0..0xFFFF and d in 0..0xFFFF and
             e in 0..0xFFFF and f in 0..0xFFFF and g in 0..0xFFFF and h in 0..0xFFFF do
    {:error, :non_loopback_ip}
  end

  def validate_ip(value) when is_binary(value) do
    parse_ip_string(value)
  end

  def validate_ip(_other), do: {:error, :invalid_ip}

  @doc """
  Validates a non-empty list of loopback bind addresses and removes duplicates
  while preserving order.
  """
  @spec validate_ips(term()) ::
          {:ok, [ip(), ...]} | {:error, :empty_ips | :non_loopback_ip | :invalid_ip}
  def validate_ips([]), do: {:error, :empty_ips}

  def validate_ips(ips) when length(ips) > 0 do
    ips
    |> Enum.reduce_while({:ok, []}, fn entry, {:ok, acc} ->
      case validate_ip(entry) do
        {:ok, ip} -> {:cont, {:ok, [ip | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, validated} -> {:ok, validated |> Enum.reverse() |> Enum.uniq()}
      {:error, reason} -> {:error, reason}
    end
  end

  def validate_ips(_other), do: {:error, :invalid_ip}

  @doc "Validates a TCP port in `0..65_535`."
  @spec validate_port(term()) :: {:ok, port_number()} | {:error, :invalid_port}
  def validate_port(port) when is_integer(port) and port in 0..65_535, do: {:ok, port}
  def validate_port(_other), do: {:error, :invalid_port}

  @doc """
  Returns explicit socket transport options for a validated loopback address.

  IPv6 listeners always set `ipv6_v6only: true` so Windows, macOS and Linux
  behave identically and never accept dual-stack IPv4 traffic on an IPv6 socket.
  """
  @spec transport_options(ip()) :: [atom() | {atom(), term()}]
  def transport_options(@ipv4_loopback), do: [:inet]
  def transport_options(@ipv6_loopback), do: [:inet6, ipv6_v6only: true]

  @doc "Formats a loopback IP tuple as its canonical string."
  @spec format_ip(ip()) :: String.t()
  def format_ip(@ipv4_loopback), do: "127.0.0.1"
  def format_ip(@ipv6_loopback), do: "::1"

  @doc "Formats a loopback IP and port as an HTTP authority (`host:port`)."
  @spec format_authority(ip(), 1..65_535) :: String.t()
  def format_authority(@ipv4_loopback, port) when is_integer(port) and port in 1..65_535 do
    "127.0.0.1:#{port}"
  end

  def format_authority(@ipv6_loopback, port) when is_integer(port) and port in 1..65_535 do
    "[::1]:#{port}"
  end

  defp parse_ip_string(value) when byte_size(value) == 0 or byte_size(value) > @max_ip_bytes do
    {:error, :invalid_ip}
  end

  defp parse_ip_string(value) do
    if ascii_address_chars?(value) do
      case unwrap_brackets(value) do
        {:ok, raw, :ipv6_only} -> parse_strict_ip(raw, :ipv6_only)
        {:ok, raw, :any} -> parse_strict_ip(raw, :any)
        :error -> {:error, :invalid_ip}
      end
    else
      {:error, :invalid_ip}
    end
  end

  defp unwrap_brackets("[" <> rest) do
    case String.split(rest, "]", parts: 2) do
      [inner, ""] when byte_size(inner) > 0 -> {:ok, inner, :ipv6_only}
      _ -> :error
    end
  end

  defp unwrap_brackets(value) do
    if String.contains?(value, ["[", "]"]) do
      :error
    else
      {:ok, value, :any}
    end
  end

  defp parse_strict_ip(raw, expected_family) do
    case :inet.parse_strict_address(String.to_charlist(raw)) do
      {:ok, @ipv4_loopback} when expected_family == :any ->
        {:ok, @ipv4_loopback}

      {:ok, @ipv6_loopback} ->
        {:ok, @ipv6_loopback}

      {:ok, ip} when tuple_size(ip) == 4 and expected_family == :ipv6_only ->
        {:error, :invalid_ip}

      {:ok, _other_ip} ->
        {:error, :non_loopback_ip}

      {:error, :einval} ->
        {:error, :invalid_ip}
    end
  end

  defp ascii_address_chars?(<<>>), do: true

  defp ascii_address_chars?(<<byte, rest::binary>>)
       when byte in ?0..?9 or byte in ?a..?f or byte in ?A..?F or byte in [?., ?:, ?[, ?]] do
    ascii_address_chars?(rest)
  end

  defp ascii_address_chars?(_other), do: false
end
