defmodule AB.Platform.TelemetryTest do
  use ExUnit.Case, async: true

  @moduletag capture_log: true

  alias AB.Platform.Executable
  alias AB.Platform.Executable.Adapter, as: ExecutableAdapter
  alias AB.Platform.Files
  alias AB.Platform.Files.Adapter

  @publish [:ab, :platform, :files, :publish]
  @retry [:ab, :platform, :files, :retry]
  @read [:ab, :platform, :files, :read]
  @cleanup_failed [:ab, :platform, :files, :cleanup_failed]
  @resolve [:ab, :platform, :executable, :resolve]
  @prepare [:ab, :platform, :executable, :prepare]
  @executable_retry [:ab, :platform, :executable, :retry]

  setup do
    id = make_ref()
    events = [@publish, @retry, @read, @cleanup_failed, @resolve, @prepare, @executable_retry]
    :ok = :telemetry.attach_many(id, events, &__MODULE__.relay_event/4, self())

    on_exit(fn -> :telemetry.detach(id) end)
  end

  @tag :tmp_dir
  test "publication reports its outcome without paths or payloads", %{tmp_dir: root} do
    path = Path.join(root, "private")
    assert {:ok, ^path} = Files.write_new(path, "private bytes")
    assert_received {@publish, %{duration: duration}, %{operation: :new, outcome: :ok} = metadata}
    assert duration >= 0
    assert metadata == %{operation: :new, outcome: :ok}

    assert {:error, :eexist} = Files.write_new(path, "different bytes")

    assert_received {@publish, %{duration: _},
                     %{operation: :new, outcome: :error, reason: :eexist}}

    assert {:ok, ^path} = Files.write(path, "replacement")
    assert_received {@publish, %{duration: _}, %{operation: :replace, outcome: :ok} = metadata}
    assert metadata == %{operation: :replace, outcome: :ok}

    assert {:ok, "replacement"} = Files.read(path)
    assert_received {@read, %{duration: _}, metadata}
    assert metadata == %{operation: :read, outcome: :ok}
  end

  @tag :tmp_dir
  test "retry events report only the attempt, delay, operation and error", %{tmp_dir: root} do
    adapter =
      struct(Adapter,
        os_family: fn -> :windows end,
        read: fn _ -> {:error, :eacces} end,
        sleep: fn _ -> :ok end
      )

    assert {:error, :eacces} = Files.read(Path.join(root, "locked"), adapter: adapter, retries: 1)
    assert_received {@retry, %{attempt: 1, delay_ms: 10}, metadata}
    assert metadata == %{operation: :read, reason: :eacces, os: :windows}
    assert_received {@read, %{duration: _}, %{operation: :read, outcome: :error, reason: :eacces}}
    refute_received {@retry, _, _}
  end

  @tag :tmp_dir
  test "a terminal cleanup error is visible after a successful publication", %{tmp_dir: root} do
    path = Path.join(root, "published")
    adapter = struct(Adapter, remove: fn _ -> {:error, :eacces} end)

    assert {:ok, ^path} = Files.write_new(path, "complete", adapter: adapter, retries: 0)
    assert File.read!(path) == "complete"
    assert_received {@cleanup_failed, %{count: 1}, %{operation: :new, reason: :eacces}}
    assert_received {@publish, %{duration: _}, %{operation: :new, outcome: :ok}}
  end

  @tag :tmp_dir
  test "file publication reports retries for each safe stage operation", %{tmp_dir: root} do
    operations = [:destination_stat, :stage_open, :replace, :new, :stage_cleanup]

    for operation <- operations do
      send(self(), {:locked, operation})
    end

    adapter =
      struct(Adapter,
        os_family: fn -> :windows end,
        sleep: fn _ -> :ok end,
        lstat: fn path -> fail_once(:destination_stat, fn -> File.lstat(path) end) end,
        open: fn path, options ->
          fail_once(:stage_open, fn -> :file.open(path, options) end)
        end,
        rename: fn staged, target ->
          fail_once(:replace, fn -> File.rename(staged, target) end)
        end,
        link: fn staged, target ->
          fail_once(:new, fn -> File.ln(staged, target) end)
        end,
        remove: fn path ->
          fail_once(:stage_cleanup, fn -> File.rm(path) end)
        end
      )

    replacement = Path.join(root, "replacement")
    immutable = Path.join(root, "immutable")
    assert {:ok, ^replacement} = Files.write(replacement, "replacement", adapter: adapter)
    assert {:ok, ^immutable} = Files.write_new(immutable, "immutable", adapter: adapter)

    for operation <- operations do
      assert_received {@retry, %{attempt: 1, delay_ms: 10},
                       %{operation: ^operation, os: :windows, reason: :ebusy}}
    end

    refute_received {@retry, _, _}
    refute_received {@cleanup_failed, _, _}
  end

  test "executable resolution reports a result without the program or search path" do
    assert {:error, :enoent} = Executable.resolve("private_program", path: "")
    assert_received {@resolve, %{duration: duration}, metadata}
    assert duration >= 0
    assert metadata == %{outcome: :error, reason: :enoent}
  end

  @tag :tmp_dir
  test "native and batch launches report their kind without launch inputs", %{tmp_dir: root} do
    native = Path.join(root, "private.exe")
    batch = Path.join(root, "private.cmd")
    cmd = Path.join([root, "System32", "cmd.exe"])
    File.mkdir_p!(Path.dirname(cmd))

    for file <- [native, batch, cmd], do: File.write!(file, "")

    adapter =
      struct(ExecutableAdapter,
        os_family: fn -> :windows end,
        get_env: fn
          "SystemRoot" -> root
          _ -> nil
        end
      )

    for {path, kind} <- [{native, :native}, {batch, :batch}] do
      assert {:ok, executable} = Executable.resolve(path, adapter: adapter)
      assert_received {@resolve, %{duration: duration}, resolve_metadata}
      assert duration >= 0
      assert resolve_metadata == %{outcome: :ok, kind: kind}

      assert {:ok, _} =
               Executable.prepare(executable, ["flag"], "private bytes", adapter: adapter)

      assert_received {@prepare, %{duration: duration}, prepare_metadata}
      assert duration >= 0
      assert prepare_metadata == %{outcome: :ok, kind: kind}
    end

    assert {:ok, executable} = Executable.resolve(batch, adapter: adapter)

    assert {:error, :unsafe_batch_argument} =
             Executable.prepare(executable, ["private argument"], "private bytes",
               adapter: adapter
             )

    assert_received {@prepare, %{duration: _}, prepare_metadata}
    assert prepare_metadata == %{outcome: :error, reason: :unsafe_batch_argument}

    oversized = String.duplicate("x", 8_192)

    assert {:error, :batch_command_too_long} =
             Executable.prepare(executable, [oversized], "", adapter: adapter)

    assert_received {@prepare, %{duration: _}, prepare_metadata}
    assert prepare_metadata == %{outcome: :error, reason: :batch_command_too_long}

    missing_interpreter = struct(adapter, get_env: fn _ -> nil end)

    assert {:error, :batch_adapter_unavailable} =
             Executable.prepare(executable, [], "", adapter: missing_interpreter)

    assert_received {@prepare, %{duration: _}, prepare_metadata}
    assert prepare_metadata == %{outcome: :error, reason: :batch_adapter_unavailable}
  end

  @tag :tmp_dir
  test "executable lookup reports a recovered stat lock without the candidate", %{tmp_dir: root} do
    path = Path.join(root, "private.exe")
    File.write!(path, "")
    send(self(), {:locked, :stat})

    adapter =
      struct(ExecutableAdapter,
        os_family: fn -> :windows end,
        stat: fn candidate -> fail_once(:stat, fn -> File.stat(candidate) end) end,
        sleep: fn _ -> :ok end
      )

    assert {:ok, _} = Executable.resolve(path, adapter: adapter)
    assert_received {@executable_retry, %{attempt: 1, delay_ms: 10}, metadata}
    assert metadata == %{os: :windows, operation: :resolve, reason: :ebusy}
  end

  defp fail_once(operation, action) do
    receive do
      {:locked, ^operation} -> {:error, :ebusy}
    after
      0 -> action.()
    end
  end

  @doc false
  def relay_event(event, measurements, metadata, receiver) do
    if receiver == self(), do: send(receiver, {event, measurements, metadata})
  end
end
