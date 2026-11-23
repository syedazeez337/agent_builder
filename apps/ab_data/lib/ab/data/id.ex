defmodule AB.Data.ID do
  @moduledoc """
  Monotonic, time-sortable UUIDv7 identifiers (RFC 9562).

  Identifiers encode a 48-bit Unix millisecond timestamp, version `7`, a 12-bit
  monotonic counter, RFC 9562 variant `10`, and 62 cryptographic random bits.

  Monotonic state is stored in a lock-free 64-bit unsigned `:atomics` cell
  packing `(timestamp_ms <<< 12) ||| counter` (60 bits). Within the same
  millisecond, or if the wall clock steps backward, the counter increments; if
  the 12-bit counter saturates, the encoded timestamp advances by 1 ms so IDs
  stay strictly increasing within a generator.

  ## Ordering guarantees

    * Allocation order inside one generator is strictly monotonic, but concurrent
      callers can observe return values in a different order than allocation.
    * Plain lexicographic string sorting matches chronological order for
      unprefixed IDs or IDs sharing the same prefix. Comparing IDs with mixed
      prefixes requires `compare/2`.
    * Passing `:timestamp_ms` requires an isolated `:generator` from
      `new_generator/0` so callers cannot advance the shared default generator.

  Optional lowercase prefixes (such as `"run"`, `"evt"`, `"iss"`, `"tool"`) can
  be attached with `"_"` (for example `"run_019354a0-7c12-7001-8f4e-2b1c9d0e4f5a"`).
  """

  import Bitwise

  @default_generator_key {__MODULE__, :default_generator}
  @max_timestamp_ms 0xFFFF_FFFF_FFFF
  @max_seq 0xFFF

  @typedoc "A canonical UUIDv7 string, optionally prefixed with `\"<prefix>_\"`."
  @type t :: String.t()

  @typedoc "An isolated monotonic generator handle."
  @opaque generator :: {:ab_id_generator, :atomics.atomics_ref()}

  @typedoc "Options for `new/1` and `new!/1`."
  @type option ::
          {:prefix, String.t() | nil}
          | {:timestamp_ms, non_neg_integer()}
          | {:generator, generator()}

  @typedoc "Parsed components of a UUIDv7 identifier."
  @type parsed :: %{
          prefix: String.t() | nil,
          uuid: String.t(),
          raw: <<_::128>>,
          version: 7,
          variant: :rfc9562,
          timestamp_ms: non_neg_integer(),
          counter: 0..4095,
          rand: non_neg_integer()
        }

  @typedoc "Reasons ID generation can fail."
  @type generate_error ::
          :invalid_prefix
          | :invalid_timestamp
          | :invalid_generator
          | :timestamp_requires_generator
          | :timestamp_overflow

  # Called only from AB.Data.Application.start/2, which the application
  # controller serializes, so the check-then-put cannot race. Keeping an
  # existing generator across application restarts preserves monotonicity.
  @doc false
  @spec init_default_generator() :: :ok
  def init_default_generator do
    if :persistent_term.get(@default_generator_key, nil) == nil do
      :persistent_term.put(@default_generator_key, new_generator())
    end

    :ok
  end

  @doc "Creates an isolated monotonic generator, useful for deterministic tests."
  @spec new_generator() :: generator()
  def new_generator do
    {:ab_id_generator, :atomics.new(1, signed: false)}
  end

  @doc """
  Generates a new monotonic UUIDv7 string.

  Accepts either a prefix string (such as `"run"`) or a keyword list of options:

    * `:prefix` - optional lowercase ASCII prefix matching `[a-z][a-z0-9]{0,15}`
    * `:timestamp_ms` - explicit Unix epoch timestamp in milliseconds (requires
      `:generator` so the shared default generator cannot be advanced)
    * `:generator` - isolated generator from `new_generator/0`
  """
  @spec new() :: {:ok, t()} | {:error, generate_error()}
  def new do
    new([])
  end

  @spec new(String.t() | [option()]) :: {:ok, t()} | {:error, generate_error()}
  def new(prefix) when is_binary(prefix) do
    new(prefix: prefix)
  end

  def new(opts) when is_list(opts) do
    prefix = Keyword.get(opts, :prefix)
    has_ts? = Keyword.has_key?(opts, :timestamp_ms)
    gen_opt = Keyword.fetch(opts, :generator)

    with :ok <- validate_prefix_opt(prefix),
         :ok <- validate_ts_generator_policy(has_ts?, gen_opt),
         timestamp_ms = Keyword.get(opts, :timestamp_ms, System.system_time(:millisecond)),
         :ok <- validate_timestamp(timestamp_ms),
         {:ok, ref} <- resolve_generator(gen_opt),
         {:ok, ts, seq} <- next_ts_seq(ref, timestamp_ms) do
      {:ok, build_id(prefix, ts, seq)}
    end
  end

  @doc "Generates a new monotonic UUIDv7 string or raises `ArgumentError` on invalid options."
  @spec new!() :: t()
  def new! do
    new!([])
  end

  @spec new!(String.t() | [option()]) :: t()
  def new!(prefix_or_opts) do
    case new(prefix_or_opts) do
      {:ok, id} -> id
      {:error, reason} -> raise ArgumentError, "could not generate ID: #{inspect(reason)}"
    end
  end

  @doc """
  Parses and validates a canonical lowercase UUIDv7 identifier (with or without prefix).
  """
  @spec parse(term()) :: {:ok, parsed()} | {:error, :invalid_id}
  def parse(id) when is_binary(id) do
    case String.split(id, "_", parts: 2) do
      [uuid] ->
        parse_uuid(nil, uuid)

      [prefix, uuid] ->
        if valid_prefix?(prefix) do
          parse_uuid(prefix, uuid)
        else
          {:error, :invalid_id}
        end
    end
  end

  def parse(_other), do: {:error, :invalid_id}

  @doc "Extracts the Unix millisecond timestamp encoded in a valid UUIDv7 identifier."
  @spec timestamp_ms(term()) :: {:ok, non_neg_integer()} | {:error, :invalid_id}
  def timestamp_ms(id) do
    case parse(id) do
      {:ok, %{timestamp_ms: ts}} -> {:ok, ts}
      {:error, :invalid_id} -> {:error, :invalid_id}
    end
  end

  @doc "Returns `true` when `id` is a valid canonical UUIDv7 string."
  @spec valid?(term()) :: boolean()
  def valid?(id) do
    match?({:ok, _parsed}, parse(id))
  end

  @doc "Returns `true` when `id` is a valid canonical UUIDv7 string with `expected_prefix`."
  @spec valid?(term(), String.t() | nil) :: boolean()
  def valid?(id, expected_prefix) do
    case parse(id) do
      {:ok, %{prefix: ^expected_prefix}} -> true
      _other -> false
    end
  end

  @doc """
  Compares two UUIDv7 identifiers by their underlying 128-bit timestamp/counter/random bytes.
  """
  @spec compare(term(), term()) :: {:ok, :lt | :eq | :gt} | {:error, :invalid_id}
  def compare(id_a, id_b) do
    with {:ok, %{raw: raw_a}} <- parse(id_a),
         {:ok, %{raw: raw_b}} <- parse(id_b) do
      cond do
        raw_a < raw_b -> {:ok, :lt}
        raw_a > raw_b -> {:ok, :gt}
        true -> {:ok, :eq}
      end
    end
  end

  # Raises ArgumentError when :ab_data is not started: a programmer error.
  defp default_generator, do: :persistent_term.get(@default_generator_key)

  defp validate_ts_generator_policy(true, :error), do: {:error, :timestamp_requires_generator}
  defp validate_ts_generator_policy(_has_ts?, _gen_opt), do: :ok

  defp resolve_generator(:error), do: unwrap_generator(default_generator())
  defp resolve_generator({:ok, generator}), do: unwrap_generator(generator)

  defp validate_prefix_opt(nil), do: :ok

  defp validate_prefix_opt(prefix) when is_binary(prefix) do
    if valid_prefix?(prefix), do: :ok, else: {:error, :invalid_prefix}
  end

  defp validate_prefix_opt(_other), do: {:error, :invalid_prefix}

  defp valid_prefix?(<<first, rest::binary>>) when first in ?a..?z and byte_size(rest) <= 15 do
    prefix_tail?(rest)
  end

  defp valid_prefix?(_other), do: false

  defp prefix_tail?(<<c, rest::binary>>) when c in ?a..?z or c in ?0..?9 do
    prefix_tail?(rest)
  end

  defp prefix_tail?(<<>>), do: true
  defp prefix_tail?(_other), do: false

  defp validate_timestamp(ts) when is_integer(ts) and ts >= 0 and ts <= @max_timestamp_ms do
    :ok
  end

  defp validate_timestamp(_other), do: {:error, :invalid_timestamp}

  defp unwrap_generator({:ab_id_generator, ref}), do: {:ok, ref}
  defp unwrap_generator(_other), do: {:error, :invalid_generator}

  defp next_ts_seq(ref, now_ms) do
    prev = :atomics.get(ref, 1)
    cas_loop(ref, prev, now_ms)
  end

  defp cas_loop(ref, prev, now_ms) do
    last_ts = prev >>> 12
    last_seq = prev &&& @max_seq

    next =
      cond do
        now_ms > last_ts ->
          # Start the counter in the lower half (0..2047) per RFC 9562 section 6.2
          # so at least 2048 same-millisecond increments fit before advancing ts.
          <<_::5, init_seq::unsigned-big-11>> = :crypto.strong_rand_bytes(2)
          {:ok, now_ms, init_seq}

        last_seq < @max_seq ->
          {:ok, last_ts, last_seq + 1}

        last_ts < @max_timestamp_ms ->
          {:ok, last_ts + 1, 0}

        true ->
          {:error, :timestamp_overflow}
      end

    case next do
      {:ok, ts, seq} ->
        desired = ts <<< 12 ||| seq

        case :atomics.compare_exchange(ref, 1, prev, desired) do
          :ok -> {:ok, ts, seq}
          actual -> cas_loop(ref, actual, now_ms)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp build_id(prefix, ts, seq) do
    <<_::2, rand_b::unsigned-big-62>> = :crypto.strong_rand_bytes(8)

    raw =
      <<ts::unsigned-big-48, 7::unsigned-big-4, seq::unsigned-big-12, 2::unsigned-big-2,
        rand_b::unsigned-big-62>>

    uuid = format_raw(raw)
    if prefix, do: prefix <> "_" <> uuid, else: uuid
  end

  defp format_raw(raw) do
    <<a::binary-size(4), b::binary-size(2), c::binary-size(2), d::binary-size(2),
      e::binary-size(6)>> = raw

    Base.encode16(a, case: :lower) <>
      "-" <>
      Base.encode16(b, case: :lower) <>
      "-" <>
      Base.encode16(c, case: :lower) <>
      "-" <>
      Base.encode16(d, case: :lower) <>
      "-" <>
      Base.encode16(e, case: :lower)
  end

  defp parse_uuid(prefix, uuid) when byte_size(uuid) == 36 do
    case uuid do
      <<p1::binary-size(8), "-", p2::binary-size(4), "-", p3::binary-size(4), "-",
        p4::binary-size(4), "-", p5::binary-size(12)>> ->
        hex = p1 <> p2 <> p3 <> p4 <> p5

        if lower_hex?(hex) do
          decode_uuid_bytes(prefix, uuid, hex)
        else
          {:error, :invalid_id}
        end

      _other ->
        {:error, :invalid_id}
    end
  end

  defp parse_uuid(_prefix, _uuid), do: {:error, :invalid_id}

  defp decode_uuid_bytes(prefix, uuid, hex) do
    case Base.decode16(hex, case: :lower) do
      {:ok,
       <<ts::unsigned-big-48, 7::unsigned-big-4, seq::unsigned-big-12, 2::unsigned-big-2,
         rand_b::unsigned-big-62>> = raw} ->
        {:ok,
         %{
           prefix: prefix,
           uuid: uuid,
           raw: raw,
           version: 7,
           variant: :rfc9562,
           timestamp_ms: ts,
           counter: seq,
           rand: rand_b
         }}

      _other ->
        {:error, :invalid_id}
    end
  end

  defp lower_hex?(<<c, rest::binary>>) when c in ?0..?9 or c in ?a..?f, do: lower_hex?(rest)
  defp lower_hex?(<<>>), do: true
  defp lower_hex?(_other), do: false
end
