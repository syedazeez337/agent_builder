defmodule AB.Data.Hash do
  @moduledoc """
  SHA-256 hashing, streaming digests, and constant-time verification.

  Canonical digests are 64 lowercase hexadecimal ASCII characters. Tagged
  references use the `"sha256:<hex>"` form.
  """

  @chunk_size 65_536

  @typedoc "A canonical 64-character lowercase hexadecimal SHA-256 digest."
  @type digest :: String.t()

  @typedoc "A digest prefixed with `\"sha256:\"`."
  @type tagged_digest :: String.t()

  @typedoc "Incremental SHA-256 hash state."
  @type state :: :crypto.hash_state()

  @typedoc "Options for `parse/2`."
  @type parse_option :: {:case, :lower | :any}

  @doc "Computes the canonical lowercase hex SHA-256 digest of iodata."
  @spec sha256(iodata()) :: digest()
  def sha256(data) when is_binary(data) or is_list(data) do
    data
    |> sha256_raw()
    |> Base.encode16(case: :lower)
  end

  @doc "Computes the raw 32-byte SHA-256 digest of iodata."
  @spec sha256_raw(iodata()) :: <<_::256>>
  def sha256_raw(data) when is_binary(data) or is_list(data) do
    :crypto.hash(:sha256, data)
  end

  @doc "Initializes an incremental SHA-256 hash state."
  @spec init() :: state()
  def init do
    :crypto.hash_init(:sha256)
  end

  @doc "Feeds an iodata chunk into an incremental SHA-256 hash state."
  @spec update(state(), iodata()) :: state()
  def update(state, chunk) when is_binary(chunk) or is_list(chunk) do
    :crypto.hash_update(state, chunk)
  end

  @doc "Finalizes an incremental SHA-256 hash state into a canonical hex digest."
  @spec final(state()) :: digest()
  def final(state) do
    state
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  @doc "Computes the SHA-256 digest of an enumerable of iodata chunks."
  @spec sha256_stream(Enumerable.t()) :: digest()
  def sha256_stream(enumerable) do
    enumerable
    |> Enum.reduce(init(), fn chunk, state -> update(state, chunk) end)
    |> final()
  end

  @doc """
  Streams a regular file from disk and computes its SHA-256 digest.

  Returns `{:error, :eisdir}` when `path` is a directory, `{:error, :enoent}`
  when missing, or another POSIX error atom on failure.
  """
  @spec sha256_file(Path.t()) :: {:ok, digest()} | {:error, File.posix()}
  def sha256_file(path) when is_binary(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular}} -> hash_regular_file(path)
      {:ok, %File.Stat{type: :directory}} -> {:error, :eisdir}
      {:ok, %File.Stat{type: _other}} -> {:error, :einval}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Computes the SHA-256 digest of `term` encoded as canonical JSON.

  Two JSON objects with equal keys and values produce the same digest regardless
  of Elixir map key order.
  """
  @spec sha256_json(term()) :: {:ok, digest()} | {:error, AB.Data.JSON.encode_error()}
  def sha256_json(term) do
    case AB.Data.JSON.encode_to_iodata(term, canonical: true) do
      {:ok, iodata} -> {:ok, sha256(iodata)}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Returns `true` when `value` is a canonical 64-char lowercase hex SHA-256 digest."
  @spec valid?(term()) :: boolean()
  def valid?(value) when is_binary(value) and byte_size(value) == 64 do
    lower_hex?(value)
  end

  def valid?(_other), do: false

  @doc """
  Formats a canonical SHA-256 digest as `\"sha256:<hex>\"`.
  """
  @spec format(term()) :: {:ok, tagged_digest()} | {:error, :invalid_digest}
  def format(digest) do
    case parse(digest) do
      {:ok, canonical} -> {:ok, "sha256:" <> canonical}
      {:error, :invalid_digest} -> {:error, :invalid_digest}
    end
  end

  @doc """
  Parses either a bare 64-char hex digest or a `\"sha256:<hex>\"` reference.

  Options:

    * `:case` - `:lower` (default, rejects uppercase hex) or `:any` (normalizes
      valid hex to lowercase).
  """
  @spec parse(term(), [parse_option()]) :: {:ok, digest()} | {:error, :invalid_digest}
  def parse(input, opts \\ [])

  def parse("sha256:" <> hex, opts) when is_list(opts) do
    parse_hex(hex, Keyword.get(opts, :case, :lower))
  end

  def parse(hex, opts) when is_binary(hex) and is_list(opts) do
    parse_hex(hex, Keyword.get(opts, :case, :lower))
  end

  def parse(_other, _opts), do: {:error, :invalid_digest}

  @doc """
  Verifies iodata against an expected digest (bare or `\"sha256:<hex>\"`) using
  constant-time comparison.
  """
  @spec verify(iodata(), term()) :: :ok | {:error, :mismatch | :invalid_digest}
  def verify(data, expected) when is_binary(data) or is_list(data) do
    case parse(expected) do
      {:ok, expected_hex} ->
        actual_hex = sha256(data)

        if :crypto.hash_equals(actual_hex, expected_hex) do
          :ok
        else
          {:error, :mismatch}
        end

      {:error, :invalid_digest} ->
        {:error, :invalid_digest}
    end
  end

  @doc """
  Streams a file and verifies its SHA-256 digest in constant time.
  """
  @spec verify_file(Path.t(), term()) ::
          :ok | {:error, :mismatch | :invalid_digest | File.posix()}
  def verify_file(path, expected) when is_binary(path) do
    with {:ok, expected_hex} <- parse(expected),
         {:ok, actual_hex} <- sha256_file(path) do
      if :crypto.hash_equals(actual_hex, expected_hex) do
        :ok
      else
        {:error, :mismatch}
      end
    end
  end

  defp hash_regular_file(path) do
    case :file.open(path, [:read, :binary, :raw]) do
      {:ok, io} ->
        try do
          hash_io(io, init())
        after
          :file.close(io)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp hash_io(io, state) do
    case :file.read(io, @chunk_size) do
      {:ok, chunk} -> hash_io(io, update(state, chunk))
      :eof -> {:ok, final(state)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp parse_hex(hex, :lower) when byte_size(hex) == 64 do
    if lower_hex?(hex), do: {:ok, hex}, else: {:error, :invalid_digest}
  end

  defp parse_hex(hex, :any) when byte_size(hex) == 64 do
    if any_hex?(hex), do: {:ok, String.downcase(hex)}, else: {:error, :invalid_digest}
  end

  defp parse_hex(_hex, _case_mode), do: {:error, :invalid_digest}

  defp lower_hex?(<<c, rest::binary>>) when c in ?0..?9 or c in ?a..?f, do: lower_hex?(rest)
  defp lower_hex?(<<>>), do: true
  defp lower_hex?(_other), do: false

  defp any_hex?(<<c, rest::binary>>) when c in ?0..?9 or c in ?a..?f or c in ?A..?F do
    any_hex?(rest)
  end

  defp any_hex?(<<>>), do: true
  defp any_hex?(_other), do: false
end
