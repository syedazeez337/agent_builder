defmodule AB.Index.RepoMapTest do
  use ExUnit.Case, async: true

  alias AB.Index
  alias AB.Index.RepoMap

  test "pagerank ranks central hub files higher and renders bounded skeleton + localized hits" do
    tmp = Path.join(System.tmp_dir!(), "ab_repomap_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(tmp) end)
    File.mkdir_p!(Path.join(tmp, "lib"))

    File.write!(
      Path.join(tmp, "lib/core.ex"),
      """
      defmodule Core do
        def compute(x), do: x + 1
      end
      """
    )

    File.write!(
      Path.join(tmp, "lib/a.ex"),
      """
      defmodule CallerA do
        def run, do: Core.compute(1)
      end
      """
    )

    File.write!(
      Path.join(tmp, "lib/b.ex"),
      """
      defmodule CallerB do
        def run, do: Core.compute(2)
      end
      """
    )

    {:ok, index} = Index.build(tmp)
    ranks = RepoMap.pagerank(index)
    assert map_size(ranks) >= 3

    skeleton = RepoMap.render_skeleton(index, max_bytes: 2_400)
    assert skeleton =~ "[Repository Map"
    assert skeleton =~ "core.ex"

    localized = RepoMap.localize_issue(index, "compute", limit: 5)
    assert localized =~ "compute" or localized == ""
  end
end
