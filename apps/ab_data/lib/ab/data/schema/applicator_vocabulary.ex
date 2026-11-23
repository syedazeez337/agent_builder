defmodule AB.Data.Schema.ApplicatorVocabulary do
  @moduledoc false

  alias AB.Data.Schema.ValidationVocabulary
  alias JSV.Builder
  alias JSV.Helpers.RegexExt
  alias JSV.Vocabulary.V202012.Applicator
  alias JSV.Vocabulary.V202012.Validation

  use JSV.Vocabulary, priority: 200

  @impl true
  defdelegate init_validators(opts), to: Applicator

  @impl true
  def handle_keyword({"minContains", min_contains}, acc, builder, _raw_schema) do
    if validation_vocab_enabled?(builder) do
      take_integer(:minContains, min_contains, acc, builder)
    else
      :ignore
    end
  end

  def handle_keyword({"maxContains", max_contains}, acc, builder, _raw_schema) do
    if validation_vocab_enabled?(builder) do
      take_integer(:maxContains, max_contains, acc, builder)
    else
      :ignore
    end
  end

  def handle_keyword({"patternProperties", pattern_props}, acc, builder, _raw_schema)
      when is_map(pattern_props) do
    {built_subs, builder} =
      Enum.map_reduce(pattern_props, builder, fn {k, pschema}, builder ->
        re =
          k
          |> RegexExt.translate_ecma_regex()
          |> translate_ecma_dollar()
          |> Regex.compile("u")
          |> unwrap_ok()

        opts = [error_formatter: {Applicator, keyword: :patternProperties, pattern: k}]
        {subvds, builder} = Builder.build_sub!(pschema, [patternProperties: k], builder, opts)
        {{{k, re}, subvds}, builder}
      end)

    {[{:patternProperties, Map.new(built_subs)} | acc], builder}
  end

  def handle_keyword(pair, acc, builder, raw_schema) do
    Applicator.handle_keyword(pair, acc, builder, raw_schema)
  end

  @impl true
  defdelegate finalize_validators(acc), to: Applicator

  @impl true
  defdelegate validate(data, vds, vctx), to: Applicator

  @impl true
  defdelegate format_error(kind, args, data), to: Applicator

  defp validation_vocab_enabled?(builder) do
    Builder.vocabulary_enabled?(builder, ValidationVocabulary) or
      Builder.vocabulary_enabled?(builder, Validation)
  end

  # In ECMA-262 without the multiline flag, unescaped $ outside character
  # classes matches only at end-of-input, which corresponds to PCRE2 \z.
  defp translate_ecma_dollar(pattern) do
    do_translate_dollar(pattern, false, false, <<>>)
  end

  defp do_translate_dollar(<<?\\, c::utf8, rest::binary>>, in_class?, _class_start?, acc) do
    do_translate_dollar(rest, in_class?, false, <<acc::binary, ?\\, c::utf8>>)
  end

  defp do_translate_dollar(<<?[, rest::binary>>, false, _class_start?, acc) do
    do_translate_dollar(rest, true, true, <<acc::binary, ?[>>)
  end

  defp do_translate_dollar(<<?^, rest::binary>>, true, true, acc) do
    do_translate_dollar(rest, true, true, <<acc::binary, ?^>>)
  end

  defp do_translate_dollar(<<?], rest::binary>>, true, false, acc) do
    do_translate_dollar(rest, false, false, <<acc::binary, ?]>>)
  end

  defp do_translate_dollar(<<?$, rest::binary>>, false, _class_start?, acc) do
    do_translate_dollar(rest, false, false, <<acc::binary, "\\z">>)
  end

  defp do_translate_dollar(<<c::utf8, rest::binary>>, in_class?, _class_start?, acc) do
    do_translate_dollar(rest, in_class?, false, <<acc::binary, c::utf8>>)
  end

  defp do_translate_dollar(<<>>, _in_class?, _class_start?, acc), do: acc
end
