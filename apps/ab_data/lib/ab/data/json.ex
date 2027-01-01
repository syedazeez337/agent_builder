defmodule AB.Data.JSON do
  @moduledoc """
  Strict boundary JSON encoding, decoding, and term validation built on Elixir's
  standard `JSON` module.

  All boundary functions return `{:ok, value}` or `{:error, reason}` tuples,
  enforce a default input size limit (`default_max_bytes/0`), and reject
  duplicate object members by default on both decode and encode.

  ## Numeric model

    * Decoding uses Elixir's `JSON` integer and IEEE 754 binary64 float parsing.
      It rejects integers over 310 digits (`:integer_too_large`), float
      overflow (`:number_overflow`), and a non-zero float that rounds to zero,
      such as `1e-400` (`:number_underflow`). The error carries the literal as
      OTP's parser reports it, which inserts `.0` before the exponent of a
      literal without a fraction (`1.0e-400`). Floats keep binary64 precision
      and `-0.0` decodes as `-0.0`. Integers within 310 digits stay exact.
    * Encoding rejects integers over 310 decimal digits in both standard and
      canonical modes so every encoded value remains decodable by `decode/2`.
    * Canonical encoding (`canonical: true`) follows RFC 8785 (JCS): object keys
      are sorted by UTF-16 code units, colliding stringified keys are rejected,
      and numbers use RFC 8785 section 3.2.2.3 with an extension for exact
      integers. Numerically equal integers and floats serialize identically.
      When a float is formatted as an integer literal, the digits preserve
      its exact integer value. Exact integers without a binary64 equivalent
      (such as `9_007_199_254_740_993`) also serialize verbatim.

  Elixir's `JSON` module decodes JSON `null` to `nil`; combine this module with
  `AB.Data.Field` whenever callers must distinguish a missing key from an
  explicit `null`.

  Emits `:telemetry` events `[:ab, :data, :json, :decode]` and
  `[:ab, :data, :json, :encode]`.
  """

  alias AB.Data.Telemetry

  @default_max_bytes 10 * 1024 * 1024
  @default_max_depth 64
  @default_max_nodes 100_000
  @max_integer_digits 310
  @max_abs_integer Integer.pow(10, @max_integer_digits) - 1
  @max_safe_integer Integer.pow(2, 53) - 1
  @max_finite_float_int (Integer.pow(2, 53) - 1) * Integer.pow(2, 971)

  @typedoc "Options for `decode/2` and `decode_object/2`."
  @type decode_option ::
          {:reject_duplicate_keys, boolean()}
          | {:max_bytes, pos_integer() | :infinity}
          | {:max_depth, pos_integer() | :infinity}
          | {:max_nodes, pos_integer() | :infinity}

  @typedoc "Options for `encode/2` and `encode_to_iodata/2`."
  @type encode_option :: {:canonical, boolean()}

  @typedoc "Options for `validate_value/2`."
  @type validate_value_option ::
          {:max_depth, pos_integer()}
          | {:max_nodes, pos_integer()}

  @typedoc "Reasons decoding can fail."
  @type decode_error ::
          {:invalid_input, :expected_binary}
          | {:invalid_option, atom()}
          | {:payload_too_large, non_neg_integer(), pos_integer()}
          | {:max_depth_exceeded, pos_integer()}
          | {:max_nodes_exceeded, pos_integer()}
          | {:duplicate_key, String.t()}
          | {:number_underflow, String.t()}
          | {:number_overflow, String.t()}
          | {:integer_too_large, non_neg_integer()}
          | {:expected_object, term()}
          | JSON.decode_error_reason()

  @typedoc "Reasons encoding can fail."
  @type encode_error :: {:encode_error, String.t()}

  @typedoc "Reasons in-memory JSON value validation can fail."
  @type value_error ::
          {:invalid_utf8, String.t()}
          | {:invalid_key, String.t()}
          | {:unsupported_type, String.t(), atom()}
          | {:integer_too_large, String.t()}
          | {:improper_list, String.t()}
          | {:max_depth_exceeded, String.t(), pos_integer()}
          | {:max_nodes_exceeded, pos_integer()}
          | {:invalid_option, atom()}

  @doc "Returns the default maximum JSON payload size in bytes (10 MiB)."
  @spec default_max_bytes() :: pos_integer()
  def default_max_bytes, do: @default_max_bytes

  @doc "Returns the default maximum nesting depth for `decode/2` and `validate_value/2`."
  @spec default_max_depth() :: pos_integer()
  def default_max_depth, do: @default_max_depth

  @doc "Returns the default maximum node count for `decode/2` and `validate_value/2`."
  @spec default_max_nodes() :: pos_integer()
  def default_max_nodes, do: @default_max_nodes

  @doc """
  Decodes a JSON binary into Elixir terms.

  Options:

    * `:reject_duplicate_keys` - when `true` (default), fails with
      `{:error, {:duplicate_key, key}}` if any object contains duplicate keys
      after Unicode unescaping.
    * `:max_bytes` - maximum allowed input size in bytes, or `:infinity`.
      Defaults to `default_max_bytes/0` (10 MiB).
    * `:max_depth` - maximum container nesting depth enforced during parsing,
      or `:infinity`. Defaults to `default_max_depth/0` (64).
    * `:max_nodes` - maximum JSON values materialized during parsing, or
      `:infinity`. Defaults to `default_max_nodes/0` (100_000).
  """
  @spec decode(term(), [decode_option()]) :: {:ok, term()} | {:error, decode_error()}
  def decode(binary, opts \\ [])

  def decode(binary, opts) when is_binary(binary) and is_list(opts) do
    if Keyword.keyword?(opts) do
      start = System.monotonic_time()
      max_bytes = Keyword.get(opts, :max_bytes, @default_max_bytes)
      max_depth = Keyword.get(opts, :max_depth, @default_max_depth)
      max_nodes = Keyword.get(opts, :max_nodes, @default_max_nodes)
      reject_dups? = Keyword.get(opts, :reject_duplicate_keys, true)
      bytes = byte_size(binary)

      result = do_decode(binary, bytes, max_bytes, max_depth, max_nodes, reject_dups?)

      {status, reason_tag} =
        case result do
          {:ok, _value} -> {:ok, nil}
          {:error, reason} -> {:error, Telemetry.error_tag(reason)}
        end

      Telemetry.emit(
        [:ab, :data, :json, :decode],
        %{duration: Telemetry.duration_since(start), bytes: bytes},
        %{result: status, reason: reason_tag, reject_duplicate_keys: reject_dups? == true}
      )

      result
    else
      {:error, {:invalid_option, :opts}}
    end
  end

  def decode(_other, opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      Telemetry.emit(
        [:ab, :data, :json, :decode],
        %{duration: 0, bytes: 0},
        %{result: :error, reason: :invalid_input, reject_duplicate_keys: true}
      )

      {:error, {:invalid_input, :expected_binary}}
    else
      {:error, {:invalid_option, :opts}}
    end
  end

  def decode(_other, _opts), do: {:error, {:invalid_option, :opts}}

  @doc "Decodes a JSON binary or raises `ArgumentError` on failure."
  @spec decode!(term(), [decode_option()]) :: term()
  def decode!(binary, opts \\ []) do
    case decode(binary, opts) do
      {:ok, value} -> value
      {:error, reason} -> raise ArgumentError, "JSON decode failed: #{inspect(reason)}"
    end
  end

  @doc """
  Decodes a JSON binary and requires the top-level value to be a JSON object.
  """
  @spec decode_object(term(), [decode_option()]) :: {:ok, map()} | {:error, decode_error()}
  def decode_object(binary, opts \\ []) do
    case decode(binary, opts) do
      {:ok, map} when is_map(map) -> {:ok, map}
      {:ok, other} -> {:error, {:expected_object, other}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Encodes an Elixir term to JSON iodata.

  Rejects maps whose keys collide after string conversion in both standard and
  canonical mode.

  Options:

    * `:canonical` - when `true`, sorts object keys deterministically by UTF-16
      code unit order and formats numbers per RFC 8785 section 3.2.2.3.
      Defaults to `false`.
  """
  @spec encode_to_iodata(term(), [encode_option()]) ::
          {:ok, iodata()} | {:error, encode_error()}
  def encode_to_iodata(term, opts \\ []) when is_list(opts) do
    if not Keyword.keyword?(opts) do
      {:error, {:encode_error, "expected keyword list options"}}
    else
      start = System.monotonic_time()
      canonical? = Keyword.get(opts, :canonical, false)
      encoder = if canonical?, do: &canonical_encode/2, else: &strict_encode/2

      result =
        try do
          {:ok, JSON.encode_to_iodata!(term, encoder)}
        rescue
          error in [Protocol.UndefinedError, ArgumentError, ErlangError] ->
            {:error, {:encode_error, Exception.message(error)}}
        end

      {status, bytes, reason_tag} =
        case result do
          {:ok, iodata} -> {:ok, IO.iodata_length(iodata), nil}
          {:error, reason} -> {:error, 0, Telemetry.error_tag(reason)}
        end

      Telemetry.emit(
        [:ab, :data, :json, :encode],
        %{duration: Telemetry.duration_since(start), bytes: bytes},
        %{result: status, canonical: canonical? == true, reason: reason_tag}
      )

      result
    end
  end

  @doc "Encodes an Elixir term to a JSON binary string."
  @spec encode(term(), [encode_option()]) :: {:ok, String.t()} | {:error, encode_error()}
  def encode(term, opts \\ []) when is_list(opts) do
    case encode_to_iodata(term, opts) do
      {:ok, iodata} -> {:ok, IO.iodata_to_binary(iodata)}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Encodes an Elixir term to a JSON binary string or raises `ArgumentError`."
  @spec encode!(term(), [encode_option()]) :: String.t()
  def encode!(term, opts \\ []) when is_list(opts) do
    case encode(term, opts) do
      {:ok, binary} ->
        binary

      {:error, {:encode_error, message}} ->
        raise ArgumentError, "JSON encode failed: #{message}"
    end
  end

  @doc "Encodes an Elixir term as canonical JSON (RFC 8785)."
  @spec encode_canonical(term()) :: {:ok, String.t()} | {:error, encode_error()}
  def encode_canonical(term) do
    encode(term, canonical: true)
  end

  @doc "Encodes an Elixir term as canonical JSON (RFC 8785) or raises `ArgumentError`."
  @spec encode_canonical!(term()) :: String.t()
  def encode_canonical!(term) do
    encode!(term, canonical: true)
  end

  @doc """
  Recursively validates that an in-memory Elixir term conforms to the strict
  JSON data model: `nil`, booleans, integers, finite floats, valid UTF-8 strings,
  proper lists, and plain maps with valid UTF-8 string keys.

  Rejects PIDs, references, ports, functions, tuples, structs, non-boolean
  atoms, invalid UTF-8 binaries, improper lists, and inputs exceeding
  `:max_depth` or `:max_nodes`.
  """
  @spec validate_value(term(), [validate_value_option()]) :: :ok | {:error, value_error()}
  def validate_value(value, opts \\ []) when is_list(opts) do
    if not Keyword.keyword?(opts) do
      {:error, {:invalid_option, :opts}}
    else
      max_depth = Keyword.get(opts, :max_depth, @default_max_depth)
      max_nodes = Keyword.get(opts, :max_nodes, @default_max_nodes)

      cond do
        not is_integer(max_depth) or max_depth < 1 ->
          {:error, {:invalid_option, :max_depth}}

        not is_integer(max_nodes) or max_nodes < 1 ->
          {:error, {:invalid_option, :max_nodes}}

        true ->
          case check_value(value, [], 0, max_depth, max_nodes, max_nodes) do
            {:ok, _remaining} -> :ok
            {:error, reason} -> {:error, reason}
          end
      end
    end
  end

  # --- Decoding ---

  defp do_decode(binary, bytes, max_bytes, max_depth, max_nodes, reject_dups?) do
    cond do
      not is_boolean(reject_dups?) ->
        {:error, {:invalid_option, :reject_duplicate_keys}}

      not valid_limit?(max_bytes) ->
        {:error, {:invalid_option, :max_bytes}}

      not valid_limit?(max_depth) ->
        {:error, {:invalid_option, :max_depth}}

      not valid_limit?(max_nodes) ->
        {:error, {:invalid_option, :max_nodes}}

      is_integer(max_bytes) and bytes > max_bytes ->
        {:error, {:payload_too_large, bytes, max_bytes}}

      true ->
        decode_with_policy(binary, max_depth, max_nodes, reject_dups?)
    end
  end

  defp valid_limit?(:infinity), do: true
  defp valid_limit?(n) when is_integer(n) and n >= 1, do: true
  defp valid_limit?(_other), do: false

  # OTP's :json catches everything raised or thrown by the float decoder, so
  # decode_float/1 returns a {:ab_bad_number, reason} marker instead. Container
  # start/push callbacks are not wrapped, so depth, node count, duplicates, and
  # bad-number markers abort parsing immediately before materializing more data.
  defp decode_with_policy(binary, max_depth, max_nodes, reject_dups?) do
    counter = if is_integer(max_nodes), do: :atomics.new(1, signed: false), else: nil

    array_start = fn parent_acc ->
      next_depth = elem(parent_acc, 1) + 1
      check_depth!(next_depth, max_depth)
      bump_nodes!(counter, max_nodes)
      {:arr, next_depth, []}
    end

    array_push = fn value, {:arr, depth, items} ->
      checked = check_number!(value)
      unless is_container?(checked), do: bump_nodes!(counter, max_nodes)
      {:arr, depth, [checked | items]}
    end

    array_finish = fn {:arr, _depth, items}, old_acc ->
      {:lists.reverse(items), old_acc}
    end

    object_start = fn parent_acc ->
      next_depth = elem(parent_acc, 1) + 1
      check_depth!(next_depth, max_depth)
      bump_nodes!(counter, max_nodes)
      if reject_dups?, do: {:obj, next_depth, %{}}, else: {:obj, next_depth, []}
    end

    object_push =
      if reject_dups? do
        fn key, value, {:obj, depth, map} ->
          if Map.has_key?(map, key), do: throw({:ab_json, {:duplicate_key, key}})
          checked = check_number!(value)
          unless is_container?(checked), do: bump_nodes!(counter, max_nodes)
          {:obj, depth, Map.put(map, key, checked)}
        end
      else
        fn key, value, {:obj, depth, pairs} ->
          checked = check_number!(value)
          unless is_container?(checked), do: bump_nodes!(counter, max_nodes)
          {:obj, depth, [{key, checked} | pairs]}
        end
      end

    object_finish =
      if reject_dups? do
        fn {:obj, _depth, map}, old_acc -> {map, old_acc} end
      else
        fn {:obj, _depth, pairs}, old_acc -> {:maps.from_list(:lists.reverse(pairs)), old_acc} end
      end

    decoders = [
      integer: &decode_integer/1,
      float: &decode_float/1,
      array_start: array_start,
      array_push: array_push,
      array_finish: array_finish,
      object_start: object_start,
      object_push: object_push,
      object_finish: object_finish
    ]

    try do
      case JSON.decode(binary, {:root, 0}, decoders) do
        {value, _acc, rest} ->
          check_number!(value)
          check_trailing(binary, value, rest)

        {:error, reason} ->
          {:error, reason}
      end
    catch
      {:ab_json, reason} -> {:error, reason}
    end
  end

  defp check_depth!(_depth, :infinity), do: :ok

  defp check_depth!(depth, max_depth) when depth > max_depth do
    throw({:ab_json, {:max_depth_exceeded, max_depth}})
  end

  defp check_depth!(_depth, _max_depth), do: :ok

  defp bump_nodes!(nil, :infinity), do: :ok

  defp bump_nodes!(counter, max_nodes) do
    if :atomics.add_get(counter, 1, 1) > max_nodes do
      throw({:ab_json, {:max_nodes_exceeded, max_nodes}})
    end

    :ok
  end

  defp is_container?(value), do: is_list(value) or is_map(value)

  defp check_number!({:ab_bad_number, reason}), do: throw({:ab_json, reason})
  defp check_number!(value), do: value

  defp decode_integer(raw) do
    digits =
      case raw do
        <<"-", rest::binary>> -> byte_size(rest)
        _ -> byte_size(raw)
      end

    if digits > @max_integer_digits do
      {:ab_bad_number, {:integer_too_large, digits}}
    else
      String.to_integer(raw)
    end
  end

  # OTP's :json passes the float literal with ".0" inserted before the
  # exponent when the literal has no fraction, so `raw` can differ from the
  # input bytes.
  defp decode_float(raw) do
    case Float.parse(raw) do
      {value, ""} ->
        if value == 0.0 and non_zero_mantissa?(raw) do
          {:ab_bad_number, {:number_underflow, raw}}
        else
          value
        end

      _overflow ->
        {:ab_bad_number, {:number_overflow, raw}}
    end
  end

  defp non_zero_mantissa?(<<c, _rest::binary>>) when c in [?e, ?E], do: false
  defp non_zero_mantissa?(<<c, _rest::binary>>) when c in ?1..?9, do: true
  defp non_zero_mantissa?(<<_c, rest::binary>>), do: non_zero_mantissa?(rest)
  defp non_zero_mantissa?(<<>>), do: false

  # JSON.decode/3 returns unconsumed trailing bytes, so enforce RFC 8259
  # single-value completeness here.
  defp check_trailing(binary, value, rest) do
    case skip_json_ws(rest) do
      <<>> ->
        {:ok, value}

      <<byte, _::binary>> = remaining ->
        offset = byte_size(binary) - byte_size(remaining)
        {:error, {:invalid_byte, offset, byte}}
    end
  end

  defp skip_json_ws(<<byte, rest::binary>>) when byte in [?\s, ?\t, ?\n, ?\r] do
    skip_json_ws(rest)
  end

  defp skip_json_ws(rest), do: rest

  # --- Encoding ---

  defp strict_encode(%_{} = struct, encoder) do
    JSON.protocol_encode(struct, encoder)
  end

  defp strict_encode(map, encoder) when is_map(map) do
    assert_map_unique_keys!(map)
    JSON.protocol_encode(map, encoder)
  end

  defp strict_encode(value, encoder) when is_integer(value) do
    check_integer_limit!(value)
    JSON.protocol_encode(value, encoder)
  end

  # Flatten large encoded strings into off-heap ref-counted binaries so
  # escape-heavy payloads do not accumulate giant cons-list iodata trees on
  # bounded process heaps.
  defp strict_encode(value, encoder) when is_binary(value) and byte_size(value) >= 1_024 do
    value |> JSON.protocol_encode(encoder) |> IO.iodata_to_binary()
  end

  defp strict_encode(value, encoder) do
    JSON.protocol_encode(value, encoder)
  end

  defp check_integer_limit!(value) when abs(value) > @max_abs_integer do
    raise ArgumentError, "integer exceeds 310-digit JSON limit"
  end

  defp check_integer_limit!(_value), do: :ok

  defp assert_map_unique_keys!(map) do
    if not Enum.all?(map, fn {k, _v} -> is_binary(k) end) do
      Enum.reduce(map, %{}, fn {k, _v}, seen ->
        key = stringify_key!(k)

        if Map.has_key?(seen, key) do
          raise ArgumentError, "duplicate JSON object key after key conversion: #{inspect(key)}"
        else
          Map.put(seen, key, true)
        end
      end)
    end

    :ok
  end

  defp canonical_encode(%_{} = struct, encoder) do
    JSON.protocol_encode(struct, encoder)
  end

  defp canonical_encode(map, encoder) when is_map(map) do
    encode_sorted_map(map, encoder)
  end

  defp canonical_encode(value, _encoder) when is_float(value) do
    canonical_float(value)
  end

  defp canonical_encode(value, _encoder) when is_integer(value) do
    check_integer_limit!(value)
    canonical_integer(value)
  end

  defp canonical_encode(value, _encoder) when is_binary(value) and byte_size(value) >= 1_024 do
    value |> canonical_string!() |> IO.iodata_to_binary()
  end

  defp canonical_encode(value, _encoder) when is_binary(value) do
    canonical_string!(value)
  end

  defp canonical_encode(value, encoder) do
    JSON.protocol_encode(value, encoder)
  end

  # Integers mathematically equal to an IEEE 754 binary64 float (such as 10^21
  # and 1.0e21) must serialize identically to that float so canonical digests
  # match. Exact integers not equal to any binary64 float serialize verbatim.
  defp canonical_integer(value) when abs(value) <= @max_safe_integer do
    Integer.to_string(value)
  end

  defp canonical_integer(value) when abs(value) <= @max_finite_float_int do
    as_float = value * 1.0

    if value == as_float do
      canonical_float(as_float)
    else
      Integer.to_string(value)
    end
  end

  defp canonical_integer(value) do
    Integer.to_string(value)
  end

  defp canonical_float(value) when value == 0.0, do: "0"

  defp canonical_float(value) do
    raw = :erlang.float_to_binary(value, [:short])
    {sign, unsigned} = strip_sign(raw)
    {digits, n} = parse_short_float(unsigned)
    k = byte_size(digits)

    # The decoder reads plain integer literals exactly. Shortest float digits
    # here could otherwise collide with a different, exact integer.
    if k <= n and n <= 21 and abs(value) > @max_safe_integer do
      Integer.to_string(trunc(value))
    else
      formatted = format_ecmascript_number(digits, k, n)
      if sign == "-", do: "-" <> formatted, else: formatted
    end
  end

  defp strip_sign("-" <> rest), do: {"-", rest}
  defp strip_sign(other), do: {"", other}

  defp parse_short_float(unsigned) do
    {mantissa, exp} =
      case String.split(unsigned, "e", parts: 2) do
        [m] -> {m, 0}
        [m, e] -> {m, String.to_integer(e)}
      end

    {raw_digits, frac_len} =
      case String.split(mantissa, ".", parts: 2) do
        [i] -> {i, 0}
        [i, f] -> {i <> f, byte_size(f)}
      end

    no_lead = String.trim_leading(raw_digits, "0")
    digits = String.trim_trailing(no_lead, "0")
    stripped_trailing = byte_size(no_lead) - byte_size(digits)
    k = byte_size(digits)
    n = exp - frac_len + stripped_trailing + k
    {digits, n}
  end

  # RFC 8785 section 3.2.2.3 / ECMA-262 Number::toString.
  defp format_ecmascript_number(digits, k, n) when k <= n and n <= 21 do
    digits <> String.duplicate("0", n - k)
  end

  defp format_ecmascript_number(digits, k, n) when 0 < n and n < k do
    binary_part(digits, 0, n) <> "." <> binary_part(digits, n, k - n)
  end

  defp format_ecmascript_number(digits, _k, n) when -6 < n and n <= 0 do
    "0." <> String.duplicate("0", -n) <> digits
  end

  defp format_ecmascript_number(digits, 1, n) do
    digits <> "e" <> signed_exponent(n - 1)
  end

  defp format_ecmascript_number(digits, k, n) do
    binary_part(digits, 0, 1) <>
      "." <>
      binary_part(digits, 1, k - 1) <>
      "e" <>
      signed_exponent(n - 1)
  end

  defp signed_exponent(e) when e >= 0, do: "+" <> Integer.to_string(e)
  defp signed_exponent(e), do: Integer.to_string(e)

  defp encode_sorted_map(map, _encoder) when map_size(map) == 0, do: "{}"

  defp encode_sorted_map(map, encoder) do
    entries =
      map
      |> Enum.map(fn {k, v} ->
        key = stringify_key!(k)
        {utf16_sort_key!(key), key, v}
      end)
      |> Enum.sort_by(fn {sort_key, _key, _v} -> sort_key end)

    assert_unique_keys!(entries)

    pairs =
      entries
      |> Enum.map(fn {_sort_key, key, v} ->
        [canonical_string!(key), ?:, encoder.(v, encoder)]
      end)
      |> Enum.intersperse(?,)

    [?{, pairs, ?}]
  end

  # RFC 8785 section 3.2.2.2: escape only the quote, backslash and controls,
  # using the two-character forms where they exist and lowercase \u00xx
  # otherwise. Elixir's encoder writes uppercase hex, so it is not used here.
  defp canonical_string!(string) do
    if not String.valid?(string), do: raise(ArgumentError, "invalid UTF-8 in JSON string")
    [?", escape_canonical(string, string, 0, 0, []), ?"]
  end

  # Copies unescaped runs as sub-binaries of `orig` instead of byte by byte.
  defp escape_canonical(orig, <<>>, start, len, acc) do
    Enum.reverse([binary_part(orig, start, len) | acc])
  end

  defp escape_canonical(orig, <<c, rest::binary>>, start, len, acc)
       when c < 0x20 or c == ?" or c == ?\\ do
    acc = [canonical_escape(c), binary_part(orig, start, len) | acc]
    escape_canonical(orig, rest, start + len + 1, 0, acc)
  end

  defp escape_canonical(orig, <<_c, rest::binary>>, start, len, acc) do
    escape_canonical(orig, rest, start, len + 1, acc)
  end

  defp canonical_escape(?"), do: "\\\""
  defp canonical_escape(?\\), do: "\\\\"
  defp canonical_escape(?\b), do: "\\b"
  defp canonical_escape(?\f), do: "\\f"
  defp canonical_escape(?\n), do: "\\n"
  defp canonical_escape(?\r), do: "\\r"
  defp canonical_escape(?\t), do: "\\t"

  defp canonical_escape(c) do
    "\\u" <> (c |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(4, "0"))
  end

  defp stringify_key!(key) when is_binary(key), do: key
  defp stringify_key!(key) when is_atom(key), do: Atom.to_string(key)
  defp stringify_key!(key), do: to_string(key)

  defp utf16_sort_key!(key) do
    case :unicode.characters_to_binary(key, :utf8, {:utf16, :big}) do
      binary when is_binary(binary) -> binary
      _error -> raise ArgumentError, "invalid UTF-8 in JSON object key"
    end
  end

  defp assert_unique_keys!([{_, key, _}, {_, key, _} | _]) do
    raise ArgumentError, "duplicate JSON object key after key conversion: #{inspect(key)}"
  end

  defp assert_unique_keys!([_ | rest]), do: assert_unique_keys!(rest)
  defp assert_unique_keys!([]), do: :ok

  # --- In-memory JSON value boundary ---

  defp check_value(_value, _path, _depth, _max_depth, remaining, max_nodes)
       when remaining <= 0 do
    {:error, {:max_nodes_exceeded, max_nodes}}
  end

  defp check_value(value, path, _depth, _max_depth, remaining, _max_nodes)
       when is_integer(value) do
    if abs(value) > @max_abs_integer do
      {:error, {:integer_too_large, format_pointer(path)}}
    else
      {:ok, remaining - 1}
    end
  end

  defp check_value(value, _path, _depth, _max_depth, remaining, _max_nodes)
       when is_nil(value) or is_boolean(value) or is_float(value) do
    {:ok, remaining - 1}
  end

  defp check_value(value, path, _depth, _max_depth, remaining, _max_nodes)
       when is_binary(value) do
    if String.valid?(value) do
      {:ok, remaining - 1}
    else
      {:error, {:invalid_utf8, format_pointer(path)}}
    end
  end

  defp check_value(%_{}, path, _depth, _max_depth, _remaining, _max_nodes) do
    {:error, {:unsupported_type, format_pointer(path), :struct}}
  end

  defp check_value(map, path, depth, max_depth, remaining, max_nodes) when is_map(map) do
    if depth >= max_depth do
      {:error, {:max_depth_exceeded, format_pointer(path), max_depth}}
    else
      check_map_entries(Map.to_list(map), path, depth + 1, max_depth, remaining - 1, max_nodes)
    end
  end

  defp check_value(list, path, depth, max_depth, remaining, max_nodes) when is_list(list) do
    if depth >= max_depth do
      {:error, {:max_depth_exceeded, format_pointer(path), max_depth}}
    else
      check_list_items(list, 0, path, depth + 1, max_depth, remaining - 1, max_nodes)
    end
  end

  defp check_value(other, path, _depth, _max_depth, _remaining, _max_nodes) do
    {:error, {:unsupported_type, format_pointer(path), type_tag(other)}}
  end

  defp check_map_entries([], _path, _depth, _max_depth, remaining, _max_nodes),
    do: {:ok, remaining}

  defp check_map_entries([{key, val} | rest], path, depth, max_depth, remaining, max_nodes) do
    cond do
      not is_binary(key) ->
        {:error, {:invalid_key, format_pointer(path)}}

      not String.valid?(key) ->
        {:error, {:invalid_utf8, format_pointer(path)}}

      remaining <= 0 ->
        {:error, {:max_nodes_exceeded, max_nodes}}

      true ->
        case check_value(val, [key | path], depth, max_depth, remaining, max_nodes) do
          {:ok, next_remaining} ->
            check_map_entries(rest, path, depth, max_depth, next_remaining, max_nodes)

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  defp check_list_items([], _idx, _path, _depth, _max_depth, remaining, _max_nodes),
    do: {:ok, remaining}

  defp check_list_items([item | rest], idx, path, depth, max_depth, remaining, max_nodes) do
    if remaining <= 0 do
      {:error, {:max_nodes_exceeded, max_nodes}}
    else
      next_path = [Integer.to_string(idx) | path]

      case check_value(item, next_path, depth, max_depth, remaining, max_nodes) do
        {:ok, next_remaining} ->
          check_list_items(rest, idx + 1, path, depth, max_depth, next_remaining, max_nodes)

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp check_list_items(_tail, _idx, path, _depth, _max_depth, _remaining, _max_nodes) do
    {:error, {:improper_list, format_pointer(path)}}
  end

  defp format_pointer([]), do: ""

  defp format_pointer(rev_segments) do
    rev_segments
    |> Enum.reverse()
    |> Enum.map_join("", fn seg -> "/" <> escape_pointer(seg) end)
  end

  defp escape_pointer(seg) do
    seg
    |> String.replace("~", "~0")
    |> String.replace("/", "~1")
  end

  defp type_tag(v) when is_atom(v), do: :atom
  defp type_tag(v) when is_tuple(v), do: :tuple
  defp type_tag(v) when is_pid(v), do: :pid
  defp type_tag(v) when is_reference(v), do: :reference
  defp type_tag(v) when is_port(v), do: :port
  defp type_tag(v) when is_function(v), do: :function
  defp type_tag(v) when is_bitstring(v), do: :bitstring
end
