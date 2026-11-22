defmodule AB.Platform.FilesTest do
  use ExUnit.Case, async: true
  @moduletag capture_log: true

  alias AB.Platform.Files
  alias AB.Platform.Files.Adapter

  @tag :tmp_dir
  test "staged writes and reads round-trip bytes through varied paths", %{tmp_dir: root} do
    for name <- ["plain", "with space", "é中", "notes & (%NAME%!) ^ $ ' ;"],
        data <- ["", "hello\n", "line one\r\nline two\r\n", <<0, 255, 13, 10>>] do
      path = Path.join(root, name)
      assert {:ok, ^path} = Files.write(path, [data])
      assert {:ok, ^data} = Files.read(path)
      assert File.read!(path) == data
    end

    assert Enum.sort(Enum.map(File.ls!(root), &String.normalize(&1, :nfc))) ==
             Enum.sort(["plain", "with space", "é中", "notes & (%NAME%!) ^ $ ' ;"])
  end

  @tag :tmp_dir
  test "publication rejects an existing directory before opening a stage", %{
    tmp_dir: root
  } do
    path = Path.join(root, "directory")
    File.mkdir!(path)
    File.write!(Path.join(path, "keep.txt"), "keep")

    adapter =
      struct(Adapter,
        open: fn _, _ -> flunk("cannot stage a write to a directory") end,
        sleep: fn _ -> flunk("a directory error is permanent") end
      )

    assert {:error, :eisdir} = Files.write(path, "replacement", adapter: adapter)
    assert {:error, :eisdir} = Files.write_new(path, "replacement", adapter: adapter)
    assert File.read!(Path.join(path, "keep.txt")) == "keep"
    assert File.ls!(root) == ["directory"]
  end

  test "publication rejects native filesystem roots without probing them" do
    roots =
      if AB.Platform.os_family() == :windows,
        do: ["c:/", "//example.invalid/share"],
        else: ["/"]

    adapter =
      struct(Adapter,
        lstat: fn _ -> flunk("cannot inspect a filesystem root") end,
        open: fn _, _ -> flunk("cannot stage a write to a filesystem root") end
      )

    for root <- roots do
      assert {:error, :eisdir} = Files.write(root, "replacement", adapter: adapter)
      assert {:error, :eisdir} = Files.write_new(root, "replacement", adapter: adapter)
    end
  end

  @tag :tmp_dir
  test "retries when a writer publishes after the first missing read", %{tmp_dir: root} do
    path = Path.join(root, "published")

    adapter =
      struct(Adapter,
        sleep: fn 10 ->
          assert {:ok, ^path} = Files.write(path, "published")
          :ok
        end
      )

    assert {:ok, "published"} = Files.read(path, retries: 1, adapter: adapter)
  end

  @tag :tmp_dir
  test "Windows reads retry sharing violations with exponential backoff", %{tmp_dir: root} do
    path = Path.join(root, "locked")

    for result <- [{:error, :eacces}, {:error, :ebusy}, {:ok, "released"}] do
      send(self(), {:read_result, result})
    end

    adapter =
      struct(Adapter,
        os_family: fn -> :windows end,
        read: fn ^path ->
          receive do
            {:read_result, result} -> result
          after
            0 -> flunk("unexpected read")
          end
        end,
        sleep: fn delay ->
          send(self(), {:backoff, delay})
          :ok
        end
      )

    assert {:ok, "released"} = Files.read(path, adapter: adapter)

    for expected <- [10, 20] do
      assert_received {:backoff, observed}
      assert observed == expected
    end

    refute_received {:backoff, _}
  end

  @tag :tmp_dir
  test "Windows backoff caps each delay and returns the error when exhausted", %{tmp_dir: root} do
    adapter =
      struct(Adapter,
        os_family: fn -> :windows end,
        read: fn _ -> {:error, :ebusy} end,
        sleep: fn delay ->
          send(self(), {:backoff, delay})
          :ok
        end
      )

    assert {:error, :ebusy} =
             Files.read(Path.join(root, "locked"), adapter: adapter, retries: 3, delay_ms: 200)

    for expected <- [200, 250, 250] do
      assert_received {:backoff, observed}
      assert observed == expected
    end

    refute_received {:backoff, _}
  end

  @tag :tmp_dir
  test "Unix permission errors return immediately", %{tmp_dir: root} do
    adapter =
      struct(Adapter,
        os_family: fn -> :linux end,
        read: fn _ -> {:error, :eacces} end,
        sleep: fn _ -> flunk("permission errors should not be retried on Unix") end
      )

    assert {:error, :eacces} = Files.read(Path.join(root, "denied"), adapter: adapter, retries: 2)
  end

  @tag :tmp_dir
  test "optional-file probes can disable the Windows missing-file delay", %{tmp_dir: root} do
    adapter = %Adapter{
      os_family: fn -> :windows end,
      sleep: fn _ -> flunk("retries: 0 must return the first result") end
    }

    assert {:error, :enoent} =
             Files.read(Path.join(root, "optional"), adapter: adapter, retries: 0)
  end

  @tag :tmp_dir
  test "Windows publication retries the commit of the same flushed stage", %{tmp_dir: root} do
    path = Path.join(root, "locked")
    File.write!(path, "old")
    send(self(), :block_rename)

    adapter =
      struct(Adapter,
        os_family: fn -> :windows end,
        rename: fn staged, ^path ->
          assert File.read!(staged) == "new"

          receive do
            :block_rename ->
              send(self(), {:first_stage, staged})
              {:error, :eacces}
          after
            0 ->
              assert_received {:first_stage, ^staged}
              File.rename(staged, path)
          end
        end,
        sleep: fn 10 ->
          assert File.read!(path) == "old"
          :ok
        end
      )

    assert {:ok, ^path} = Files.write(path, "new", adapter: adapter)
    assert File.read!(path) == "new"
    assert File.ls!(root) == ["locked"]
  end

  @tag :tmp_dir
  test "an immutable publication retries a Windows lock before the file becomes visible", %{
    tmp_dir: root
  } do
    path = Path.join(root, "immutable")
    send(self(), :block_link)

    adapter =
      struct(Adapter,
        os_family: fn -> :windows end,
        link: fn staged, ^path ->
          receive do
            :block_link -> {:error, :ebusy}
          after
            0 -> File.ln(staged, path)
          end
        end,
        sleep: fn 10 ->
          refute File.exists?(path)
          :ok
        end
      )

    assert {:ok, ^path} = Files.write_new(path, "complete", adapter: adapter)
    assert File.read!(path) == "complete"
    assert File.ls!(root) == ["immutable"]
  end

  @tag :tmp_dir
  test "unsupported hard links leave the destination and directory untouched", %{tmp_dir: root} do
    path = Path.join(root, "immutable")

    for {os, reason} <- [windows: :enotsup, windows: :einval, linux: :eopnotsupp, linux: :eperm] do
      adapter =
        struct(Adapter,
          os_family: fn -> os end,
          link: fn staged, ^path ->
            assert File.read!(staged) == "new"
            {:error, reason}
          end,
          chmod: fn _, _ -> :ok end,
          sleep: fn _ -> flunk("unsupported hard links should not be retried") end
        )

      assert {:error, {:hard_links_unavailable, ^reason}} =
               Files.write_new(path, "new", adapter: adapter)

      refute File.exists?(path)
      assert File.ls!(root) == []
    end
  end

  @tag :tmp_dir
  test "a Windows lock at destination stat or stage open is retried before writing", %{
    tmp_dir: root
  } do
    path = Path.join(root, "locked")
    send(self(), :block_stat)
    send(self(), :block_open)

    adapter =
      struct(Adapter,
        os_family: fn -> :windows end,
        lstat: fn ^path ->
          receive do
            :block_stat -> {:error, :eacces}
          after
            0 -> File.lstat(path)
          end
        end,
        open: fn staged, modes ->
          receive do
            :block_open -> {:error, :ebusy}
          after
            0 -> :file.open(staged, modes)
          end
        end,
        sleep: fn delay ->
          send(self(), {:backoff, delay})
          :ok
        end
      )

    assert {:ok, ^path} = Files.write(path, "new", adapter: adapter)
    assert File.read!(path) == "new"
    assert_received {:backoff, 10}
    assert_received {:backoff, 10}
    refute_received {:backoff, _}
    refute_received :block_stat
    refute_received :block_open
  end

  @tag :tmp_dir
  test "write and sync failures close the stage and preserve the old destination", %{
    tmp_dir: root
  } do
    path = Path.join(root, "destination")
    File.write!(path, "old")

    for {stage, reason} <- [write: :enospc, sync: :eio, close: :eio] do
      hook =
        case stage do
          :write ->
            fn file, _ ->
              :ok = :file.write(file, "partial")
              {:error, reason}
            end

          :sync ->
            fn _ -> {:error, reason} end

          :close ->
            fn file ->
              :ok = :file.close(file)
              {:error, reason}
            end
        end

      adapter =
        struct(Adapter, [{stage, hook}, {:sleep, fn _ -> flunk("retry after #{stage}") end}])

      assert {:error, ^reason} = Files.write(path, "new", adapter: adapter)
      assert File.read!(path) == "old"
      assert File.ls!(root) == ["destination"]
    end
  end

  @tag :tmp_dir
  test "an exception closes the open stage before cleanup", %{tmp_dir: root} do
    path = Path.join(root, "destination")
    File.write!(path, "old")

    adapter =
      struct(Adapter,
        write: fn _, _ -> raise "injected staging failure" end,
        close: fn file ->
          assert :ok = :file.close(file)
          send(self(), :stage_closed)
          :ok
        end,
        remove: fn staged ->
          assert_received :stage_closed
          File.rm(staged)
        end
      )

    assert_raise RuntimeError, "injected staging failure", fn ->
      Files.write(path, "new", adapter: adapter)
    end

    assert File.read!(path) == "old"
    assert File.ls!(root) == ["destination"]
  end

  @tag :tmp_dir
  test "a private Unix stage is chmodded once when its final mode is already private", %{
    tmp_dir: root
  } do
    path = Path.join(root, "private")

    adapter =
      struct(Adapter,
        os_family: fn -> :linux end,
        chmod: fn staged, mode ->
          send(self(), {:chmod, staged, mode})
          :ok
        end
      )

    assert {:ok, ^path} = Files.write(path, "data", adapter: adapter)
    assert_received {:chmod, staged, 0o600}
    assert Path.dirname(staged) == root
    refute_received {:chmod, _, _}
  end

  @tag :tmp_dir
  test "missing parents, exhausted reads and malformed data return errors", %{tmp_dir: root} do
    path = Path.join(root, "missing/target")
    assert {:error, :enoent} = Files.write(path, "data")
    assert {:error, :enoent} = Files.write_new(path, "data")
    assert {:error, :enoent} = Files.read(path, retries: 2, delay_ms: 0)
    assert {:error, :invalid_data} = Files.write(Path.join(root, "target"), [256])
    assert {:error, :invalid_path} = Files.write("", "data")
    assert {:error, :invalid_options} = Files.read(path, retries: -1)
    assert {:error, :invalid_options} = Files.read(path, retries: 9)
    assert {:error, :invalid_options} = Files.read(path, delay_ms: 251)

    for opts <- [[retry: 0], [:retries], [{:retries, 0} | :invalid], nil] do
      assert {:error, :invalid_options} = Files.read(path, opts)
      assert {:error, :invalid_options} = Files.write(path, "data", opts)
      assert {:error, :invalid_options} = Files.write_new(path, "data", opts)
    end

    assert File.ls!(root) == []
  end

  @tag :tmp_dir
  test "concurrent readers see only complete payloads while the writer replaces the file", %{
    tmp_dir: root
  } do
    path = Path.join(root, "shared")
    old = :binary.copy(<<1>>, 16_384)
    new = :binary.copy(<<2>>, 32_768)
    assert {:ok, ^path} = Files.write(path, old)

    test = self()
    supervisor = start_supervised!(Task.Supervisor)

    writer =
      Task.Supervisor.async(supervisor, fn ->
        adapter = %Adapter{
          write: fn file, bytes ->
            :ok = :file.write(file, bytes)
            send(test, {:stage_ready, self()})

            receive do
              :publish -> :ok
            after
              5_000 -> flunk("timed out waiting to publish stage")
            end
          end,
          sleep: &yield_without_waiting/1
        }

        for bytes <- [new, old, new, old, new] do
          assert {:ok, ^path} = Files.write(path, bytes, adapter: adapter)
        end
      end)

    for _ <- 1..5 do
      assert_receive {:stage_ready, writer_pid}, 5_000
      assert writer_pid == writer.pid

      readers =
        for _ <- 1..3 do
          Task.Supervisor.async(supervisor, fn ->
            adapter = %Adapter{sleep: &yield_without_waiting/1}
            assert {:ok, bytes} = Files.read(path, adapter: adapter)
            assert bytes in [old, new]
            send(test, {:reader_ready, self()})

            receive do
              :read -> :ok
            after
              5_000 -> flunk("timed out waiting to read the replacement")
            end

            for _ <- 1..12 do
              case Files.read(path, adapter: adapter) do
                {:ok, bytes} -> assert bytes in [old, new]
                {:error, reason} -> assert reason in [:enoent, :eacces, :ebusy]
              end
            end
          end)
        end

      for %Task{pid: reader_pid} <- readers do
        assert_receive {:reader_ready, ^reader_pid}, 5_000
      end

      send(writer_pid, :publish)
      Enum.each(readers, &send(&1.pid, :read))
      Enum.each(readers, &Task.await(&1, 5_000))
    end

    Task.await(writer, 5_000)
    assert {:ok, ^new} = Files.read(path)
    assert File.ls!(root) == ["shared"]
  end

  defp yield_without_waiting(_delay) do
    :erlang.yield()
    :ok
  end

  @tag :tmp_dir
  test "immutable publication never replaces a competing writer", %{tmp_dir: root} do
    path = Path.join(root, "shared")
    payloads = Enum.map(1..8, &:binary.copy(<<&1>>, 32_768))

    results =
      payloads
      |> Task.async_stream(fn payload -> {payload, Files.write_new(path, payload)} end)
      |> Enum.map(fn {:ok, value} -> value end)

    assert [{winner, {:ok, ^path}}] = Enum.filter(results, &match?({_, {:ok, _}}, &1))
    assert Enum.count(results, &match?({_, {:error, :eexist}}, &1)) == 7
    assert {:ok, ^winner} = Files.read(path)
    assert File.ls!(root) == ["shared"]
  end

  if elem(:os.type(), 0) == :unix do
    @tag :tmp_dir
    test "replacements preserve Unix access bits and new files are private", %{tmp_dir: root} do
      existing = Path.join(root, "executable")
      File.write!(existing, "old")
      File.chmod!(existing, 0o751)
      assert {:ok, ^existing} = Files.write(existing, "new")
      assert Bitwise.band(File.stat!(existing).mode, 0o777) == 0o751

      for {write, name} <- [{&Files.write/2, "mutable"}, {&Files.write_new/2, "immutable"}] do
        new = Path.join(root, name)
        assert {:ok, ^new} = write.(new, "new")
        assert Bitwise.band(File.stat!(new).mode, 0o777) == 0o600
      end
    end
  end
end
