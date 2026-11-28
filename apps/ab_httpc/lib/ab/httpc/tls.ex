defmodule AB.HTTPC.TLS do
  @moduledoc """
  Strict TLS transport options builder for `Mint`, `Finch`, and `Req`.

  Every HTTPS connection verifies both the peer certificate chain and the server
  hostname using RFC 6125 HTTPS rules
  (`:public_key.pkix_verify_hostname_match_fun(:https)`). By default, trusted
  root certificates are loaded from the operating system trust store via OTP's
  `:public_key.cacerts_get/0`.

  Disabling peer verification (`verify: :verify_none`), supplying a custom
  `:verify_fun`, disabling SNI, or configuring legacy TLS versions below 1.2 is
  rejected.
  """

  @default_depth 3
  @allowed_versions [:"tlsv1.3", :"tlsv1.2"]
  @allowed_keys [:cacerts, :depth, :versions, :verify]

  @typedoc "Supported TLS configuration options."
  @type option ::
          {:cacerts, :os | [binary(), ...]}
          | {:depth, pos_integer()}
          | {:versions, [:"tlsv1.2" | :"tlsv1.3", ...]}
          | {:verify, :verify_peer}

  @typedoc "Reasons TLS option validation can fail."
  @type error_reason ::
          {:insecure_tls_option, atom()}
          | {:invalid_tls_option, atom()}
          | {:cacerts_unavailable, term()}

  @doc """
  Builds validated Erlang `:ssl` transport options with peer and hostname
  verification enabled.

  Options:

    * `:cacerts` - `:os` (default, loads from `:public_key.cacerts_get/0`) or a
      non-empty list of DER-encoded CA certificates (for private CAs or local
      test fixtures).
    * `:depth` - maximum certificate chain depth (default `3`).
    * `:versions` - non-empty list of allowed TLS versions (`:"tlsv1.3"`,
      `:"tlsv1.2"`).
    * `:server_name_indication` - explicit SNI hostname (string or charlist).
    * `:verify` - only `:verify_peer` is permitted.
  """
  @spec transport_opts([option()]) :: {:ok, keyword()} | {:error, error_reason()}
  def transport_opts(opts \\ [])

  def transport_opts(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      with :ok <- check_allowed_keys(opts),
           :ok <- check_verify(Keyword.get(opts, :verify, :verify_peer)),
           {:ok, depth} <- validate_depth(Keyword.get(opts, :depth, @default_depth)),
           {:ok, cacerts} <- resolve_cacerts(Keyword.get(opts, :cacerts, :os)),
           {:ok, extra} <- validate_extra_opts(opts) do
        base = [
          verify: :verify_peer,
          cacerts: cacerts,
          depth: depth,
          customize_hostname_check: [
            match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
          ]
        ]

        {:ok, base ++ extra}
      end
    else
      {:error, {:invalid_tls_option, :options}}
    end
  end

  def transport_opts(_other), do: {:error, {:invalid_tls_option, :options}}

  @doc "Builds validated Erlang `:ssl` transport options or raises `ArgumentError`."
  @spec transport_opts!([option()]) :: keyword()
  def transport_opts!(opts \\ []) do
    case transport_opts(opts) do
      {:ok, transport_opts} ->
        transport_opts

      {:error, reason} ->
        raise ArgumentError, "invalid TLS options: #{inspect(reason)}"
    end
  end

  @doc """
  Returns `true` when `reason` represents a TLS verification or handshake error.
  """
  @spec tls_error?(term()) :: boolean()
  def tls_error?({:tls_alert, _alert}), do: true
  def tls_error?({:bad_cert, _detail}), do: true

  def tls_error?(reason)
      when reason in [
             :handshake_failure,
             :unknown_ca,
             :bad_certificate,
             :certificate_expired,
             :certificate_unknown,
             :unsupported_certificate,
             :certificate_revoked,
             :hostname_check_failed,
             :protocol_version,
             :insufficient_security,
             :internal_error
           ],
      do: true

  def tls_error?({:options, _}), do: true
  def tls_error?(_other), do: false

  defp check_allowed_keys(opts) do
    case Enum.find(Keyword.keys(opts), &(&1 not in @allowed_keys)) do
      nil ->
        :ok

      :verify_fun ->
        {:error, {:insecure_tls_option, :verify_fun_forbidden}}

      :partial_chain ->
        {:error, {:insecure_tls_option, :partial_chain_forbidden}}

      :server_name_indication ->
        if Keyword.get(opts, :server_name_indication) == :disable do
          {:error, {:insecure_tls_option, :sni_disable_forbidden}}
        else
          {:error, {:insecure_tls_option, :sni_override_forbidden}}
        end

      key ->
        {:error, {:invalid_tls_option, key}}
    end
  end

  defp check_verify(:verify_peer), do: :ok
  defp check_verify(:verify_none), do: {:error, {:insecure_tls_option, :verify_none_forbidden}}
  defp check_verify(_other), do: {:error, {:insecure_tls_option, :invalid_verify}}

  defp validate_depth(depth) when is_integer(depth) and depth >= 1 and depth <= 16 do
    {:ok, depth}
  end

  defp validate_depth(_other), do: {:error, {:invalid_tls_option, :depth}}

  defp resolve_cacerts(:os) do
    case :public_key.cacerts_get() do
      [_ | _] = certs -> {:ok, certs}
      other -> {:error, {:cacerts_unavailable, other}}
    end
  rescue
    error -> {:error, {:cacerts_unavailable, Exception.message(error)}}
  catch
    :exit, reason -> {:error, {:cacerts_unavailable, reason}}
  end

  defp resolve_cacerts([_ | _] = certs) do
    if Enum.all?(certs, &valid_cacert?/1) do
      {:ok, certs}
    else
      {:error, {:invalid_tls_option, :cacerts}}
    end
  end

  defp resolve_cacerts(_other), do: {:error, {:invalid_tls_option, :cacerts}}

  defp valid_cacert?(cert) when is_binary(cert) and byte_size(cert) > 0, do: true
  defp valid_cacert?({:cert, der, _otp}) when is_binary(der) and byte_size(der) > 0, do: true
  defp valid_cacert?(_other), do: false

  defp validate_extra_opts(opts) do
    validate_versions(Keyword.fetch(opts, :versions))
  end

  defp validate_versions(:error), do: {:ok, []}

  defp validate_versions({:ok, [_ | _] = versions}) do
    if Enum.all?(versions, &(&1 in @allowed_versions)) do
      {:ok, [versions: versions]}
    else
      {:error, {:insecure_tls_option, :versions}}
    end
  end

  defp validate_versions({:ok, _other}), do: {:error, {:invalid_tls_option, :versions}}
end
