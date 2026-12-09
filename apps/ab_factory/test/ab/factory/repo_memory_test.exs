defmodule AB.Factory.RepoMemoryTest do
  use ExUnit.Case, async: true

  alias AB.Factory.{Proof, RepoMemory}

  test "promotes memory only when backed by passing Proof and renders deterministic base context" do
    tmp = Path.join(System.tmp_dir!(), "ab_repomem_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(tmp) end)

    passing = %Proof{
      issue_id: "1",
      head: "abc",
      entries: [
        %{kind: :exec, command: ["pytest"], exit_status: 0, output: "ok", duration_ms: 10}
      ]
    }

    failing = %Proof{
      issue_id: "2",
      head: "abc",
      entries: [
        %{kind: :exec, command: ["pytest"], exit_status: 1, output: "fail", duration_ms: 10}
      ]
    }

    assert {:error, :unverified_proof} =
             RepoMemory.promote(tmp, "microsoft/markitdown", %{"fast_test_cmd" => "bad"}, failing)

    assert {:ok, saved} =
             RepoMemory.promote(
               tmp,
               "microsoft/markitdown",
               %{
                 "fast_test_cmd" => "PYTHONPATH=packages/markitdown/src pytest -q {file}",
                 "source_to_tests" => %{"_rss_converter.py" => ["tests/test_rss.py"]}
               },
               passing
             )

    assert {:ok, loaded} = RepoMemory.load(tmp, "microsoft/markitdown")
    assert loaded == saved

    ctx = RepoMemory.render_context(loaded)
    assert ctx =~ "[Verified Repo Execution Profile]"
    assert ctx =~ "PYTHONPATH=packages/markitdown/src"
    assert ctx =~ "tests/test_rss.py"
  end
end
