defmodule AB.Agent.Observation do
  @moduledoc """
  Pre-insertion tool observation compressor for `AB.Agent.Engine`.

  Compresses noisy shell/test and search outputs before their first insertion
  into conversation history so inserted turns stay immutable (preserving
  95-98% KV-cache hits) while cutting context growth and TTFT.
  """

  @ansi_regex ~r/\e\[[0-9;]*[A-Za-z]/

  @doc """
  Cleans and compacts shell/test output before insertion.
  Strips ANSI codes and collapses verbose passing progress lines while keeping
  errors, tracebacks, and final summary lines intact.
  """
  @spec clean_shell_output(String.t()) :: String.t()
  def clean_shell_output(output) when is_binary(output) do
    cleaned = Regex.replace(@ansi_regex, output, "")

    if byte_size(cleaned) <= 2_000 do
      cleaned
    else
      cleaned
      |> String.split("\n")
      |> collapse_noise_lines()
      |> Enum.join("\n")
    end
  end

  @doc """
  Groups search matches by file path to avoid repeating full paths on every line.
  """
  @spec format_grouped_matches([map()]) :: String.t()
  def format_grouped_matches(matches) when is_list(matches) do
    matches
    |> Enum.chunk_by(fn
      %{"path" => p} -> p
      _ -> :other
    end)
    |> Enum.map_join("\n", fn
      [%{"path" => path} | _] = group ->
        lines =
          Enum.map_join(group, "\n", fn
            %{"line" => l, "text" => t} -> "  #{l}: #{t}"
            other -> "  " <> JSON.encode!(other)
          end)

        "#{path}\n#{lines}"

      other_group ->
        Enum.map_join(other_group, "\n", &JSON.encode!/1)
    end)
  end

  defp collapse_noise_lines(lines) do
    lines
    |> Enum.reject(fn line ->
      trimmed = String.trim(line)
      # Drop pure pytest progress dot/percent noise lines that carry zero diagnostic value.
      trimmed != "" and Regex.match?(~r/^\.{10,}(\s*\[\s*\d+%\])?$/, trimmed)
    end)
  end
end
