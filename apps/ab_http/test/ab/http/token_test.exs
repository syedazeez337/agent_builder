defmodule AB.HTTP.TokenTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AB.HTTP.Token

  describe "generate/1" do
    test "generates unique high-entropy URL-safe tokens" do
      first = Token.generate()
      second = Token.generate()

      assert is_binary(first)
      assert byte_size(first) == 43
      assert first != second
      assert {:ok, _} = Base.url_decode64(first, padding: false)
    end

    test "rejects invalid byte lengths" do
      for bad <- [0, 8, 15, 129, -1, :bad] do
        assert_raise ArgumentError, fn -> Token.generate(bad) end
      end
    end
  end

  describe "secure_compare/2 and digest comparison" do
    test "accepts identical tokens and rejects wrong, truncated and extended tokens" do
      token = Token.generate()
      digest = Token.digest(token)

      assert Token.secure_compare(token, token)
      assert Token.secure_compare_digest(token, digest)
      assert Token.match_any_digest?(token, [Token.digest(Token.generate()), digest])

      # Truncated prefixes of every length fail without raising.
      for len <- [0, 1, 8, byte_size(token) - 1] do
        truncated = binary_part(token, 0, len)
        refute Token.secure_compare(truncated, token)
        refute Token.secure_compare(token, truncated)
        refute Token.secure_compare_digest(truncated, digest)
      end

      # Extended or single-character-flipped tokens fail.
      refute Token.secure_compare(token <> "x", token)
      refute Token.secure_compare_digest(token <> "x", digest)
      flipped = flip_first_byte(token)
      refute Token.secure_compare(flipped, token)
      refute Token.secure_compare_digest(flipped, digest)

      # Non-binary inputs safely return false.
      refute Token.secure_compare(nil, token)
      refute Token.secure_compare(token, nil)
      refute Token.secure_compare_digest(nil, digest)
      refute Token.match_any_digest?(token, [])
    end
  end

  describe "extract_bearer/2 failure cases" do
    test "rejects missing, duplicate, wrong-scheme, empty, whitespace and oversized headers" do
      assert {:error, :missing_token} = Token.extract_bearer([])

      assert {:error, :multiple_auth_headers} = Token.extract_bearer(["Bearer a", "Bearer b"])

      for malformed <- [
            "",
            "Bearer",
            "Bearer ",
            "Bearer  token",
            "Bearer token ",
            "Bearer tok1 tok2",
            "Bearer tok\r\n",
            "Bearer tok\0en",
            "Bearer tok\ten",
            "Basic dXNlcjpwYXNz",
            "Token secret",
            "secret"
          ] do
        assert {:error, :malformed_authorization} = Token.extract_bearer([malformed])
      end

      huge = "Bearer " <> String.duplicate("a", 513)
      assert {:error, :token_too_long} = Token.extract_bearer([huge], 512)
    end

    test "accepts Bearer scheme case-insensitively while preserving token case" do
      token = "AbCdEf123456-_."
      assert {:ok, ^token} = Token.extract_bearer(["Bearer " <> token])
      assert {:ok, ^token} = Token.extract_bearer(["bearer " <> token])
      assert {:ok, ^token} = Token.extract_bearer(["BEARER " <> token])
    end
  end

  describe "properties" do
    property "secure_compare/2 matches binary equality for all binary pairs" do
      check all(left <- binary(), right <- binary()) do
        assert Token.secure_compare(left, right) == (left == right)
      end
    end

    property "extract_bearer/2 never crashes on arbitrary header binaries" do
      check all(header <- binary()) do
        case Token.extract_bearer([header], 128) do
          {:ok, token} ->
            assert byte_size(token) in 1..128

          {:error, reason} ->
            assert reason in [:malformed_authorization, :token_too_long]
        end
      end
    end
  end

  defp flip_first_byte(<<byte, rest::binary>>) do
    replacement = if byte == ?a, do: ?b, else: ?a
    <<replacement, rest::binary>>
  end
end
