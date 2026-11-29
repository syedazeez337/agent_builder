defmodule AB.Workspace.ParserPropertyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AB.Workspace.Git.Parser

  defp hex_oid(len) do
    string([?0..?9, ?a..?f], length: len)
  end

  property "oid?/1 accepts valid 40-char SHA-1 and 64-char SHA-256 hex strings and rejects others" do
    check all(
            sha1 <- hex_oid(40),
            sha256 <- hex_oid(64),
            bad_len <- integer(1..39)
          ) do
      assert Parser.oid?(sha1)
      assert Parser.oid?(sha256)
      refute Parser.oid?(String.duplicate("a", bad_len))
      refute Parser.oid?(String.duplicate("g", 40))
    end
  end

  property "worktrees/1 parses arbitrary sequences of branch, detached, and bare worktree blocks" do
    check all(
            names <-
              uniq_list_of(string(:alphanumeric, min_length: 1, max_length: 10),
                min_length: 1,
                max_length: 5
              ),
            head <- hex_oid(40),
            modes <- list_of(member_of([:branch, :detached, :bare]), length: 5)
          ) do
      blocks =
        names
        |> Enum.zip(modes)
        |> Enum.map(fn {name, mode} ->
          path = "/repo/#{name}"

          case mode do
            :branch -> "worktree #{path}\nHEAD #{head}\nbranch refs/heads/#{name}\n\n"
            :detached -> "worktree #{path}\nHEAD #{head}\ndetached\n\n"
            :bare -> "worktree #{path}\nbare\n\n"
          end
        end)

      assert {:ok, parsed} = Parser.worktrees(Enum.join(blocks, ""))
      assert length(parsed) == length(names)
    end
  end
end
