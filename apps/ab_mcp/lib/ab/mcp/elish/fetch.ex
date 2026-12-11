defmodule AB.MCP.Elish.Fetch do
  @moduledoc """
  Pure-Elixir HTTP/HTTPS web distiller for `elish`'s `fetch` builtin.

  Reuses `AB.HTTPC` (Finch/Mint pools, strict OS TLS verification, per-host
  limits, and circuit breakers) and caches distilled documents in the supervised
  ETS table owned by `AB.MCP.Elish.SessionManager` so repeated `--find`,
  `--section`, and `--lines` queries resolve in sub-millisecond time.
  """

  alias AB.Tools.Native.Digest

  @cache_table :ab_mcp_elish_fetch_cache
  @cache_ttl_ms 300_000
  @cache_max_entries 64
  @default_max_bytes 8_800
  @default_timeout_ms 15_000

  @doc """
  Executes a `fetch` builtin invocation from parsed CLI `args`.

  Supported flags:
    * `--find PATTERN` - return line-numbered matches from the distilled doc
    * `--section HEADING` - extract the Markdown section matching `HEADING`
    * `--lines START-END` - slice lines `START` through `END` (1-indexed)
    * `--max-bytes N` - byte cap (default `8_800`)
    * `--no-cache` - bypass ETS cache
  """
  @spec run([String.t()], keyword()) :: {:ok, String.t()} | {:error, term()}
  def run(args, opts \\ []) when is_list(args) and is_list(opts) do
    with {:ok, spec} <- parse_args(args),
         {:ok, markdown} <- fetch_or_cache(spec.url, spec.no_cache?, opts) do
      rendered =
        markdown
        |> apply_section(spec.section)
        |> apply_find(spec.find)
        |> apply_lines(spec.lines)
        |> apply_budget(spec.max_bytes, spec.url)

      {:ok, rendered}
    end
  end

  @doc "Distills raw HTML into compact line-oriented Markdown text."
  @spec distill_html(String.t()) :: String.t()
  def distill_html(html) when is_binary(html) do
    html
    |> strip_blocks()
    |> convert_structure()
    |> strip_tags()
    |> decode_entities()
    |> normalize_whitespace()
  end

  defp parse_args(args) do
    do_parse(args, %{
      url: nil,
      find: nil,
      section: nil,
      lines: nil,
      max_bytes: @default_max_bytes,
      no_cache?: false
    })
  end

  defp do_parse([], %{url: nil}), do: {:error, :missing_url}
  defp do_parse([], s), do: {:ok, s}
  defp do_parse(["--find", pat | rest], s), do: do_parse(rest, %{s | find: pat})
  defp do_parse(["--section", sec | rest], s), do: do_parse(rest, %{s | section: sec})
  defp do_parse(["--no-cache" | rest], s), do: do_parse(rest, %{s | no_cache?: true})

  defp do_parse(["--lines", range | rest], s) do
    case Regex.run(~r/\A(\d+)-(\d+)\z/, range) do
      [_, a, b] -> do_parse(rest, %{s | lines: {String.to_integer(a), String.to_integer(b)}})
      _ -> {:error, {:invalid_lines_range, range}}
    end
  end

  defp do_parse(["--max-bytes", n | rest], s) do
    case Integer.parse(n) do
      {v, ""} when v > 0 -> do_parse(rest, %{s | max_bytes: v})
      _ -> {:error, {:invalid_max_bytes, n}}
    end
  end

  defp do_parse(["http://" <> _ = url | rest], s), do: do_parse(rest, %{s | url: url})
  defp do_parse(["https://" <> _ = url | rest], s), do: do_parse(rest, %{s | url: url})
  defp do_parse([other | _], _s), do: {:error, {:unsupported_fetch_arg, other}}

  defp fetch_or_cache(url, no_cache?, opts) do
    now = System.monotonic_time(:millisecond)

    cached =
      if not no_cache? and :ets.whereis(@cache_table) != :undefined do
        case :ets.lookup(@cache_table, url) do
          [{^url, doc, expires_at}] when expires_at > now -> {:ok, doc}
          _ -> :miss
        end
      else
        :miss
      end

    case cached do
      {:ok, doc} ->
        {:ok, doc}

      :miss ->
        httpc = Keyword.get(opts, :httpc, AB.HTTPC)
        timeout_ms = Keyword.get(opts, :http_timeout_ms, @default_timeout_ms)

        case httpc.request([method: :get, url: url, request_timeout: timeout_ms], []) do
          {:ok, %{status: status, body: body, headers: headers}} when status in 200..299 ->
            body_bin = if is_binary(body), do: body, else: inspect(body)

            doc =
              if html_response?(headers, body_bin) do
                distill_html(body_bin)
              else
                body_bin
              end

            put_cache(url, doc, now + @cache_ttl_ms)
            {:ok, doc}

          {:ok, %{status: status}} ->
            {:error, {:http_status, status}}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  defp put_cache(url, doc, expires_at) do
    if :ets.whereis(@cache_table) != :undefined do
      if :ets.info(@cache_table, :size) >= @cache_max_entries do
        :ets.delete_all_objects(@cache_table)
      end

      :ets.insert(@cache_table, {url, doc, expires_at})
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  defp html_response?(headers, body) do
    ct =
      Enum.find_value(headers || [], "", fn
        {k, v} when is_binary(k) and is_binary(v) ->
          if String.downcase(k) == "content-type", do: String.downcase(v)

        _ ->
          nil
      end)

    String.contains?(ct, "html") or
      String.contains?(binary_part(body, 0, min(byte_size(body), 512)), [
        "<!DOCTYPE html",
        "<html",
        "<HTML"
      ])
  end

  defp strip_blocks(html) do
    html
    |> then(&Regex.replace(~r/<!--.*?-->/s, &1, ""))
    |> then(
      &Regex.replace(~r/<(script|style|nav|footer|svg|noscript)\b[^>]*>.*?<\/\1>/is, &1, "\n")
    )
  end

  defp convert_structure(html) do
    html
    |> then(
      &Regex.replace(~r/<h([1-6])\b[^>]*>(.*?)<\/h\1>/is, &1, fn _, lvl, inner ->
        "\n" <> String.duplicate("#", String.to_integer(lvl)) <> " " <> String.trim(inner) <> "\n"
      end)
    )
    |> then(&Regex.replace(~r/<li\b[^>]*>/is, &1, "\n- "))
    |> then(&Regex.replace(~r/<\/(p|div|section|article|tr|pre|blockquote|li|br)>/is, &1, "\n"))
    |> then(&Regex.replace(~r/<br\s*\/?>/is, &1, "\n"))
  end

  defp strip_tags(html), do: Regex.replace(~r/<[^>]+>/s, html, "")

  defp decode_entities(text) do
    text
    |> String.replace("&nbsp;", " ")
    |> String.replace("&lt;", "<")
    |> String.replace("&gt;", ">")
    |> String.replace("&amp;", "&")
    |> String.replace("&quot;", "\"")
    |> String.replace("&#39;", "'")
    |> String.replace("&#x27;", "'")
  end

  defp normalize_whitespace(text) do
    text
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n")
  end

  defp apply_section(doc, nil), do: doc

  defp apply_section(doc, target) do
    needle = String.downcase(target)
    lines = String.split(doc, "\n")

    {_state, acc} =
      Enum.reduce(lines, {:scan, []}, fn line, {state, acc} ->
        case {state, heading_level(line)} do
          {:scan, lvl} when is_integer(lvl) ->
            if String.contains?(String.downcase(line), needle) do
              {{:capture, lvl}, [line | acc]}
            else
              {:scan, acc}
            end

          {{:capture, cap_lvl}, lvl} when is_integer(lvl) and lvl <= cap_lvl ->
            {:done, acc}

          {{:capture, cap_lvl}, _} ->
            {{:capture, cap_lvl}, [line | acc]}

          {other, _} ->
            {other, acc}
        end
      end)

    case Enum.reverse(acc) do
      [] -> doc
      matched -> Enum.join(matched, "\n")
    end
  end

  defp heading_level(<<"###### ", _::binary>>), do: 6
  defp heading_level(<<"##### ", _::binary>>), do: 5
  defp heading_level(<<"#### ", _::binary>>), do: 4
  defp heading_level(<<"### ", _::binary>>), do: 3
  defp heading_level(<<"## ", _::binary>>), do: 2
  defp heading_level(<<"# ", _::binary>>), do: 1
  defp heading_level(_), do: nil

  defp apply_find(doc, nil), do: doc

  defp apply_find(doc, pat) do
    matcher =
      case Regex.compile(pat, [:caseless, :unicode]) do
        {:ok, r} ->
          fn line -> Regex.match?(r, line) end

        {:error, _} ->
          fn line -> String.contains?(String.downcase(line), String.downcase(pat)) end
      end

    doc
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.filter(fn {line, _} -> matcher.(line) end)
    |> Enum.map(fn {line, idx} -> "L#{idx}: #{line}" end)
    |> Enum.join("\n")
  end

  defp apply_lines(doc, nil), do: doc

  defp apply_lines(doc, {s, e}) do
    doc
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.filter(fn {_line, idx} -> idx >= s and idx <= e end)
    |> Enum.map(fn {line, idx} -> "L#{idx}: #{line}" end)
    |> Enum.join("\n")
  end

  defp apply_budget(doc, max_bytes, url) do
    header = "[fetch: #{url}]\n"
    full = header <> doc

    if byte_size(full) <= max_bytes do
      full <> "\n"
    else
      {condensed, _} = Digest.condense(full, max_bytes)
      condensed <> "\n"
    end
  end
end
