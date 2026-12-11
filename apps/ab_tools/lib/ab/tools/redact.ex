defmodule AB.Tools.Redact do
  @moduledoc """
  Secret redaction for tool inputs, tool outputs, journal records, telemetry,
  and logs.

  Redacts:

    * Every credential value carried by an `AB.Tools.Context` (or explicit list
      of secret strings).
    * Common token and key patterns (GitHub tokens, `sk-...` / `sk-ant-...` API
      keys, AWS access keys, `Bearer` / `Basic` authorization headers, and PEM
      private key blocks).
    * Values under sensitive map keys (such as `"token"`, `"secret"`,
      `"password"`, `"api_key"`, `"authorization"`, `"private_key"`).

  `journal_safe/3` additionally converts terms into bounded, JSON-valid maps
  guaranteed to fit within `AB.Journal`'s payload limits.
  """

  alias AB.Tools.Context

  @replacement "[REDACTED]"
  @truncated "[TRUNCATED]"

  @default_max_bytes 2_048
  @default_max_depth 10
  @default_max_nodes 128

  @sensitive_key_patterns [
    "password",
    "passwd",
    "secret",
    "token",
    "api_key",
    "apikey",
    "access_key",
    "private_key",
    "authorization",
    "credential",
    "cookie"
  ]

  @combined_token_regex ~r/(?:-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----|\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}\b|\bgithub_pat_[A-Za-z0-9_]{20,}\b|\bsk-ant-[A-Za-z0-9_-]{20,}\b|\bsk-[A-Za-z0-9_-]{20,}\b|\bAKIA[0-9A-Z]{16}\b|(?i:\b(?:Bearer|Basic)\s+[A-Za-z0-9._~+\/=-]{8,}))/

  @typedoc "Source of literal secrets to redact."
  @type secret_source :: Context.t() | [String.t()]

  @doc "Returns the redaction placeholder string."
  @spec replacement() :: String.t()
  def replacement, do: @replacement

  @doc """
  Recursively redacts secrets from `term` using `secrets_or_context` and
  built-in token patterns.
  """
  @spec redact(term(), secret_source()) :: term()
  def redact(term, secrets_or_context \\ []) do
    secrets = normalize_secrets(secrets_or_context)
    redact_term(term, secrets)
  end

  @doc "Redacts known secret values and token patterns from a UTF-8 string."
  @spec redact_string(String.t(), secret_source()) :: String.t()
  def redact_string(text, secrets_or_context \\ []) when is_binary(text) do
    secrets = normalize_secrets(secrets_or_context)
    do_redact_string(text, secrets)
  end

  @doc """
  Redacts secrets and converts `term` into a bounded, JSON-compatible value
  safe to store in `AB.Journal` (`EffectIntent.arguments` or
  `EffectOutcome.details`).
  """
  @spec journal_safe(term(), secret_source(), keyword()) :: term()
  def journal_safe(term, secrets_or_context \\ [], opts \\ []) when is_list(opts) do
    max_bytes = Keyword.get(opts, :max_bytes, @default_max_bytes)
    max_depth = Keyword.get(opts, :max_depth, @default_max_depth)
    max_nodes = Keyword.get(opts, :max_nodes, @default_max_nodes)
    secrets = normalize_secrets(secrets_or_context)

    {bounded, _bytes, _nodes} = bound_and_redact(term, secrets, max_bytes, max_depth, max_nodes)
    bounded
  end

  defp normalize_secrets(%Context{} = context) do
    context
    |> Context.credential_values()
    |> sort_secrets()
  end

  defp normalize_secrets(list) when is_list(list) do
    list
    |> Enum.filter(&(is_binary(&1) and byte_size(&1) > 0))
    |> sort_secrets()
  end

  defp normalize_secrets(_other), do: []

  defp sort_secrets(secrets) do
    secrets
    |> Enum.uniq()
    |> Enum.sort_by(&byte_size/1, :desc)
  end

  defp redact_term(value, secrets) when is_binary(value) do
    do_redact_string(value, secrets)
  end

  defp redact_term(value, secrets) when is_map(value) and not is_struct(value) do
    Map.new(value, fn {k, v} ->
      clean_key = redact_term(k, secrets)

      clean_val =
        if sensitive_key?(k) do
          @replacement
        else
          redact_term(v, secrets)
        end

      {clean_key, clean_val}
    end)
  end

  defp redact_term(value, secrets) when is_list(value) do
    redact_list(value, secrets)
  end

  defp redact_term(value, secrets) when is_tuple(value) do
    value
    |> Tuple.to_list()
    |> Enum.map(&redact_term(&1, secrets))
    |> List.to_tuple()
  end

  defp redact_term(%_{} = struct, secrets) do
    struct
    |> Map.from_struct()
    |> redact_term(secrets)
  end

  defp redact_term(value, _secrets), do: value

  defp redact_list([], _secrets), do: []

  defp redact_list([head | tail], secrets) do
    [redact_term(head, secrets) | redact_list(tail, secrets)]
  end

  defp redact_list(improper_tail, secrets), do: redact_term(improper_tail, secrets)

  defp do_redact_string(text, secrets) do
    if String.valid?(text) do
      text
      |> replace_literal_secrets(secrets)
      |> replace_token_patterns()
    else
      @replacement
    end
  end

  defp replace_literal_secrets(text, []), do: text

  defp replace_literal_secrets(text, secrets) do
    Enum.reduce(secrets, text, fn secret, acc ->
      String.replace(acc, secret, @replacement)
    end)
  end

  @token_prefix_key {__MODULE__, :token_prefix_pattern}

  defp replace_token_patterns(text) do
    if byte_size(text) < 12 or :binary.match(text, token_prefix_pattern()) == :nomatch do
      text
    else
      Regex.replace(@combined_token_regex, text, @replacement)
    end
  end

  defp token_prefix_pattern do
    case :persistent_term.get(@token_prefix_key, nil) do
      nil ->
        compiled =
          :binary.compile_pattern([
            "-----BEGIN ",
            "ghp_",
            "gho_",
            "ghu_",
            "ghs_",
            "ghr_",
            "github_pat_",
            "sk-",
            "AKIA",
            "Bearer",
            "bearer",
            "BEARER",
            "Basic",
            "basic",
            "BASIC"
          ])

        :persistent_term.put(@token_prefix_key, compiled)
        compiled

      compiled ->
        compiled
    end
  end

  defp sensitive_key?(key) when is_binary(key) do
    down = String.downcase(key)
    Enum.any?(@sensitive_key_patterns, &String.contains?(down, &1))
  end

  defp sensitive_key?(key) when is_atom(key), do: key |> Atom.to_string() |> sensitive_key?()
  defp sensitive_key?(_other), do: false

  defp bound_and_redact(_value, _secrets, bytes, depth, nodes)
       when bytes <= 0 or depth < 0 or nodes <= 0 do
    {@truncated, 0, 0}
  end

  defp bound_and_redact(value, secrets, bytes, _depth, nodes) when is_binary(value) do
    if String.valid?(value) do
      limit = min(bytes, 512)
      redacted = redact_bounded_string(value, secrets, limit)
      bounded = truncate_utf8(redacted, limit)
      {bounded, max(bytes - byte_size(bounded) - 1, 0), nodes - 1}
    else
      {@replacement, max(bytes - byte_size(@replacement) - 1, 0), nodes - 1}
    end
  end

  @max_journal_int 9_223_372_036_854_775_807

  defp bound_and_redact(value, _secrets, bytes, _depth, nodes)
       when (is_integer(value) and value >= -@max_journal_int and value <= @max_journal_int) or
              is_float(value) or is_boolean(value) or is_nil(value) do
    {value, max(bytes - 1, 0), nodes - 1}
  end

  defp bound_and_redact(value, secrets, bytes, _depth, nodes) when is_atom(value) do
    str = value |> Atom.to_string() |> do_redact_string(secrets)
    bounded = truncate_utf8(str, min(bytes, 128))
    {bounded, max(bytes - byte_size(bounded) - 1, 0), nodes - 1}
  end

  @max_list_items 32

  defp bound_and_redact(value, secrets, bytes, depth, nodes) when is_list(value) do
    if depth == 0 do
      {@truncated, 0, nodes - 1}
    else
      bound_list(value, secrets, bytes - 1, depth - 1, nodes - 1, @max_list_items, [])
    end
  end

  defp bound_and_redact(%_{} = struct, secrets, bytes, depth, nodes) do
    struct
    |> Map.from_struct()
    |> bound_and_redact(secrets, bytes, depth, nodes)
  end

  defp bound_and_redact(value, secrets, bytes, depth, nodes)
       when is_map(value) and not is_struct(value) do
    if depth == 0 do
      {@truncated, 0, nodes - 1}
    else
      # Restrict journal map keys to valid UTF-8 JSON strings; drop unsupported
      # keys without inspecting them so secrets inside tuple/struct keys never
      # reach the journal.
      entries =
        value
        |> Enum.flat_map(fn
          {k, v} when is_binary(k) ->
            if String.valid?(k) do
              clean_k = k |> redact_bounded_string(secrets, 128) |> truncate_utf8(128)

              if sensitive_key?(k) do
                [{clean_k, {:redacted, @replacement}}]
              else
                [{clean_k, {:raw, v}}]
              end
            else
              []
            end

          _other ->
            []
        end)
        |> Enum.sort_by(fn {k, tagged} ->
          priority = if match?({:redacted, _}, tagged), do: 0, else: 1
          {priority, k}
        end)

      {pairs, rem_bytes, rem_nodes} =
        Enum.reduce_while(entries, {[], bytes - 1, nodes - 1}, fn {k, tagged}, {acc, b, n} ->
          key_cost = byte_size(k) + 1

          cond do
            match?({:redacted, _}, tagged) and b >= key_cost + byte_size(@replacement) and n > 0 ->
              next_b = b - key_cost - byte_size(@replacement) - 1
              {:cont, {[{k, @replacement} | acc], max(next_b, 0), n - 1}}

            b <= key_cost or n <= 0 ->
              {:halt, {[{"_truncated", true} | acc], 0, 0}}

            true ->
              {:raw, v} = tagged
              {bounded_val, nb, nn} = bound_and_redact(v, secrets, b - key_cost, depth - 1, n)
              {:cont, {[{k, bounded_val} | acc], nb, nn}}
          end
        end)

      {Map.new(pairs), rem_bytes, rem_nodes}
    end
  end

  defp bound_and_redact(value, secrets, bytes, _depth, nodes) do
    rendered = value |> redact_term(secrets) |> inspect(limit: 20, printable_limit: 256)
    bounded = truncate_utf8(rendered, min(bytes, 256))
    {bounded, max(bytes - byte_size(bounded) - 1, 0), nodes - 1}
  end

  defp bound_list([], _secrets, bytes, _depth, nodes, _left, acc) do
    {Enum.reverse(acc), bytes, nodes}
  end

  defp bound_list(_rest, _secrets, bytes, _depth, nodes, left, acc)
       when bytes <= 0 or nodes <= 0 or left <= 0 do
    next_b = max(bytes - byte_size(@truncated) - 1, 0)
    {Enum.reverse([@truncated | acc]), next_b, max(nodes - 1, 0)}
  end

  defp bound_list([head | tail], secrets, bytes, depth, nodes, left, acc) do
    {bounded_item, nb, nn} = bound_and_redact(head, secrets, bytes, depth, nodes)
    bound_list(tail, secrets, nb, depth, nn, left - 1, [bounded_item | acc])
  end

  defp bound_list(improper_tail, secrets, bytes, depth, nodes, _left, acc) do
    {bounded_tail, nb, nn} = bound_and_redact(improper_tail, secrets, bytes, depth, nodes)
    {Enum.reverse([bounded_tail | acc]), nb, nn}
  end

  # Bound huge strings with a lookahead margin before running regex redaction so
  # 1 MiB tool outputs do not get scanned in full when only 512 bytes are kept.
  # If a PEM header appears near the prefix, redact the full string so the
  # matching END block is replaced cleanly.
  defp redact_bounded_string(text, secrets, limit) do
    max_secret =
      case secrets do
        [longest | _] -> byte_size(longest)
        [] -> 0
      end

    window = limit + max(max_secret, 256)

    if byte_size(text) <= window do
      do_redact_string(text, secrets)
    else
      prefix = take_utf8_prefix(text, window)

      if :binary.match(prefix, "BEGIN ") != :nomatch do
        do_redact_string(text, secrets)
      else
        do_redact_string(prefix, secrets)
      end
    end
  end

  defp take_utf8_prefix(text, limit) when byte_size(text) <= limit, do: text

  defp take_utf8_prefix(text, limit) do
    slice = binary_part(text, 0, limit)

    if String.valid?(slice) do
      slice
    else
      trim_partial_utf8(slice, limit - 1)
    end
  end

  defp trim_partial_utf8(_slice, len) when len <= 0, do: ""

  defp trim_partial_utf8(slice, len) do
    candidate = binary_part(slice, 0, len)
    if String.valid?(candidate), do: candidate, else: trim_partial_utf8(slice, len - 1)
  end

  defp truncate_utf8(text, limit) when byte_size(text) <= limit, do: text

  defp truncate_utf8(_text, limit) when limit <= byte_size(@truncated) do
    String.slice(@truncated, 0, max(limit, 0))
  end

  defp truncate_utf8(text, limit) do
    budget = limit - byte_size(@truncated)
    take_utf8_bytes(text, budget, []) <> @truncated
  end

  defp take_utf8_bytes(<<cp::utf8, rest::binary>>, budget, acc) do
    char = <<cp::utf8>>
    size = byte_size(char)

    if size <= budget do
      take_utf8_bytes(rest, budget - size, [char | acc])
    else
      acc |> Enum.reverse() |> IO.iodata_to_binary()
    end
  end

  defp take_utf8_bytes(_rest, _budget, acc) do
    acc |> Enum.reverse() |> IO.iodata_to_binary()
  end
end
