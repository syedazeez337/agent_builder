defmodule AB.Web.ExplorerLiveTest do
  use ExUnit.Case, async: false

  alias AB.Web.Explorer.{Visualizations, Workspace}
  alias AB.Web.{ExplorerLive, LiveHarness, VisualizationsLive}

  setup do
    Workspace.reset()

    tmp =
      Path.join(
        System.tmp_dir!(),
        "ab_web_explorer_#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(Path.join(tmp, "lib"))
    File.mkdir_p!(Path.join(tmp, "test"))

    File.write!(Path.join(tmp, "lib/macros.ex"), """
    defmodule Fixture.Elixir.Macros do
      defmacro twice(value), do: quote(do: 2 * unquote(value))
    end
    """)

    File.write!(Path.join(tmp, "lib/walk.ex"), """
    defmodule Fixture.Elixir.Walk do
      @moduledoc "Walker module."
      use GenServer
      import Fixture.Elixir.Macros

      def sum([]), do: 0
      def sum([head | tail]), do: twice(head) + sum(tail)

      @doc "Computes the quuxchecksum."
      @spec checksum([integer()]) :: integer()
      def checksum(values) do
        sum(values)
      end
    end
    """)

    File.write!(Path.join(tmp, "test/walk_test.exs"), """
    defmodule Fixture.Elixir.WalkTest do
      def test_checksum, do: Fixture.Elixir.Walk.checksum([1, 2])
    end
    """)

    {:ok, repo} = Workspace.add_repo("fixture", tmp, name: "fixture", respect_gitignore: false)

    on_exit(fn ->
      Workspace.reset()
      File.rm_rf(tmp)
    end)

    {:ok, repo: repo}
  end

  test "Rung 23: ExplorerLive resolves search, source highlighting, folding, and component viewer with accessibility" do
    view = LiveHarness.mount(ExplorerLive)
    html = LiveHarness.html(view)
    assert html =~ "lib/walk.ex"
    assert html =~ "tok-keyword"
    LiveHarness.assert_accessible!(view)

    # Fuzzy file finder
    view = LiveHarness.event(view, "fuzzy_filter", %{"query" => "mac"})
    assert LiveHarness.html(view) =~ "lib/macros.ex"
    refute LiveHarness.html(view) =~ "test/walk_test.exs"

    # Full-text search for benchmark doc term "quuxchecksum"
    view = LiveHarness.event(view, "search", %{"query" => "quuxchecksum"})
    assert LiveHarness.html(view) =~ "Fixture.Elixir.Walk.checksum/1"

    # Select component -> components viewer shows docs, specs, callees, referencing tests, viz link
    view =
      LiveHarness.event(view, "select_component", %{"id" => "Fixture.Elixir.Walk.checksum/1"})

    comp_html = LiveHarness.html(view)
    assert comp_html =~ "Computes the quuxchecksum."
    assert comp_html =~ "Fixture.Elixir.Walk.sum/1"
    assert comp_html =~ "Fixture.Elixir.WalkTest.test_checksum/0"
    assert comp_html =~ "/explorer/visualizations?view=call_graph"
    LiveHarness.assert_accessible!(view)

    # Switch back to source and toggle fold
    view = LiveHarness.event(view, "switch_mode", %{"mode" => "source"})
    view = LiveHarness.event(view, "toggle_fold", %{"line" => "1"})
    assert LiveHarness.html(view) =~ "fold-toggle"

    # #127: Switch to linear walkthrough + interactive call trace
    view = LiveHarness.event(view, "switch_mode", %{"mode" => "walkthrough"})
    wt_html = LiveHarness.html(view)
    assert wt_html =~ "Linear Walkthrough:"
    assert wt_html =~ "Export Walkthrough Markdown"
    assert wt_html =~ "Interactive Call Trace"
    assert wt_html =~ "Step 1 of"
    LiveHarness.assert_accessible!(view)

    view = LiveHarness.event(view, "trace_step", %{"step" => "1"})
    assert LiveHarness.html(view) =~ "Step 2 of"
  end

  test "Rung 24: all 7 visualizations render deterministic SVG and link back to components viewer",
       %{repo: repo} do
    # Verify Visualizations.build/3 deterministically on every view kind
    for kind <- [
          :call_graph,
          :module_deps,
          :supervision_static,
          :supervision_live,
          :impact,
          :churn_treemap,
          :diff_context
        ] do
      opts = [
        focus: "Fixture.Elixir.Walk.sum/1",
        churn: %{"lib/walk.ex" => 5, "lib/macros.ex" => 2},
        diff:
          "--- a/lib/walk.ex\n+++ b/lib/walk.ex\n@@ -1,1 +1,1 @@\n+def checksum(v), do: sum(v)"
      ]

      assert {:ok, v1} = Visualizations.build(repo.index, kind, opts)
      assert {:ok, v2} = Visualizations.build(repo.index, kind, opts)
      assert v1.svg =~ "<svg"
      assert v1.svg == v2.svg, "Non-deterministic SVG output for #{kind}"
    end

    # Mount VisualizationsLive and verify interactive switching, SVG export, and links
    view = LiveHarness.mount(VisualizationsLive)
    html = LiveHarness.html(view)
    assert html =~ "<svg"
    assert html =~ "Export SVG"
    assert html =~ "/explorer?component="
    LiveHarness.assert_accessible!(view)

    view = LiveHarness.event(view, "select_view", %{"view" => "supervision_live"})
    assert LiveHarness.html(view) =~ "Live BEAM Supervision Tree"

    view = LiveHarness.event(view, "select_view", %{"view" => "impact"})
    assert LiveHarness.html(view) =~ "Impact View"

    view = LiveHarness.event(view, "select_view", %{"view" => "churn_treemap"})
    assert LiveHarness.html(view) =~ "Git Churn Heatmap"
  end
end
