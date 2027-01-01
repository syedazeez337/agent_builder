defmodule AB.LSP.Diagnostics do
  @moduledoc """
  Sub-100ms post-edit syntax and LSP diagnostics (#137).

  Provides a zero-dependency in-process syntax check (<5ms) for Elixir and
  Erlang files, plus a bounded diagnostics formatter that returns **hard errors
  only** (capped at 10 errors / 2 KiB) so models fix syntax/import typos in
  0 extra shell turns without getting distracted by warnings.
  """

  alias AB.Observe.Telemetry

  @max_errors 10
  @max_bytes 2_048

  @type diagnostic :: %{
          required(:file) => String.t(),
          required(:line) => non_neg_integer(),
          required(:severity) => :error | :warning,
          required(:message) => String.t()
        }

  @doc """
  Runs a fast, bounded syntax check on `path` with `content` and returns
  `{:ok, [diagnostic()]}` (hard errors only). Never raises or blocks.
  """
  @spec check_file(String.t(), String.t()) :: {:ok, [diagnostic()]}
  def check_file(path, content) when is_binary(path) and is_binary(content) do
    started = System.monotonic_time()
    ext = path |> Path.extname() |> String.downcase()

    errors =
      case ext do
        e when e in [".ex", ".exs"] -> check_elixir(path, content)
        e when e in [".erl", ".hrl"] -> check_erlang(path, content)
        ".json" -> check_json(path, content)
        _ -> []
      end
      |> Enum.take(@max_errors)

    Telemetry.execute(
      [:ab, :lsp, :diagnostics, :stop],
      %{duration: Telemetry.duration_since(started), error_count: length(errors)},
      %{ext: ext}
    )

    {:ok, errors}
  end

  @doc "Formats hard error diagnostics into a compact bounded string (empty string if clean)."
  @spec format_errors([diagnostic()]) :: String.t()
  def format_errors(diagnostics) when is_list(diagnostics) do
    hard =
      diagnostics
      |> Enum.filter(&(&1.severity == :error))
      |> Enum.take(@max_errors)

    if hard == [] do
      ""
    else
      hard
      |> Enum.map_join("\n", fn d ->
        "#{d.file}:#{d.line} [error]: #{String.slice(d.message, 0, 200)}"
      end)
      |> String.slice(0, @max_bytes)
    end
  end

  defp check_elixir(path, content) do
    case Code.string_to_quoted(content, file: path) do
      {:ok, _ast} ->
        []

      {:error, {meta, message, token}} ->
        line = extract_line(meta)
        msg = format_elixir_error(message, token)
        [%{file: path, line: line, severity: :error, message: msg}]
    end
  rescue
    e -> [%{file: path, line: 1, severity: :error, message: Exception.message(e)}]
  end

  defp check_erlang(path, content) do
    case :erl_scan.string(String.to_charlist(content)) do
      {:ok, tokens, _end_line} ->
        parse_erlang_forms(path, tokens)

      {:error, {line, _mod, reason}, _} ->
        [%{file: path, line: line, severity: :error, message: inspect(reason)}]
    end
  rescue
    e -> [%{file: path, line: 1, severity: :error, message: Exception.message(e)}]
  end

  defp parse_erlang_forms(path, tokens) do
    tokens
    |> split_forms([])
    |> Enum.flat_map(fn form ->
      case :erl_parse.parse_form(form) do
        {:ok, _} ->
          []

        {:error, {line, _mod, desc}} ->
          [%{file: path, line: line, severity: :error, message: inspect(desc)}]
      end
    end)
  end

  defp split_forms([], []), do: []
  defp split_forms([], acc), do: [Enum.reverse(acc)]

  defp split_forms([{:dot, _} = dot | rest], acc) do
    [Enum.reverse([dot | acc]) | split_forms(rest, [])]
  end

  defp split_forms([tok | rest], acc), do: split_forms(rest, [tok | acc])

  defp check_json(path, content) do
    case JSON.decode(content) do
      {:ok, _} ->
        []

      {:error, reason} ->
        [
          %{
            file: path,
            line: 1,
            severity: :error,
            message: "JSON decode error: #{inspect(reason)}"
          }
        ]
    end
  end

  defp extract_line(meta) when is_list(meta), do: Keyword.get(meta, :line, 1)
  defp extract_line(line) when is_integer(line), do: line
  defp extract_line(_), do: 1

  defp format_elixir_error({before_msg, after_msg}, token),
    do: "#{before_msg}#{token}#{after_msg}"

  defp format_elixir_error(msg, token) when is_binary(msg), do: "#{msg}#{token}"
  defp format_elixir_error(msg, token), do: "#{inspect(msg)} #{token}"
end
