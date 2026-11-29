defmodule AB.Workspace.ParserTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AB.Workspace.Git.Parser
  alias AB.Workspace.Receipt

  @a String.duplicate("a", 40)
  @b String.duplicate("b", 40)

  test "receipts validate one exact successful commit and use the injected wall clock" do
    clock = {__MODULE__, 1_234}
    assert {:ok, receipt} = Receipt.new(@a, ["mix test"], :passed, clock)
    assert receipt.time == 1_234
    assert :ok = Receipt.validate(receipt, @a)
    assert {:error, :receipt_commit_mismatch} = Receipt.validate(receipt, @b)
    assert {:error, :verification_failed} = Receipt.validate(%{receipt | result: :failed}, @a)
    assert {:error, :invalid_receipt} = Receipt.validate(%{receipt | checks: [""]}, @a)
  end

  def system_time(time, :millisecond), do: time

  test "parses both backlink paths with CRLF delimiters or embedded LF bytes" do
    assert {:ok, {"C:/work tree", "C:/repo/.git"}} =
             Parser.backlink("C:/work tree\r\nC:/repo/.git\r\n", "C:/work tree")

    assert {:ok, {"/work\ntree", "/repo\npath/.git"}} =
             Parser.backlink("/work\ntree\n/repo\npath/.git\n", "/work\ntree")

    assert {:error, :invalid_git_output} = Parser.backlink("/one\npath", "/one\npath")
    assert {:error, :invalid_git_output} = Parser.backlink("/top\n", "/top")
    assert {:error, :invalid_git_output} = Parser.backlink("/top\r\n\r\n", "/top")
  end

  property "NUL porcelain preserves path bytes including spaces and line breaks" do
    check all(path <- string([?a..?z, ?\r, ?\n, ?\t, ?\s, ?\\], min_length: 1, max_length: 400)) do
      assert {:ok, [%{path: ^path, head: @a, detached: true}]} =
               Parser.worktrees("worktree " <> path <> <<0>> <> "HEAD " <> @a <> "\0detached\0\0")

      assert {:ok, :dirty} = Parser.status("? " <> path <> <<0>>)
    end
  end

  test "line porcelain handles CRLF and long Windows paths" do
    path = "C:/work trees/" <> String.duplicate("segment/", 42) <> "issue"
    raw = "worktree #{path}\r\nHEAD #{@a}\r\nbranch refs/heads/main\r\n\r\n"

    assert {:ok, [%{path: ^path, head: @a, branch: "refs/heads/main"}]} = Parser.worktrees(raw)
    assert {:ok, @a} = Parser.oid(@a <> "\r\n")
    assert {:ok, :clean} = Parser.status("")
    assert {:error, :invalid_git_output} = Parser.status("? missing NUL")

    assert {:error, :invalid_git_output} =
             Parser.status("2 R. N... 100644 100644 100644 #{@a} #{@b} R100 new\0")

    assert {:error, :invalid_git_output} = Parser.worktrees("warning only\r\n")
    assert {:error, :invalid_git_output} = Parser.oid(@a <> "\nextra")
  end
end
