defmodule AB.IndexTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AB.Index
  alias AB.Index.{BM25, Component, Edge, Ingest, Persistence, Store}
  alias AB.Index.Parser.Beam

  setup do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "ab_index_test_#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf(tmp) end)
    {:ok, root: tmp}
  end

  test "extracts BEAM components, behaviours, callbacks, structs, routes, schemas, SCCs, and impact",
       %{root: root} do
    File.mkdir_p!(Path.join(root, "apps/demo/lib"))
    File.mkdir_p!(Path.join(root, "apps/demo/test"))

    File.write!(Path.join(root, "apps/demo/lib/worker.ex"), """
    defmodule Demo.Worker do
      @moduledoc "A supervised worker."
      use GenServer
      @behaviour Demo.Contract

      defstruct [:id, :count]

      @doc "Starts the worker."
      @spec start_link(keyword()) :: {:ok, pid()}
      def start_link(opts \\\\ []), do: GenServer.start_link(__MODULE__, opts)

      def ping(x), do: pong(x)
      def pong(x), do: ping(x)

      def entry(x), do: ping(x)
    end
    """)

    File.write!(Path.join(root, "apps/demo/lib/contract.ex"), """
    defmodule Demo.Contract do
      @callback handle(term()) :: :ok
    end
    """)

    File.write!(Path.join(root, "apps/demo/lib/router.ex"), """
    defmodule Demo.Router do
      scope "/" do
        get("/health", HealthController, :index)
        live("/explorer", ExplorerLive, :index)
      end
    end
    """)

    File.write!(Path.join(root, "apps/demo/lib/user.ex"), """
    defmodule Demo.User do
      schema "users" do
        field(:email, :string)
      end
    end
    """)

    File.write!(Path.join(root, "apps/demo/test/worker_test.exs"), """
    defmodule Demo.WorkerTest do
      def test_entry, do: Demo.Worker.entry(1)
    end
    """)

    {:ok, idx} = Index.build(root)
    on_exit(fn -> Index.close(idx) end)

    assert {:ok, %Component{kind: :gen_server, behaviours: ["Demo.Contract"], app: "demo"}} =
             Index.get_component(idx, "Demo.Worker")

    assert {:ok, %Component{kind: :struct}} = Index.get_component(idx, "%Demo.Worker{}")

    assert {:ok, %Component{kind: :function, doc: "Starts the worker."}} =
             Index.get_component(idx, "Demo.Worker.start_link/0")

    assert {:ok, %Component{kind: :function}} =
             Index.get_component(idx, "Demo.Worker.start_link/1")

    assert {:ok, %Component{kind: :callback}} =
             Index.get_component(idx, "Demo.Contract.@callback:handle/1")

    assert {:ok, %Component{kind: :route}} =
             Index.get_component(idx, "Demo.Router.route:live:/explorer")

    assert {:ok, %Component{kind: :schema}} =
             Index.get_component(idx, "Demo.User.schema:users")

    # Mutual recursion collapsed into one SCC
    sccs = Index.sccs(idx)
    assert ["Demo.Worker.ping/1", "Demo.Worker.pong/1"] in sccs

    # Impact analysis finds transitive callers
    impacted = Index.impact(idx, "Demo.Worker.pong/1")
    assert "Demo.Worker.ping/1" in impacted
    assert "Demo.Worker.entry/1" in impacted
    assert "Demo.WorkerTest.test_entry/0" in impacted

    # Referencing tests
    tests = Index.referencing_tests(idx, "Demo.Worker.entry/1")
    assert Enum.any?(tests, &(&1.id == "Demo.WorkerTest.test_entry/0"))

    # BM25 search with filters
    hits = Index.search(idx, "supervised worker", app: "demo", kind: :gen_server)
    assert [%{component: %Component{id: "Demo.Worker"}} | _] = hits
  end

  test "W9 & W11: skips binary, minified, gitignored, and malformed files without crashing", %{
    root: root
  } do
    File.write!(Path.join(root, ".gitignore"), "ignored_dir/\n*.gen.ex\n")
    File.mkdir_p!(Path.join(root, "ignored_dir"))
    File.mkdir_p!(Path.join(root, "lib"))

    File.write!(Path.join(root, "ignored_dir/skip.ex"), "defmodule Skip do end\n")
    File.write!(Path.join(root, "lib/foo.gen.ex"), "defmodule GenSkip do end\n")
    File.write!(Path.join(root, "lib/bin.ex"), <<0, 1, 2, 255, 254>>)
    File.write!(Path.join(root, "lib/minified.ex"), String.duplicate("a", 5000))
    File.write!(Path.join(root, "lib/broken.ex"), "defmodule Broken do def oops(")

    File.write!(
      Path.join(root, "lib/crlf.ex"),
      "defmodule Good.CRLF do\r\n  def ok, do: :ok\r\nend\r\n"
    )

    {:ok, idx} = Index.build(root)
    on_exit(fn -> Index.close(idx) end)

    assert {:ok, %Component{id: "Good.CRLF.ok/0"}} = Index.get_component(idx, "Good.CRLF.ok/0")
    assert :error = Index.get_component(idx, "Skip")
    assert :error = Index.get_component(idx, "GenSkip")
    assert :error = Index.get_component(idx, "Broken")
  end

  test "W1 & W10: persistence round-trip, corrupt manifest rejection, and supervised Store crash recovery",
       %{root: root} do
    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, "lib/a.ex"), "defmodule Alpha do def run, do: :ok end\n")

    persist_dir = Path.join(root, ".ab_index")
    {:ok, idx} = Index.build(root, persist_dir: persist_dir)
    Index.close(idx)

    assert {:ok, loaded} = Persistence.load(persist_dir)
    assert Map.has_key?(loaded.files, "lib/a.ex")

    # Corrupt manifest returns error instead of crashing
    File.write!(Path.join(persist_dir, "manifest.json"), "{not-json")
    assert {:error, :corrupt_manifest} = Persistence.load(persist_dir)

    # Supervised Store crash & restart (W1)
    repo_id = "repo-#{System.unique_integer([:positive])}"
    {:ok, pid} = Store.ensure_started(repo_id, root)
    {:ok, got} = Store.get(repo_id)
    assert {:ok, _} = Index.get_component(got, "Alpha.run/0")

    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 2_000

    # Wait for supervisor restart by polling Registry via GenServer call
    {:ok, restarted} = wait_for_store(repo_id, 50)
    assert {:ok, _} = Index.get_component(restarted, "Alpha.run/0")

    DynamicSupervisor.terminate_child(
      AB.Index.StoreSupervisor,
      GenServer.whereis(Store.via(repo_id))
    )
  end

  test "merges external LSP components and edges with provenance", %{root: root} do
    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, "lib/a.ex"), "defmodule Alpha do def run, do: :ok end\n")

    {:ok, idx} = Index.build(root)

    ext_comp = %Component{
      id: "py:app.handle/1",
      name: "handle",
      module: "app",
      arity: 1,
      kind: :function,
      callable?: true,
      language: :other,
      path: "py/app.py",
      start_line: 1,
      end_line: 5,
      source: {:lsp, "pyright"}
    }

    ext_edge = %Edge{
      from: "py:app.handle/1",
      to: "Alpha.run/0",
      kind: :call,
      confidence: :medium,
      source: {:lsp, "pyright"}
    }

    {:ok, merged} = Index.merge_external(idx, [ext_comp], [ext_edge])
    on_exit(fn -> Index.close(merged) end)

    assert {:ok, %Component{source: {:lsp, "pyright"}}} =
             Index.get_component(merged, "py:app.handle/1")
  end

  test "inspects compiled BEAM bytecode via AB.Index.Parser.Beam" do
    beam_path = :code.which(AB.Index.Component) |> List.to_string()
    assert {:ok, info} = Beam.inspect_beam(beam_path)
    assert info.module == "AB.Index.Component"
    assert "AB.Index.Component.callable_id/4" in info.exports
  end

  property "BM25 search finds every indexed identifier token" do
    check all(
            ident <-
              StreamData.string(:alphanumeric, min_length: 4, max_length: 16)
              |> StreamData.filter(&Regex.match?(~r/^[a-zA-Z][a-zA-Z0-9]+$/, &1))
          ) do
      comp = %Component{
        id: "Prop.#{ident}/0",
        name: ident,
        module: "Prop",
        arity: 0,
        kind: :function,
        callable?: true,
        language: :elixir,
        path: "lib/prop.ex",
        start_line: 1,
        end_line: 2,
        source_text: "def #{ident}, do: :ok"
      }

      bm25 = BM25.build([comp])
      hits = BM25.search(bm25, ident)
      assert Enum.any?(hits, fn {id, score} -> id == comp.id and score > 0.0 end)
    end
  end

  test "Ingest.text_binary?/1 rejects NUL bytes and invalid UTF-8" do
    assert Ingest.text_binary?("hello world\n")
    refute Ingest.text_binary?(<<0, 1, 2>>)
    refute Ingest.text_binary?(<<0xFF, 0xFE>>)
  end

  defp wait_for_store(_repo_id, 0), do: {:error, :timeout}

  defp wait_for_store(repo_id, attempts) do
    case GenServer.whereis(Store.via(repo_id)) do
      nil ->
        receive do
        after
          20 -> wait_for_store(repo_id, attempts - 1)
        end

      _pid ->
        Store.get(repo_id)
    end
  end
end
