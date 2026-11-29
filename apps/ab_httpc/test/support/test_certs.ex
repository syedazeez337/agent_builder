defmodule AB.HTTPC.TestCerts do
  @moduledoc false

  require Record

  Record.defrecordp(
    :extension,
    :Extension,
    Record.extract(:Extension, from_lib: "public_key/include/public_key.hrl")
  )

  # RFC 5280 standard OIDs for keyUsage and subjectAltName.
  @oid_key_usage {2, 5, 29, 15}
  @oid_subject_alt_name {2, 5, 29, 17}

  @spec generate(String.t() | :loopback) :: %{server_ssl_opts: keyword(), cacerts: [binary()]}
  def generate(subject \\ :loopback)

  def generate(:loopback) do
    generate_with_san([
      {:dNSName, ~c"localhost"},
      {:iPAddress, <<127, 0, 0, 1>>}
    ])
  end

  def generate(hostname) when is_binary(hostname) do
    san =
      case :inet.parse_strict_address(String.to_charlist(hostname)) do
        {:ok, {a, b, c, d}} ->
          [{:iPAddress, <<a, b, c, d>>}]

        {:ok, {a, b, c, d, e, f, g, h}} ->
          [{:iPAddress, <<a::16, b::16, c::16, d::16, e::16, f::16, g::16, h::16>>}]

        {:error, _} ->
          [{:dNSName, String.to_charlist(hostname)}]
      end

    generate_with_san(san)
  end

  defp generate_with_san(san_entries) do
    %{server_config: server_config, client_config: client_config} =
      :public_key.pkix_test_data(%{
        server_chain: %{
          root: [digest: :sha256, key: {:namedCurve, :secp256r1}],
          intermediates: [],
          peer: [
            digest: :sha256,
            key: {:namedCurve, :secp256r1},
            extensions: [
              extension(
                extnID: @oid_key_usage,
                critical: false,
                extnValue: [:digitalSignature]
              ),
              extension(
                extnID: @oid_subject_alt_name,
                critical: false,
                extnValue: san_entries
              )
            ]
          ]
        },
        client_chain: %{
          root: [digest: :sha256, key: {:namedCurve, :secp256r1}],
          intermediates: [],
          peer: [digest: :sha256, key: {:namedCurve, :secp256r1}]
        }
      })

    cert = Keyword.fetch!(server_config, :cert)
    key = Keyword.fetch!(server_config, :key)
    cacerts = Keyword.fetch!(client_config, :cacerts)

    %{
      server_ssl_opts: [certs_keys: [%{cert: cert, key: key}]],
      cacerts: cacerts
    }
  end
end
