defmodule AB.Bench.SourceTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AB.Bench.{Source, Workspace}
  alias AB.Platform.Files.Adapter

  @tag :tmp_dir
  property "portable nested paths preserve UTF-8 and LF or CRLF bytes", %{tmp_dir: root} do
    check all(
            name <- string(:alphanumeric, min_length: 1, max_length: 12),
            ending <- member_of(["\n", "\r\n"]),
            max_runs: 15
          ) do
      relative = "code samples/é_#{name}.ex"
      source = "first" <> ending <> "# élixir" <> ending
      assert :ok = Workspace.write(root, [{relative, source}])
      assert Source.open_file(root, relative) == {:ok, source}
      assert Source.open_file(root, "code samples/../" <> relative) == {:ok, source}
    end
  end

  @tag :tmp_dir
  test "rejects traversal, missing files, binary source, and oversized files", %{tmp_dir: root} do
    assert {:error, :outside_root} = Source.open_file(root, "../escape.ex")
    assert {:error, :outside_root} = Source.open_file(root, Path.join(root, "absolute.ex"))
    assert {:error, :enoent} = Source.open_file(root, "missing.ex")
    assert :ok = File.mkdir(Path.join(root, "folder"))
    assert {:error, :source_not_regular} = Source.open_file(root, "folder")

    assert :ok =
             Workspace.write(root, [
               {"empty.ex", ""},
               {"binary.ex", <<0, 255>>},
               {"big.ex", String.duplicate("x", 1_048_577)}
             ])

    assert {:ok, ""} = Source.open_file(root, "empty.ex")
    assert {:error, :invalid_source} = Source.open_file(root, "binary.ex")
    assert {:error, :source_too_large} = Source.open_file(root, "big.ex")
  end

  @tag :tmp_dir
  test "a full disk leaves no published partial file", %{tmp_dir: root} do
    adapter = %Adapter{write: fn _device, _bytes -> {:error, :enospc} end}
    assert {:error, :enospc} = Workspace.write(root, [{"source.ex", "source"}], adapter: adapter)
    assert File.ls!(root) == []
    assert :ok = Workspace.write(root, [{"source.ex", "source"}])
    assert File.read!(Path.join(root, "source.ex")) == "source"
  end

  @tag :tmp_dir
  test "fixture publication retries a simulated Windows sharing violation", %{tmp_dir: root} do
    owner = self()

    adapter = %Adapter{
      os_family: fn -> :windows end,
      rename: fn source, destination ->
        case Process.put(:sharing_violation_seen, true) do
          nil -> {:error, :ebusy}
          true -> File.rename(source, destination)
        end
      end,
      sleep: fn delay -> send(owner, {:backoff, delay}) end
    }

    assert :ok = Workspace.write(root, [{"source.ex", "source"}], adapter: adapter)
    assert_received {:backoff, 10}
    refute_received {:backoff, _}
    assert File.read!(Path.join(root, "source.ex")) == "source"
  end

  @tag :tmp_dir
  test "Workspace caches directory creation and retries Windows locks with injected adapter", %{
    tmp_dir: root
  } do
    owner = self()

    adapter = %Adapter{
      os_family: fn -> :windows end,
      sleep: fn delay -> send(owner, {:backoff, delay}) end
    }

    mkdir = fn path ->
      case Process.put(:mkdir_seen, true) do
        nil -> {:error, :ebusy}
        true -> File.mkdir(path)
      end
    end

    assert {:ok, workspace} = Workspace.create(root, adapter: adapter, mkdir: mkdir)
    assert_received {:backoff, 10}
    refute_received {:backoff, _}

    mkdir_p = fn dir ->
      send(owner, {:mkdir_p, dir})

      case Process.put({:mkdir_p_seen, dir}, true) do
        nil -> {:error, :ebusy}
        true -> File.mkdir_p(dir)
      end
    end

    files = [{"lib/a.ex", "a"}, {"lib/b.ex", "b"}, {"lib/c.ex", "c"}]
    assert :ok = Workspace.write(workspace, files, adapter: adapter, mkdir_p: mkdir_p)

    lib_dir = Path.join(workspace, "lib")
    assert_received {:mkdir_p, ^lib_dir}
    assert_received {:mkdir_p, ^lib_dir}
    refute_received {:mkdir_p, _}
    assert_received {:backoff, 10}
    refute_received {:backoff, _}

    fixture = %{
      rename: %{
        change: %{kind: :renamed, from: "lib/a.ex", to: "lib/d.ex"},
        source: "d"
      }
    }

    rename_adapter = %{
      adapter
      | remove: fn path ->
          if String.ends_with?(path, "a.ex") and Process.put(:rm_seen, true) == nil do
            {:error, :eacces}
          else
            File.rm(path)
          end
        end
    }

    assert :ok = Workspace.rename(workspace, fixture, adapter: rename_adapter)
    assert_received {:backoff, 10}
    refute_received {:backoff, _}
    refute File.exists?(Path.join(workspace, "lib/a.ex"))
    assert File.read!(Path.join(workspace, "lib/d.ex")) == "d"

    rm_rf = fn path ->
      case Process.put(:rm_rf_seen, true) do
        nil -> {:error, :ebusy, path}
        true -> File.rm_rf(path)
      end
    end

    assert :ok = Workspace.remove(workspace, adapter: adapter, rm_rf: rm_rf)
    assert_received {:backoff, 10}
    refute_received {:backoff, _}
    refute File.exists?(workspace)
  end
end
