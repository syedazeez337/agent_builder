defmodule AB.Source do
  @moduledoc """
  Syntax highlighting and structured source model for Rung 21.

  Provides:
  * Line splitting preserving LF/CRLF endings
  * Snapshot and per-line tags compatible with `AB.Tools.Native.Lines`
  * Viewport-aware pure-Elixir syntax highlighting (fast enough for 10,000-line
    files well under the 250 ms Rung 19 target)
  * Folding ranges and safe HTML rendering
  * `AB.Bench.Adapter.open_file/2` implementation
  """

  alias AB.Data.Hash
  alias AB.Platform.Files
  alias AB.Platform.Path, as: PlatformPath
  alias AB.Source.{Fold, HTML, Lexer}

  @default_viewport_lines 200

  @type line_entry :: %{
          number: pos_integer(),
          text: String.t(),
          ending: String.t(),
          tag: String.t(),
          tokens: [Lexer.token()] | nil
        }

  @type document :: %{
          path: String.t(),
          language: Lexer.language(),
          snapshot_tag: String.t(),
          total_lines: non_neg_integer(),
          lines: [line_entry()],
          folding_ranges: [Fold.range()]
        }

  @doc "Computes the canonical `\"sha256:<hex>\"` snapshot tag matching `AB.Tools.Native.Lines`."
  @spec snapshot_tag(binary()) :: String.t()
  def snapshot_tag(bytes) when is_binary(bytes) do
    "sha256:" <> Hash.sha256(bytes)
  end

  @doc "Computes a compact deterministic line tag (`\"L<num>:<8-hex>\"`) for tagged edits/views."
  @spec line_tag(pos_integer(), binary()) :: String.t()
  def line_tag(line_number, text) when is_integer(line_number) and is_binary(text) do
    short = :crypto.hash(:sha256, text) |> Base.encode16(case: :lower) |> binary_part(0, 8)
    "L#{line_number}:#{short}"
  end

  @doc """
  Builds a structured source document from `bytes` at `path`.

  ## Options
  * `:language` - override detected language
  * `:viewport` - `Range.t()` of 1-indexed lines to highlight eagerly (default `1..200`; pass `:all` to highlight every line)
  * `:compute_folds` - whether to compute folding ranges (default `true`)
  """
  @spec build(String.t(), binary(), keyword()) :: {:ok, document()} | {:error, term()}
  def build(path, bytes, opts \\ []) when is_binary(path) and is_binary(bytes) do
    started = System.monotonic_time()
    language = Keyword.get_lazy(opts, :language, fn -> Lexer.detect_language(path) end)
    viewport = Keyword.get(opts, :viewport, 1..@default_viewport_lines)
    compute_folds? = Keyword.get(opts, :compute_folds, true)

    raw_lines = split_lines_preserving_endings(bytes)
    total_lines = length(raw_lines)

    lines =
      raw_lines
      |> Enum.with_index(1)
      |> Enum.map(fn {{text, ending}, num} ->
        tokens =
          if in_viewport?(num, viewport) do
            Lexer.tokenize_line(text, language)
          else
            nil
          end

        %{
          number: num,
          text: text,
          ending: ending,
          tag: line_tag(num, text),
          tokens: tokens
        }
      end)

    folds =
      if compute_folds? do
        raw_lines |> Enum.map(&elem(&1, 0)) |> Fold.compute(language)
      else
        []
      end

    doc = %{
      path: path,
      language: language,
      snapshot_tag: snapshot_tag(bytes),
      total_lines: total_lines,
      lines: lines,
      folding_ranges: folds
    }

    :telemetry.execute(
      [:ab, :source, :build],
      %{duration: System.monotonic_time() - started, lines: total_lines},
      %{language: language, rung: 21}
    )

    {:ok, doc}
  end

  @doc "Highlights a 1-indexed inclusive line range of `doc` and renders safe HTML per line."
  @spec render_range(document(), pos_integer(), pos_integer()) :: [
          %{number: pos_integer(), tag: String.t(), html: String.t()}
        ]
  def render_range(%{lines: lines, language: language}, start_line, end_line)
      when is_integer(start_line) and is_integer(end_line) do
    lines
    |> Enum.slice((max(start_line, 1) - 1)..(max(end_line, start_line) - 1))
    |> Enum.map(fn entry ->
      tokens = entry.tokens || Lexer.tokenize_line(entry.text, language)
      %{number: entry.number, tag: entry.tag, html: HTML.render_tokens(tokens)}
    end)
  end

  @doc """
  Implements `AB.Bench.Adapter.open_file/2`: safely reads `relative_path` within
  `root`, builds the source model with initial viewport highlighting, and returns
  the original bytes.
  """
  @spec open_file(Path.t(), Path.t()) :: {:ok, binary()} | {:error, term()}
  def open_file(root, relative_path) when is_binary(root) and is_binary(relative_path) do
    started = System.monotonic_time()

    result =
      with {:ok, norm_root} <- PlatformPath.normalize(root),
           abs_path = Path.join(norm_root, relative_path),
           {:ok, norm_abs} <- PlatformPath.normalize(abs_path),
           {:ok, true} <- PlatformPath.within?(norm_root, norm_abs),
           {:ok, bytes} <- Files.read(norm_abs, retries: 1),
           {:ok, _doc} <-
             build(relative_path, bytes,
               viewport: 1..@default_viewport_lines,
               compute_folds: false
             ) do
        {:ok, bytes}
      else
        {:ok, false} -> {:error, :outside_root}
        {:error, _} = err -> err
      end

    :telemetry.execute(
      [:ab, :source, :open_file],
      %{duration: System.monotonic_time() - started},
      %{outcome: if(match?({:ok, _}, result), do: :ok, else: :error), rung: 21}
    )

    result
  end

  defp in_viewport?(_num, :all), do: true
  defp in_viewport?(num, first..last//_), do: num >= first and num <= last
  defp in_viewport?(_num, _other), do: false

  defp split_lines_preserving_endings(""), do: []

  defp split_lines_preserving_endings(bytes) do
    do_split(bytes, 0, 0, byte_size(bytes), [])
  end

  defp do_split(bytes, line_start, pos, size, acc) when pos >= size do
    if line_start < size do
      Enum.reverse([{binary_part(bytes, line_start, size - line_start), ""} | acc])
    else
      Enum.reverse(acc)
    end
  end

  defp do_split(bytes, line_start, pos, size, acc) do
    case :binary.at(bytes, pos) do
      ?\r when pos + 1 < size ->
        if :binary.at(bytes, pos + 1) == ?\n do
          body = binary_part(bytes, line_start, pos - line_start)
          do_split(bytes, pos + 2, pos + 2, size, [{body, "\r\n"} | acc])
        else
          do_split(bytes, line_start, pos + 1, size, acc)
        end

      ?\n ->
        body = binary_part(bytes, line_start, pos - line_start)
        do_split(bytes, pos + 1, pos + 1, size, [{body, "\n"} | acc])

      _ ->
        do_split(bytes, line_start, pos + 1, size, acc)
    end
  end
end
