defmodule AB.Workspace.Git.Diagnostic do
  @moduledoc false

  alias AB.Workspace.Git.Parser

  @limit 1024
  @level ~r/\A(?:fatal|error|warning): /
  @location ~r/\A((?:fatal|error): (?:gitfile does not point to a valid repository|not a git repository|invalid gitfile format|detected dubious ownership in repository at))[: ]/
  @quoted ~r/\A((?:fatal|error): (?:cannot change to|[Uu]nable to create|[Uu]nable to access|failed to delete|cannot open|cannot lock ref|Authentication failed for)) ['"](.*)['"](?:: (.*))?\z/
  @spawn ~r/\A(error: cannot spawn git): (.*)\z/
  @status ~r/\AThe requested URL returned error: [1-5][0-9]{2}\z/
  @safe_suffixes [
    "Access is denied",
    "Device or resource busy",
    "File exists",
    "Filename too long",
    "Invalid argument",
    "No such file or directory",
    "Permission denied",
    "Read-only file system"
  ]

  @spec excerpt(binary()) :: binary()
  def excerpt(output) do
    # AB.Process merges stdout and stderr. Only render diagnostic lines.
    # Recognized templates keep their fixed wording while variable text stays private.
    output
    |> :binary.split("\n", [:global])
    |> Enum.reduce_while({[], @limit}, fn line, {lines, left} ->
      if Regex.match?(@level, line) do
        safe = redact(Parser.chomp(line <> "\n")) <> "\n"
        bytes = min(byte_size(safe), left)
        next = {[binary_part(safe, 0, bytes) | lines], left - bytes}
        if bytes == left, do: {:halt, next}, else: {:cont, next}
      else
        {:cont, {lines, left}}
      end
    end)
    |> elem(0)
    |> Enum.reverse()
    |> IO.iodata_to_binary()
    |> String.trim_trailing()
  end

  defp redact("fatal: '$GIT_DIR' too big" = line), do: line

  defp redact("fatal: failed to run 'git status' on " <> _),
    do: "fatal: failed to run 'git status' on <redacted>"

  defp redact("fatal: could not read from remote repository." = line), do: line
  defp redact("fatal: Could not read from remote repository." = line), do: line

  defp redact(line) do
    cond do
      match = Regex.run(@location, line, capture: :all_but_first) ->
        [message] = match
        message <> ": <redacted>"

      match = Regex.run(@quoted, line, capture: :all_but_first) ->
        [message, location | reason] = match
        message <> " " <> target(location) <> suffix(List.first(reason, ""))

      match = Regex.run(@spawn, line, capture: :all_but_first) ->
        [message, reason] = match
        message <> suffix(reason)

      true ->
        [level, _] = :binary.split(line, ":")
        level <> ": <redacted>"
    end
  end

  defp target(location) do
    if String.ends_with?(location, ["/index.lock", "\\index.lock"]),
      do: "<redacted>/index.lock",
      else: "<redacted>"
  end

  defp suffix(reason) do
    if String.trim_trailing(reason, ".") in @safe_suffixes or Regex.match?(@status, reason),
      do: ": " <> reason,
      else: ""
  end
end
