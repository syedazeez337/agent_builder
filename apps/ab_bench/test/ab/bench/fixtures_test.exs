defmodule AB.Bench.FixturesTest do
  use ExUnit.Case, async: true

  alias AB.Bench.{Fixtures, Targets, Workspace}

  @elixir_symbol ~r/\A[A-Z][A-Za-z0-9_.]*\.[a-z_][a-z0-9_]*\/\d+\z/
  @erlang_symbol ~r/\A[a-z_][a-z0-9_]*:[a-z_][a-z0-9_]*\/\d+\z/

  @tag :tmp_dir
  test "fixtures contain parseable plain source and apply real module and filename renames", %{
    tmp_dir: root
  } do
    mixes = %{"elixir" => [".ex"], "erlang" => [".erl"], "mixed" => [".erl", ".ex"]}

    for fixture <- Fixtures.accuracy() do
      dir = Path.join(root, fixture.name)
      assert :ok = Workspace.write(dir, fixture.files)

      assert Enum.sort(Enum.uniq(for {path, _} <- fixture.files, do: Path.extname(path))) ==
               mixes[fixture.name]

      for {path, source} <- fixture.files do
        assert {:ok, %{type: :regular}} = File.lstat(Path.join(dir, path))
        assert File.read!(Path.join(dir, path)) == IO.iodata_to_binary(source)
        assert_parses(dir, path)
      end

      change = fixture.rename.change
      assert change.kind == :renamed
      assert :ok = Workspace.rename(dir, fixture)
      refute File.exists?(Path.join(dir, change.from))
      assert File.read!(Path.join(dir, change.to)) == fixture.rename.source
      assert_parses(dir, change.to)

      new = Enum.find(fixture.after, &(&1.name == "new-symbol-present"))
      old = Enum.find(fixture.before, &(&1.name == "old-symbol-present"))
      assert new.expected == [new.query.input]
      assert old.expected == [old.query.input]
      assert Enum.any?(fixture.before, &(&1.query == new.query and &1.expected == []))
      assert Enum.any?(fixture.after, &(&1.query == old.query and &1.expected == []))

      for queries <- [fixture.before, fixture.after] do
        names = Enum.map(queries, & &1.name)
        assert Enum.uniq(names) == names

        for %{expected: expected} <- queries, symbol <- expected do
          assert callable_symbol?(symbol), "expected callable symbol, got #{inspect(symbol)}"
        end
      end

      assert Enum.any?(fixture.before, &(&1.name == "old-symbol-callees" and &1.expected != []))

      assert Enum.any?(
               fixture.after,
               &(&1.name == "old-symbol-callees-removed" and &1.expected == [])
             )

      assert Enum.any?(
               fixture.before,
               &(&1.name == "cross-file-caller-before" and &1.expected == [old.query.input])
             )

      assert Enum.any?(
               fixture.after,
               &(&1.name == "cross-file-caller-after" and &1.expected == [])
             )

      if fixture.name in ["elixir", "erlang"] do
        assert Enum.any?(
                 fixture.before,
                 &(&1.query.kind == :dynamic_callers and &1.expected != [])
               )
      end
    end
  end

  test "scaling has no duplicate paths and the source-open input has exactly 10000 lines" do
    assert %{index: %{files: 2_000}, open_file: %{lines: 10_000}} = Targets.all()
    files = Enum.to_list(Fixtures.scale_files())
    {path, source} = Fixtures.open_sample()
    assert {^path, ^source} = hd(files)
    assert length(:binary.matches(source, "\n")) == 10_000
    assert length(files) == 2_000

    assert map_size(Map.new(files, fn {name, bytes} -> {String.downcase(name), bytes} end)) ==
             2_000

    assert Enum.count(files, fn {name, _} -> Path.extname(name) == ".erl" end) == 999
    assert {:ok, _} = Code.string_to_quoted(source)
  end

  test "scale probes cover every generated Erlang and Elixir file for even and odd counts" do
    for count <- [3, 4, 5, 2_000, 2_001] do
      files = Enum.to_list(Fixtures.scale_files(count))
      assert length(files) == count
      paths = MapSet.new(files, &elem(&1, 0))
      basenames = MapSet.new(paths, &Path.basename/1)

      probes = Fixtures.scale_probes(count)
      assert length(probes) == count
      names = Enum.map(probes, & &1.name)
      assert Enum.uniq(names) == names

      symbols = Enum.flat_map(probes, & &1.expected)
      assert Enum.all?(symbols, &callable_symbol?/1)
      assert "Bench.Scale.OpenSample.rows/1" in symbols

      erl_symbols = Enum.filter(symbols, &String.contains?(&1, ":"))
      ex_symbols = Enum.filter(symbols, &String.starts_with?(&1, "Bench.Scale.Mod"))
      assert erl_symbols != []
      assert ex_symbols != []

      for erl_symbol <- erl_symbols do
        [erl_mod, "run/1"] = String.split(erl_symbol, ":")
        assert MapSet.member?(basenames, "#{erl_mod}.erl")
      end

      for ex_symbol <- ex_symbols do
        assert "Bench.Scale.Mod" <> ex_num = String.trim_trailing(ex_symbol, ".run/1")
        assert MapSet.member?(basenames, "mod_#{ex_num}.ex")
      end

      probed_dirs =
        symbols
        |> Enum.map(&scale_probe_dir/1)
        |> MapSet.new()

      file_dirs =
        files
        |> Enum.map(fn {path, _} -> Path.dirname(path) end)
        |> MapSet.new()

      assert probed_dirs == file_dirs

      if count >= 2_000 do
        assert MapSet.size(probed_dirs) == 41
        assert MapSet.member?(probed_dirs, "lib/group_7")
        assert MapSet.member?(probed_dirs, "src/group_7")
      end
    end
  end

  @tag :tmp_dir
  test "a fresh workspace is independent of abandoned fixture files", %{tmp_dir: parent} do
    assert {:ok, abandoned} = Workspace.create(parent)
    assert :ok = Workspace.write(abandoned, [{"lib/sample.ex", "partial"}])
    assert {:ok, fresh} = Workspace.create(parent)
    assert abandoned != fresh
    assert File.ls!(fresh) == []
    assert :ok = Workspace.write(fresh, [{"lib/sample.ex", "complete"}])
    assert :ok = Workspace.remove(fresh)
    assert File.read!(Path.join(abandoned, "lib/sample.ex")) == "partial"
  end

  defp callable_symbol?(symbol) do
    symbol =~ @elixir_symbol or symbol =~ @erlang_symbol
  end

  defp scale_probe_dir("Bench.Scale.OpenSample.rows/1"), do: "lib"

  defp scale_probe_dir(symbol) do
    if String.contains?(symbol, ":") do
      ["bench_scale_" <> num, "run/1"] = String.split(symbol, ":")
      "src/group_#{rem(div(String.to_integer(num), 2), 20)}"
    else
      "Bench.Scale.Mod" <> num = String.trim_trailing(symbol, ".run/1")
      "lib/group_#{rem(div(String.to_integer(num), 2), 20)}"
    end
  end

  defp assert_parses(root, relative) do
    path = Path.join(root, relative)

    case Path.extname(relative) do
      ".ex" ->
        assert {:ok, _} = Code.string_to_quoted(File.read!(path))

      ".erl" ->
        assert {:ok, forms} = :epp.parse_file(to_charlist(path), [], [])
        refute Enum.any?(forms, &match?({:error, _}, &1))
        assert Enum.any?(forms, &match?({:attribute, _, :module, _}, &1))
    end
  end
end
