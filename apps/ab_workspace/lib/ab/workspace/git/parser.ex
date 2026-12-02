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
    do: hex_lower?(value)

  def oid?(_value), do: false

  defp hex_lower?(<<>>), do: true
  defp hex_lower?(<<c, rest::binary>>) when c in ?0..?9 or c in ?a..?f, do: hex_lower?(rest)
  defp hex_lower?(_), do: false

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

  defp worktree_records(lines, nil, done), do: worktree_scan(lines, :between_records, done)

  defp worktree_scan([], :between_records, [_ | _] = done), do: {:ok, Enum.reverse(done)}

  defp worktree_scan(["" | rest], :between_records, done),
    do: worktree_scan(rest, :between_records, done)

  defp worktree_scan(["" | rest], {:in_record, acc}, done),
    do: worktree_scan(rest, :between_records, [finalize_worktree(acc) | done])

  defp worktree_scan([<<"worktree ", path::binary>> | rest], :between_records, done)
       when path != "" do
    acc = %{path: path, head: :unset, ref_state: :unset, lock: :unlocked, bare: false}
    worktree_scan(rest, {:in_record, acc}, done)
  end

  defp worktree_scan(
         [<<"HEAD ", head::binary>> | rest],
         {:in_record, %{head: :unset} = acc},
         done
       ) do
    if oid?(head),
      do: worktree_scan(rest, {:in_record, %{acc | head: {:ok, head}}}, done),
      else: {:error, :invalid_git_output}
  end

  defp worktree_scan(
         [<<"branch ", ref::binary>> | rest],
         {:in_record, %{ref_state: :unset} = acc},
         done
       )
       when ref != "",
       do: worktree_scan(rest, {:in_record, %{acc | ref_state: {:branch, ref}}}, done)

  defp worktree_scan(["detached" | rest], {:in_record, %{ref_state: :unset} = acc}, done),
    do: worktree_scan(rest, {:in_record, %{acc | ref_state: :detached}}, done)

  defp worktree_scan(["bare" | rest], {:in_record, %{bare: false} = acc}, done),
    do: worktree_scan(rest, {:in_record, %{acc | bare: true}}, done)

  defp worktree_scan(["locked" | rest], {:in_record, %{lock: :unlocked} = acc}, done),
    do: worktree_scan(rest, {:in_record, %{acc | lock: {:locked, ""}}}, done)

  defp worktree_scan(
         [<<"locked ", reason::binary>> | rest],
         {:in_record, %{lock: :unlocked} = acc},
         done
       ),
       do: worktree_scan(rest, {:in_record, %{acc | lock: {:locked, reason}}}, done)

  defp worktree_scan(["prunable" | rest], {:in_record, acc}, done),
    do: worktree_scan(rest, {:in_record, acc}, done)

  defp worktree_scan([<<"prunable ", _reason::binary>> | rest], {:in_record, acc}, done),
    do: worktree_scan(rest, {:in_record, acc}, done)

  defp worktree_scan(_records, _state, _done), do: {:error, :invalid_git_output}

  defp finalize_worktree(acc) do
    {branch, detached} =
      case acc.ref_state do
        :unset -> {nil, false}
        {:branch, ref} -> {ref, false}
        :detached -> {nil, true}
      end

    %{
      path: acc.path,
      head: if(match?({:ok, _}, acc.head), do: elem(acc.head, 1), else: nil),
      branch: branch,
      detached: detached,
      lock: if(match?({:locked, _}, acc.lock), do: elem(acc.lock, 1), else: nil),
      bare: acc.bare
    }
  end
end
