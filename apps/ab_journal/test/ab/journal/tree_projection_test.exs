defmodule AB.Journal.TreeProjectionTest do
  use ExUnit.Case, async: true

  alias AB.Journal.TreeProjection

  test "appends linear nodes, forks from ancestor with epitaph, and preserves audit lineage" do
    {tree, n1} = TreeProjection.new() |> TreeProjection.append(turn: 1, git_tree_oid: "aaa")
    {tree, n2} = TreeProjection.append(tree, turn: 2, git_tree_oid: "bbb")
    {tree, _n3} = TreeProjection.append(tree, turn: 3, git_tree_oid: "ccc")

    assert {:ok, tree, f1} =
             TreeProjection.fork(tree, n2.node_id, "retry-1",
               epitaph: "Branch main failed test_rss; try Atom fallback"
             )

    assert f1.parent_id == n2.node_id
    assert f1.git_tree_oid == "bbb"
    assert TreeProjection.branches(tree) == ["main", "retry-1"]

    lineage = TreeProjection.lineage(tree, "retry-1")
    assert Enum.map(lineage, & &1.node_id) == [n1.node_id, n2.node_id, f1.node_id]
    assert List.last(lineage).epitaph =~ "Atom fallback"
  end
end
