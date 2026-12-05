defmodule AB.HTTP.Token do
  @moduledoc """
  Cryptographic access token generation, hashing, constant-time comparison and
  HTTP header extraction.

  Secrets are hashed with SHA-256 before storage or comparison so that
  constant-time comparison works identically across mismatched lengths
  (including truncated tokens) and plaintext tokens are never kept in process
  state or ETS tables.
  """

  @default_bytes 32
  @min_bytes 16
  @max_bytes 128
  @default_max_token_bytes 512

  @typedoc "A 32-byte SHA-256 digest of a token."
  @type digest :: <<_::256>>

  @typedoc "Extraction failure reasons."
  @type extract_reason ::
          :missing_token
          | :multiple_auth_headers
          | :malformed_authorization
          | :token_too_long

  @doc """
  Generates a URL-safe base64 token from `byte_length` cryptographically random
  bytes (default 32 bytes, 256 bits of entropy).

  Raises `ArgumentError` if `byte_length` is outside `16..128`.
  """
  @spec generate(16..128) :: String.t()
  def generate(byte_length \\ @default_bytes)

  def generate(byte_length)
      when is_integer(byte_length) and byte_length in @min_bytes..@max_bytes do
    byte_length
    |> :crypto.strong_rand_bytes()
    |> Base.url_encode64(padding: false)
  end

  def generate(byte_length) do
    raise ArgumentError,
          "token byte_length must be an integer in #{@min_bytes}..#{@max_bytes}, " <>
            "got: #{inspect(byte_length)}"
  end

  @doc "Returns the 32-byte SHA-256 digest of `token`."
  @spec digest(binary()) :: digest()
  def digest(token) when is_binary(token), do: :crypto.hash(:sha256, token)

  @doc """
  Compares two binaries in constant time without leaking token length.

  Both inputs are hashed to fixed-length 32-byte SHA-256 digests and compared
  with `:crypto.hash_equals/2`, so truncated or extended inputs take the same
  comparison path without raising on length mismatches. Non-binary arguments
  return `false`.
  """
  @spec secure_compare(term(), term()) :: boolean()
  def secure_compare(left, right) when is_binary(left) and is_binary(right) do
    :crypto.hash_equals(digest(left), digest(right)) and byte_size(left) == byte_size(right)
  end

  def secure_compare(_left, _right), do: false

  @doc """
  Compares a candidate `token` against a stored 32-byte SHA-256 `expected_digest`
  in constant time.
  """
  @spec secure_compare_digest(term(), digest()) :: boolean()
  def secure_compare_digest(token, expected_digest)
      when is_binary(token) and is_binary(expected_digest) and byte_size(expected_digest) == 32 do
    :crypto.hash_equals(digest(token), expected_digest)
  end

  def secure_compare_digest(_token, _expected_digest), do: false

  @doc """
  Compares a candidate `token` against a list of stored 32-byte SHA-256 digests
  without short-circuiting.
  """
  @spec match_any_digest?(term(), [digest()]) :: boolean()
  def match_any_digest?(token, digests) when is_binary(token) and is_list(digests) do
    candidate = digest(token)

    Enum.reduce(digests, false, fn expected, matched? ->
      # Evaluate hash_equals on every digest so timing does not reveal position.
      same? =
        is_binary(expected) and byte_size(expected) == 32 and
          :crypto.hash_equals(candidate, expected)

      matched? or same?
    end)
  end

  def match_any_digest?(_token, _digests), do: false

  @doc """
  Extracts a Bearer token from the raw `"authorization"` request header values.

  Requires exactly one header of the form `"Bearer <token>"` (ASCII
  case-insensitive scheme, single space, non-empty visible-ASCII token within
  `max_token_bytes`).
  """
  @spec extract_bearer([term()], pos_integer()) ::
          {:ok, String.t()} | {:error, extract_reason()}
  def extract_bearer(headers, max_token_bytes \\ @default_max_token_bytes)

  def extract_bearer([], _max_token_bytes), do: {:error, :missing_token}
  def extract_bearer([_, _ | _], _max_token_bytes), do: {:error, :multiple_auth_headers}

  def extract_bearer([header], max_token_bytes)
      when is_binary(header) and is_integer(max_token_bytes) and max_token_bytes > 0 do
    # "Bearer " is 7 bytes; reject oversized headers before inspecting content.
    if byte_size(header) > max_token_bytes + 7 do
      {:error, :token_too_long}
    else
      parse_bearer_header(header, max_token_bytes)
    end
  end

  def extract_bearer(_other, _max_token_bytes), do: {:error, :malformed_authorization}

  @doc """
  Extracts a raw token value from a dedicated custom header list.
  """
  @spec extract_header([term()], pos_integer()) ::
          {:ok, String.t()} | {:error, extract_reason()}
  def extract_header(headers, max_token_bytes \\ @default_max_token_bytes)

  def extract_header([], _max_token_bytes), do: {:error, :missing_token}
  def extract_header([_, _ | _], _max_token_bytes), do: {:error, :multiple_auth_headers}

  def extract_header([value], max_token_bytes)
      when is_binary(value) and is_integer(max_token_bytes) and max_token_bytes > 0 do
    validate_token_syntax(value, max_token_bytes)
  end

  def extract_header(_other, _max_token_bytes), do: {:error, :malformed_authorization}

  @doc """
  Validates token syntax: non-empty visible ASCII (`0x21..0x7E`) up to
  `max_token_bytes`.
  """
  @spec validate_token_syntax(term(), pos_integer()) ::
          {:ok, String.t()} | {:error, :malformed_authorization | :token_too_long}
  def validate_token_syntax(value, max_token_bytes \\ @default_max_token_bytes)

  def validate_token_syntax("", _max_token_bytes), do: {:error, :malformed_authorization}

  def validate_token_syntax(value, max_token_bytes)
      when is_binary(value) and is_integer(max_token_bytes) and max_token_bytes > 0 do
    cond do
      byte_size(value) > max_token_bytes -> {:error, :token_too_long}
      visible_ascii?(value) -> {:ok, value}
      true -> {:error, :malformed_authorization}
    end
  end

  def validate_token_syntax(_other, _max_token_bytes), do: {:error, :malformed_authorization}

  defp parse_bearer_header(<<scheme::binary-size(6), " ", token::binary>>, max_token_bytes) do
    if String.downcase(scheme, :ascii) == "bearer" do
      validate_token_syntax(token, max_token_bytes)
    else
      {:error, :malformed_authorization}
    end
  end

  defp parse_bearer_header(_other, _max_token_bytes), do: {:error, :malformed_authorization}

  defp visible_ascii?(<<>>), do: true

  defp visible_ascii?(<<byte, rest::binary>>) when byte in 0x21..0x7E do
    visible_ascii?(rest)
  end

  defp visible_ascii?(_other), do: false
end
