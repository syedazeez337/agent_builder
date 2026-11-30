defmodule AB.Forge.Pagination do
  @moduledoc """
  Bounded RFC 8288 `Link` header pagination parser with same-origin enforcement.

  Relative `Link` targets (such as `<?page=2>; rel="next"`) are resolved against
  the current request URL, and every target is checked against the configured
  `base_url` origin so bearer tokens are never forwarded to foreign hosts.
  """

  @default_max_pages 10
  @max_allowed_pages 1_000

  @type next_result ::
          {:ok, String.t()} | :none | {:error, :cross_origin_link | :invalid_link_url}

  @doc "Returns the default maximum number of pages to fetch."
  @spec default_max_pages() :: pos_integer()
  def default_max_pages, do: @default_max_pages

  @doc "Validates a `:max_pages` option."
  @spec validate_max_pages(term()) :: {:ok, pos_integer()} | {:error, :invalid_max_pages}
  def validate_max_pages(n) when is_integer(n) and n in 1..@max_allowed_pages, do: {:ok, n}
  def validate_max_pages(_other), do: {:error, :invalid_max_pages}

  @doc """
  Extracts the `rel="next"` URL from response headers, resolving relative URLs
  against `current_url` and verifying that the result shares the exact origin
  (`scheme`, `host`, effective `port`) of `base_url`.
  """
  @spec next_url(map() | [{String.t(), String.t()}], String.t(), String.t()) :: next_result()
  def next_url(headers, current_url, base_url)
      when is_binary(current_url) and is_binary(base_url) do
    case extract_link_values(headers) do
      [] ->
        :none

      values ->
        case find_next_href(values) do
          nil -> :none
          href -> verify_same_origin(href, current_url, base_url)
        end
    end
  end

  @doc "Extracts the `rel=\"next\"` URL using `base_url` as both current URL and origin."
  @spec next_url(map() | [{String.t(), String.t()}], String.t()) :: next_result()
  def next_url(headers, base_url) when is_binary(base_url) do
    next_url(headers, base_url, base_url)
  end

  @doc """
  Parses a single RFC 8288 `Link` header value into a list of `{url, rels}`
  tuples where `rels` is a list of lowercased relation types.
  """
  @spec parse_link_header(String.t()) :: [{String.t(), [String.t()]}]
  def parse_link_header(header) when is_binary(header) do
    header
    |> split_links()
    |> Enum.reduce([], fn entry, acc ->
      case parse_entry(entry) do
        {:ok, item} -> [item | acc]
        :error -> acc
      end
    end)
    |> Enum.reverse()
  end

  def parse_link_header(_other), do: []

  defp extract_link_values(headers) when is_map(headers) do
    case Map.get(headers, "link") do
      list when is_list(list) -> Enum.filter(list, &is_binary/1)
      val when is_binary(val) -> [val]
      _ -> extract_link_values_case_insensitive(headers)
    end
  end

  defp extract_link_values(headers) when is_list(headers) do
    Enum.flat_map(headers, fn
      {name, val} when is_binary(name) and is_binary(val) ->
        if String.downcase(name) == "link", do: [val], else: []

      _ ->
        []
    end)
  end

  defp extract_link_values(_other), do: []

  defp extract_link_values_case_insensitive(headers) do
    Enum.flat_map(headers, fn
      {name, vals} when is_binary(name) and is_list(vals) ->
        if String.downcase(name) == "link", do: Enum.filter(vals, &is_binary/1), else: []

      {name, val} when is_binary(name) and is_binary(val) ->
        if String.downcase(name) == "link", do: [val], else: []

      _ ->
        []
    end)
  end

  defp find_next_href(values) do
    Enum.find_value(values, fn value ->
      value
      |> parse_link_header()
      |> Enum.find_value(fn {url, rels} ->
        if "next" in rels, do: url, else: nil
      end)
    end)
  end

  # Splits comma-separated Link entries while ignoring commas inside `<...>` or `"..."`.
  # Explicit 3-state lexer: `:normal | :in_angle | :in_quote`.
  defp split_links(header) do
    split_links(header, :normal, [], [])
  end

  defp split_links(<<>>, _mode, current, acc) do
    entry = current |> Enum.reverse() |> IO.iodata_to_binary() |> String.trim()
    items = if entry == "", do: acc, else: [entry | acc]
    Enum.reverse(items)
  end

  defp split_links(<<"<", rest::binary>>, :normal, current, acc) do
    split_links(rest, :in_angle, [?< | current], acc)
  end

  defp split_links(<<">", rest::binary>>, :in_angle, current, acc) do
    split_links(rest, :normal, [?> | current], acc)
  end

  defp split_links(<<"\\\"", rest::binary>>, :in_quote, current, acc) do
    split_links(rest, :in_quote, ["\\\"" | current], acc)
  end

  defp split_links(<<"\"", rest::binary>>, :normal, current, acc) do
    split_links(rest, :in_quote, [?" | current], acc)
  end

  defp split_links(<<"\"", rest::binary>>, :in_quote, current, acc) do
    split_links(rest, :normal, [?" | current], acc)
  end

  defp split_links(<<",", rest::binary>>, :normal, current, acc) do
    entry = current |> Enum.reverse() |> IO.iodata_to_binary() |> String.trim()
    next_acc = if entry == "", do: acc, else: [entry | acc]
    split_links(rest, :normal, [], next_acc)
  end

  defp split_links(<<byte, rest::binary>>, mode, current, acc) do
    split_links(rest, mode, [byte | current], acc)
  end

  defp parse_entry(entry) do
    case String.trim(entry) do
      "<" <> rest ->
        case String.split(rest, ">", parts: 2) do
          [raw_url, params_str] ->
            url = String.trim(raw_url)

            if url != "" and not String.contains?(url, ["\r", "\n", <<0>>]) do
              rels = parse_rel_params(params_str)
              {:ok, {url, rels}}
            else
              :error
            end

          _other ->
            :error
        end

      _other ->
        :error
    end
  end

  defp parse_rel_params(params_str) do
    params_str
    |> String.split(";")
    |> Enum.flat_map(fn param ->
      case String.split(String.trim(param), "=", parts: 2) do
        [key, raw_val] ->
          if String.downcase(String.trim(key)) == "rel" do
            raw_val
            |> String.trim()
            |> unquote_value()
            |> String.downcase()
            |> String.split(~r/\s+/, trim: true)
          else
            []
          end

        _other ->
          []
      end
    end)
  end

  defp unquote_value("\"" <> rest) do
    String.trim_trailing(rest, "\"")
  end

  defp unquote_value(value), do: value

  defp verify_same_origin(href, current_url, base_url) do
    with {:ok, base_origin} <- origin(base_url),
         {:ok, target_url} <- resolve_target_url(href, current_url),
         {:ok, target_origin} <- origin(target_url) do
      if target_origin == base_origin do
        {:ok, target_url}
      else
        {:error, :cross_origin_link}
      end
    else
      _ -> {:error, :invalid_link_url}
    end
  end

  defp resolve_target_url(href, current_url) do
    case URI.new(href) do
      {:ok, %URI{scheme: nil}} ->
        with {:ok, current_uri} <- URI.new(current_url) do
          {:ok, URI.to_string(URI.merge(current_uri, href))}
        end

      {:ok, _uri} ->
        {:ok, href}

      {:error, _part} ->
        {:error, :invalid_link_url}
    end
  end

  defp origin(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host, port: port}}
      when is_binary(scheme) and is_binary(host) and host != "" ->
        down_scheme = String.downcase(scheme)

        if down_scheme in ["http", "https"] do
          effective_port = port || if(down_scheme == "https", do: 443, else: 80)
          {:ok, {down_scheme, String.downcase(host), effective_port}}
        else
          {:error, :invalid_scheme}
        end

      _other ->
        {:error, :invalid_url}
    end
  end
end
