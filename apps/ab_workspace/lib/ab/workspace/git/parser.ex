defmodule AB.Workspace.Git.Parser do
  @moduledoc false

  @type worktree :: %{
          path: binary(),
          head: binary() | nil,
          branch: binary() | nil,
          detached: boolean(),
          lock: binary() | nil,
          bare: boolean()
        }

  @spec oid?(term()) :: boolean()
  def oid?(value) when is_binary(value) and byte_size(value) in [40, 64],
    do: Regex.match?(~r/\A[0-9a-f]+\z/, value)

  def oid?(_value), do: false

  @spec oid(binary()) :: {:ok, binary()} | {:error, :invalid_git_output}
  def oid(output) do
    value = chomp(output)
    if oid?(value), do: {:ok, value}, else: {:error, :invalid_git_output}
  end

  @spec chomp(binary()) :: binary()
  def chomp(""), do: ""

  def chomp(output) do
    if :binary.last(output) == ?\n,
      do: output |> binary_part(0, byte_size(output) - 1) |> strip_cr(),
      else: output
  end

  @spec backlink(binary(), String.t()) ::
          {:ok, {binary(), binary()}} | {:error, :invalid_git_output}
  def backlink(output, expected_top) do
    # Both paths can contain newlines on Unix. Use the known worktree path
    # to find the separator between the two rev-parse values.
    lines = length(:binary.matches(expected_top, "\n")) + 1
    {top, tail} = output |> String.split("\n", parts: lines + 1) |> Enum.split(lines)

    with [common] <- tail,
         common when common != "" <- chomp(common),
         top when top != "" <- chomp(Enum.join(top, "\n") <> "\n") do
      {:ok, {top, common}}
    else
      _ -> {:error, :invalid_git_output}
    end
  end

  @spec status(binary()) :: {:ok, :clean | :dirty} | {:error, :invalid_git_output}
  def status(""), do: {:ok, :clean}

  def status(output), do: status_records(:binary.split(output, <<0>>, [:global]))

  defp status_records([""]), do: {:ok, :dirty}

  defp status_records([<<"2 ", fields::binary>>, source | rest]) when source != "" do
    if fields?(fields, 9), do: status_records(rest), else: {:error, :invalid_git_output}
  end

  defp status_records([<<type, " ", fields::binary>> | rest]) when type in [?1, ?u] do
    count = if type == ?1, do: 8, else: 10
    if fields?(fields, count), do: status_records(rest), else: {:error, :invalid_git_output}
  end

  defp status_records([<<type, " ", path::binary>> | rest]) when type in [??, ?!] and path != "",
    do: status_records(rest)

  defp status_records(_records), do: {:error, :invalid_git_output}

  defp fields?(<<>>, _count), do: false
  defp fields?(_path, 1), do: true

  defp fields?(text, count) do
    case :binary.split(text, " ") do
      [field, rest] when field != "" -> fields?(rest, count - 1)
      _ -> false
    end
  end

  @spec worktrees(binary()) :: {:ok, [worktree()]} | {:error, :invalid_git_output}
  def worktrees(output) do
    records =
      if :binary.match(output, <<0>>) == :nomatch do
        output |> :binary.split("\n", [:global]) |> Enum.map(&strip_cr/1)
      else
        :binary.split(output, <<0>>, [:global])
      end

    worktree_records(records, nil, [])
  end

  defp strip_cr(""), do: ""

  defp strip_cr(line) do
    if :binary.last(line) == ?\r, do: binary_part(line, 0, byte_size(line) - 1), else: line
  end

  defp worktree_records([], nil, [_ | _] = done), do: {:ok, Enum.reverse(done)}

  defp worktree_records(["" | rest], nil, done), do: worktree_records(rest, nil, done)

  defp worktree_records(["" | rest], tree, done),
    do: worktree_records(rest, nil, [tree | done])

  defp worktree_records([<<"worktree ", path::binary>> | rest], nil, done) when path != "" do
    tree = %{path: path, head: nil, branch: nil, detached: false, lock: nil, bare: false}
    worktree_records(rest, tree, done)
  end

  defp worktree_records([<<"HEAD ", head::binary>> | rest], %{head: nil} = tree, done) do
    if oid?(head),
      do: worktree_records(rest, %{tree | head: head}, done),
      else: {:error, :invalid_git_output}
  end

  defp worktree_records(
         [<<"branch ", ref::binary>> | rest],
         %{branch: nil, detached: false} = tree,
         done
       )
       when ref != "",
       do: worktree_records(rest, %{tree | branch: ref}, done)

  defp worktree_records(["detached" | rest], %{branch: nil, detached: false} = tree, done),
    do: worktree_records(rest, %{tree | detached: true}, done)

  defp worktree_records(["bare" | rest], %{bare: false} = tree, done),
    do: worktree_records(rest, %{tree | bare: true}, done)

  defp worktree_records(["locked" | rest], %{lock: nil} = tree, done),
    do: worktree_records(rest, %{tree | lock: ""}, done)

  defp worktree_records([<<"locked ", reason::binary>> | rest], %{lock: nil} = tree, done),
    do: worktree_records(rest, %{tree | lock: reason}, done)

  defp worktree_records(["prunable" | rest], %{} = tree, done),
    do: worktree_records(rest, tree, done)

  defp worktree_records([<<"prunable ", _reason::binary>> | rest], %{} = tree, done),
    do: worktree_records(rest, tree, done)

  defp worktree_records(_records, _tree, _done), do: {:error, :invalid_git_output}
end
