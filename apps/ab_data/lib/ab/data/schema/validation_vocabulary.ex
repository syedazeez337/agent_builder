defmodule AB.Data.Schema.ValidationVocabulary do
  @moduledoc false

  alias JSV.Builder
  alias JSV.Helpers.RegexExt
  alias JSV.Validator
  alias JSV.Vocabulary.V202012.Validation

  use JSV.Vocabulary, priority: 300

  @base_match_limit 10_000
  @match_limit_per_byte 50
  @max_match_limit 10_000_000

  @impl true
  defdelegate init_validators(opts), to: Validation

  @impl true
  def handle_keyword({"multipleOf", zero}, _acc, builder, _raw_schema)
      when zero in [0, 0.0, -0.0] do
    Builder.fail(builder, "multipleOf zero is not allowed", :multipleOf)
  end

  def handle_keyword({"multipleOf", n}, acc, builder, _raw_schema) when is_number(n) and n > 0 do
    {[{:ab_multiple_of, {n, parse_exact_decimal(n)}} | acc], builder}
  end

  def handle_keyword({"multipleOf", other}, _acc, builder, _raw_schema) do
    Builder.fail(builder, {:invalid_number, other}, :multipleOf)
  end

  def handle_keyword({"pattern", pattern}, acc, builder, _raw_schema) when is_binary(pattern) do
    translated = RegexExt.translate_ecma_regex(pattern)

    case :re.compile(translated, [:unicode, :dollar_endonly]) do
      {:ok, mp} ->
        {[{:ab_pattern, {mp, pattern}} | acc], builder}

      {:error, reason} ->
        Builder.fail(builder, {:invalid_pattern, reason}, :pattern)
    end
  end

  def handle_keyword({"pattern", other}, _acc, builder, _raw_schema) do
    Builder.fail(builder, {:invalid_pattern, other}, :pattern)
  end

  def handle_keyword({"type", t}, acc, builder, raw_schema) do
    {[{:type, parsed}], builder} =
      Validation.handle_keyword({"type", t}, [], builder, raw_schema)

    {[{:ab_type, parsed} | acc], builder}
  end

  def handle_keyword(pair, acc, builder, raw_schema) do
    Validation.handle_keyword(pair, acc, builder, raw_schema)
  end

  @impl true
  defdelegate finalize_validators(acc), to: Validation

  @impl true
  def validate(data, vds, vctx) do
    Validator.reduce(vds, data, vctx, &validate_keyword/3)
  end

  @impl true
  defdelegate format_error(kind, args, data), to: Validation

  defp validate_keyword({:ab_multiple_of, {raw_n, dec_n}}, data, vctx) when is_number(data) do
    if exact_multiple?(parse_exact_decimal(data), dec_n) do
      {:ok, data, vctx}
    else
      {:error, Validator.with_error(vctx, :multipleOf, data, multipleOf: raw_n)}
    end
  end

  defp validate_keyword({:ab_multiple_of, _spec}, data, vctx), do: {:ok, data, vctx}

  defp validate_keyword({:ab_pattern, {mp, source}}, data, vctx) when is_binary(data) do
    limit = min(@max_match_limit, @base_match_limit + @match_limit_per_byte * byte_size(data))

    opts = [
      {:match_limit, limit},
      {:match_limit_recursion, limit},
      {:capture, :none},
      :report_errors
    ]

    case :re.run(data, mp, opts) do
      :match ->
        {:ok, data, vctx}

      :nomatch ->
        {:error, Validator.with_error(vctx, :pattern, data, pattern: source)}

      {:error, reason} when reason in [:match_limit, :match_limit_recursion] ->
        Validator.throw_indeterminate(vctx, :indeterminate_pattern, data, [])

      {:error, _reason} ->
        {:error, Validator.with_error(vctx, :pattern, data, pattern: source)}
    end
  end

  defp validate_keyword({:ab_pattern, _spec}, data, vctx), do: {:ok, data, vctx}

  defp validate_keyword({:ab_type, ts}, data, vctx) when is_list(ts) do
    if Enum.any?(ts, &matches_type?(data, &1)) do
      {:ok, data, vctx}
    else
      {:error, Validator.with_error(vctx, :type, data, type: ts)}
    end
  end

  defp validate_keyword({:ab_type, t}, data, vctx) do
    if matches_type?(data, t) do
      {:ok, data, vctx}
    else
      {:error, Validator.with_error(vctx, :type, data, type: t)}
    end
  end

  defp validate_keyword({:uniqueItems, true}, data, vctx) when is_list(data) do
    data
    |> Enum.with_index()
    |> Enum.reduce({[], %{}}, fn {item, index}, {duplicate_indices, seen} ->
      key = canonical_unique_key(item)

      case Map.fetch(seen, key) do
        {:ok, seen_index} -> {[{index, seen_index} | duplicate_indices], seen}
        :error -> {duplicate_indices, Map.put(seen, key, index)}
      end
    end)
    |> case do
      {[], _seen} ->
        {:ok, data, vctx}

      {duplicates, _seen} ->
        {:error, Validator.with_error(vctx, :uniqueItems, data, duplicates: Map.new(duplicates))}
    end
  end

  defp validate_keyword({:uniqueItems, true}, data, vctx), do: {:ok, data, vctx}

  defp validate_keyword(other, data, vctx) do
    Validation.validate_keyword(other, data, vctx)
  end

  # Draft 2020-12 section 4.2.2 compares numbers by mathematical value (so 1
  # equals 1.0 and 0 equals -0.0), recursively inside arrays and objects, while
  # keeping JSON types distinct (1 != true, 0 != false, nil != false).
  defp canonical_unique_key(nil), do: :null
  defp canonical_unique_key(b) when is_boolean(b), do: {:bool, b}
  defp canonical_unique_key(s) when is_binary(s), do: {:str, s}
  defp canonical_unique_key(n) when is_integer(n), do: {:num, n}
  defp canonical_unique_key(f) when is_float(f) and f == 0.0, do: {:num, 0}

  defp canonical_unique_key(f) when is_float(f) do
    if trunc(f) == f, do: {:num, trunc(f)}, else: {:float, f}
  end

  defp canonical_unique_key(list) when is_list(list) do
    {:arr, Enum.map(list, &canonical_unique_key/1)}
  end

  defp canonical_unique_key(map) when is_map(map) do
    {:obj, map |> Enum.map(fn {k, v} -> {k, canonical_unique_key(v)} end) |> Enum.sort()}
  end

  defp canonical_unique_key(other), do: {:other, other}

  defp matches_type?(data, :array), do: is_list(data)
  defp matches_type?(data, :object), do: is_map(data) and not is_struct(data)
  defp matches_type?(nil, :null), do: true
  defp matches_type?(_data, :null), do: false
  defp matches_type?(data, :boolean), do: is_boolean(data)
  defp matches_type?(data, :string), do: is_binary(data)
  defp matches_type?(data, :integer) when is_integer(data), do: true
  defp matches_type?(data, :integer) when is_float(data), do: trunc(data) == data
  defp matches_type?(_data, :integer), do: false
  defp matches_type?(data, :number), do: is_number(data)

  # Exact rational/decimal multipleOf check in O(log n) without big exponent
  # allocation: m1 * 10^e1 is divisible by m2 * 10^e2 iff the non-{2,5} part of
  # m2 divides m1 and m1's 2-adic and 5-adic valuations plus (e1 - e2) cover m2's.
  defp exact_multiple?({0, _e1}, _dec_n), do: true

  defp exact_multiple?({m1, e1}, {m2, e2}) do
    {a, b, r} = factor_2_5(m2)
    {c, d, _s} = factor_2_5(m1)
    shift = e1 - e2
    rem(m1, r) == 0 and c + shift >= a and d + shift >= b
  end

  defp factor_2_5(n) do
    {twos, n} = strip_factor(n, 2, 0)
    {fives, rem_n} = strip_factor(n, 5, 0)
    {twos, fives, rem_n}
  end

  defp strip_factor(n, p, count) when rem(n, p) == 0 do
    strip_factor(div(n, p), p, count + 1)
  end

  defp strip_factor(n, _p, count), do: {count, n}

  defp parse_exact_decimal(0), do: {0, 0}
  defp parse_exact_decimal(n) when is_integer(n), do: {abs(n), 0}
  defp parse_exact_decimal(f) when is_float(f) and f == 0.0, do: {0, 0}

  defp parse_exact_decimal(f) when is_float(f) do
    raw = :erlang.float_to_binary(abs(f), [:short])

    {mantissa, exp} =
      case String.split(raw, "e", parts: 2) do
        [m] -> {m, 0}
        [m, e] -> {m, String.to_integer(e)}
      end

    {digits, frac_len} =
      case String.split(mantissa, ".", parts: 2) do
        [i] -> {i, 0}
        [i, frac] -> {i <> frac, byte_size(frac)}
      end

    {String.to_integer(digits), exp - frac_len}
  end
end
