defmodule AB.Graph.Label do
  @moduledoc """
  Deterministic label normalization, sizing, truncation and XML escaping.

  Avoids OS font engines so node boxes and SVG text stay identical across
  Windows, macOS and Linux.
  """

  alias AB.Graph.Node

  @default_font_size 12.0
  @default_line_height 1.35
  @default_padding_x 14.0
  @default_padding_y 10.0
  @default_min_width 64.0
  @default_max_width 280.0
  @default_min_height 32.0

  @doc """
  Normalizes line endings to LF and removes characters invalid in XML 1.0.
  """
  @spec normalize(String.t()) :: String.t() | {:error, term()}
  def normalize(text) when is_binary(text) do
    text
    |> ensure_valid_utf8()
    |> String.replace("\r\n", "\n")
    |> String.replace("\r", "\n")
    |> strip_invalid_xml_chars()
  end

  def normalize(other), do: {:error, {:invalid_argument, :normalize, other}}

  @doc "Splits a normalized label into lines."
  @spec lines(String.t()) :: [String.t()] | {:error, term()}
  def lines(text) when is_binary(text) do
    text |> normalize() |> String.split("\n")
  end

  def lines(other), do: {:error, {:invalid_argument, :lines, other}}

  @doc "Escapes a normalized label for safe inclusion in XML text or attributes."
  @spec escape_xml(String.t()) :: String.t() | {:error, term()}
  def escape_xml(other) when not is_binary(other),
    do: {:error, {:invalid_argument, :escape_xml, other}}

  def escape_xml(text) do
    text
    |> normalize()
    |> escape_xml_bytes()
  end

  @doc false
  @spec escape_xml_bytes(term()) :: String.t() | {:error, term()}
  def escape_xml_bytes(text) when is_binary(text) do
    case :binary.match(text, ["&", "<", ">", "\"", "'"]) do
      :nomatch -> text
      _ -> escape_xml_scan(text, 0, 0, byte_size(text), [])
    end
  end

  def escape_xml_bytes(other), do: {:error, {:invalid_argument, :escape_xml_bytes, other}}

  defp escape_xml_scan(text, start, offset, len, acc) when offset >= len do
    tail = if start < len, do: [binary_part(text, start, len - start) | acc], else: acc
    tail |> Enum.reverse() |> IO.iodata_to_binary()
  end

  defp escape_xml_scan(text, start, offset, len, acc) do
    case :binary.match(text, ["&", "<", ">", "\"", "'"], scope: {offset, len - offset}) do
      :nomatch ->
        tail = if start < len, do: [binary_part(text, start, len - start) | acc], else: acc
        tail |> Enum.reverse() |> IO.iodata_to_binary()

      {pos, 1} ->
        entity =
          case :binary.at(text, pos) do
            ?& -> "&amp;"
            ?< -> "&lt;"
            ?> -> "&gt;"
            ?" -> "&quot;"
            ?' -> "&#39;"
          end

        acc =
          if pos > start do
            [entity, binary_part(text, start, pos - start) | acc]
          else
            [entity | acc]
          end

        escape_xml_scan(text, pos + 1, pos + 1, len, acc)
    end
  end

  @doc """
  Truncates a single-line string to at most `max_chars` graphemes.

  Appends `"..."` when characters are dropped and `max_chars >= 4`.
  """
  @spec truncate(String.t(), pos_integer()) :: String.t() | {:error, term()}
  def truncate(text, max_chars)
      when is_binary(text) and is_integer(max_chars) and max_chars > 0 do
    normalized = text |> normalize() |> String.replace("\n", " ")
    graphemes = String.graphemes(normalized)

    if length(graphemes) <= max_chars do
      normalized
    else
      if max_chars <= 3 do
        graphemes |> Enum.take(max_chars) |> Enum.join()
      else
        (graphemes |> Enum.take(max_chars - 3) |> Enum.join()) <> "..."
      end
    end
  end

  def truncate(text, max_chars), do: {:error, {:invalid_argument, :truncate, {text, max_chars}}}

  @doc """
  Estimates `{width, height}` for a text block using deterministic character widths.
  """
  @spec measure(String.t(), keyword()) :: {float(), float()} | {:error, term()}
  def measure(text, opts \\ [])

  def measure(text, opts) when is_binary(text) and is_list(opts) do
    keys = [:font_size, :line_height, :padding_x, :padding_y, :min_width, :max_width, :min_height]

    valid? =
      Keyword.keyword?(opts) and
        Enum.all?(keys, fn key -> measure_opt?(Keyword.get(opts, key, 0)) end)

    if valid?, do: do_measure(text, opts), else: {:error, {:invalid_options, opts}}
  end

  def measure(text, opts), do: {:error, {:invalid_argument, :measure, {text, opts}}}

  defp measure_opt?(value), do: is_number(value) and value >= 0 and value <= 1.0e6

  defp do_measure(text, opts) do
    font_size = Keyword.get(opts, :font_size, @default_font_size) * 1.0
    line_height = Keyword.get(opts, :line_height, @default_line_height) * 1.0
    padding_x = Keyword.get(opts, :padding_x, @default_padding_x) * 1.0
    padding_y = Keyword.get(opts, :padding_y, @default_padding_y) * 1.0
    min_width = Keyword.get(opts, :min_width, @default_min_width) * 1.0
    max_width = Keyword.get(opts, :max_width, @default_max_width) * 1.0
    min_height = Keyword.get(opts, :min_height, @default_min_height) * 1.0

    label_lines = lines(text)

    text_width =
      label_lines
      |> Enum.map(&line_width(&1, font_size))
      |> Enum.max(fn -> 0.0 end)

    raw_width = text_width + padding_x * 2.0
    width = raw_width |> max(min_width) |> min(max_width)
    line_count = max(length(label_lines), 1)
    height = max(line_count * font_size * line_height + padding_y * 2.0, min_height)

    {Float.round(width, 2), Float.round(height, 2)}
  end

  @doc """
  Returns `{width, height}` for a node, honoring explicit dimensions when set.
  """
  @spec measure_node(Node.t(), keyword()) :: {float(), float()} | {:error, term()}
  def measure_node(node, opts \\ [])

  def measure_node(%Node{label: label, meta: meta} = node, opts)
      when is_binary(label) and is_map(meta) do
    text =
      case Map.get(meta, :subtitle) do
        subtitle when is_binary(subtitle) and subtitle != "" -> label <> "\n" <> subtitle
        _other -> label
      end

    with {auto_w, auto_h} <- measure(text, opts),
         {:ok, width} <- explicit_or(node.width, auto_w),
         {:ok, height} <- explicit_or(node.height, auto_h) do
      {width, height}
    end
  end

  def measure_node(node, opts), do: {:error, {:invalid_argument, :measure_node, {node, opts}}}

  defp explicit_or(nil, auto), do: {:ok, auto}

  defp explicit_or(value, _auto) when is_number(value) and value > 0 and value <= 1.0e6,
    do: {:ok, value * 1.0}

  defp explicit_or(value, _auto), do: {:error, {:invalid_dimension, value}}

  @doc "Estimates the horizontal pixel width of one line of text."
  @spec line_width(String.t(), number()) :: float() | {:error, term()}
  def line_width(line, font_size \\ @default_font_size)

  def line_width(line, font_size)
      when not is_binary(line) or not is_number(font_size) or
             font_size < 0 or font_size > 1.0e6,
      do: {:error, {:invalid_argument, :line_width, {line, font_size}}}

  def line_width(line, font_size) do
    size = font_size * 1.0

    line
    |> String.graphemes()
    |> Enum.reduce(0.0, fn grapheme, acc ->
      acc + grapheme_factor(grapheme) * size
    end)
  end

  defp grapheme_factor(grapheme) do
    case grapheme do
      ch when ch in ["i", "l", "I", "1", ".", ",", ":", ";", "!", "|", "'", "`"] ->
        0.48

      ch when ch in ["m", "w", "M", "W", "@", "%"] ->
        0.78

      " " ->
        0.45

      other ->
        case other do
          <<cp::utf8, _::binary>> when cp >= 0x1100 -> 1.05
          _ -> 0.62
        end
    end
  end

  defp ensure_valid_utf8(text) do
    if String.valid?(text) do
      text
    else
      text
      |> String.chunk(:valid)
      |> Enum.map_join(fn chunk -> if String.valid?(chunk), do: chunk, else: "?" end)
    end
  end

  defp strip_invalid_xml_chars(text) do
    for <<cp::utf8 <- text>>, valid_xml_codepoint?(cp), into: "", do: <<cp::utf8>>
  end

  defp valid_xml_codepoint?(cp) do
    cp == 0x09 or cp == 0x0A or
      (cp >= 0x20 and cp <= 0xD7FF and cp != 0x7F and not (cp >= 0x80 and cp <= 0x9F)) or
      (cp >= 0xE000 and cp <= 0xFFFD and not (cp >= 0xFDD0 and cp <= 0xFDEF)) or
      (cp >= 0x10000 and cp <= 0x10FFFF and rem(cp, 0x10000) < 0xFFFE)
  end
end
