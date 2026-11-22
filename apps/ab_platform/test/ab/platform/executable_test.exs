defmodule AB.Platform.ExecutableTest do
  use ExUnit.Case, async: true

  alias AB.Platform.Executable
  alias AB.Platform.Executable.Adapter
  alias AB.Platform

  @tag :tmp_dir
  test "finds native executables in varied paths and prepares exact argv and stdin", %{
    tmp_dir: root
  } do
    input = :binary.copy("中\r\n& | %PATH% \"quoted\"\n", 1_024)
    args = ["a b", "é中", ~S(a&b|c%PATH%!^"\$)]
    suffix = if Platform.os_family() == :windows, do: ".exe", else: ""

    for directory <- ["normal", "with space", "é中", "x & (%NAME%!) ^ $ ' ;"] do
      location = Path.join(root, directory)
      File.mkdir!(location)
      name = "tool & notes"
      path = executable_fixture(location, name <> suffix)
      search_path = if Platform.os_family() == :windows, do: ~s("#{location}"), else: location
      opts = [path: search_path, pathext: ".CMD;.EXE"]

      assert {:ok, executable} = Executable.resolve(name, opts)
      assert executable.path == path
      assert executable.kind == :native
      assert {:ok, launch} = Executable.prepare(executable, args, input)

      expected_path =
        if Platform.os_family() == :windows, do: String.replace(path, "/", "\\"), else: path

      assert launch.executable == expected_path
      assert launch.args == args
      assert launch.env == []
      assert launch.stdin == input
      refute inspect(launch) =~ "%PATH%"
    end
  end

  @tag :tmp_dir
  test "rejects malformed names, missing programs and directories", %{tmp_dir: root} do
    opts = [path: root, pathext: ".EXE"]

    for name <- ["", "tool\0name", <<255>>, nil] do
      assert {:error, :invalid_program} = Executable.resolve(name, opts)
    end

    assert {:error, :enoent} = Executable.resolve("missing", opts)
    for name <- ["folder", "folder.exe"], do: File.mkdir!(Path.join(root, name))
    assert {:error, :enoent} = Executable.resolve("folder", opts)
    assert {:error, :invalid_options} = Executable.resolve("folder", path: nil)
    assert {:error, :invalid_options} = Executable.resolve("folder", path_ext: ".EXE")
    assert {:error, :invalid_options} = Executable.resolve("folder", %{path: root})
  end

  @tag :tmp_dir
  test "explicit paths skip PATH and native launch rejects invalid argv", %{tmp_dir: root} do
    suffix = if Platform.os_family() == :windows, do: ".exe", else: ""
    path = executable_fixture(root, "direct" <> suffix)
    assert {:ok, executable} = Executable.resolve(path, path: "")
    assert executable.path == path
    assert {:error, :invalid_arguments} = Executable.prepare(executable, ["a\0b"], "")
    assert {:error, :invalid_arguments} = Executable.prepare(executable, ["ok" | :bad], "")
    assert {:error, :invalid_stdin} = Executable.prepare(executable, [], [:bad])
    assert {:error, :invalid_options} = Executable.prepare(executable, [], "", adaptr: %{})
    assert {:error, :invalid_program} = Executable.resolve(Path.join(root, "direct/."))
    assert {:error, :invalid_program} = Executable.resolve(Path.join(root, "direct") <> "/")

    for path <- ["tool.exe", "./tool.exe", nil] do
      assert {:error, :invalid_program} =
               Executable.prepare(%Executable{path: path, kind: :native}, [], "")
    end
  end

  @tag :tmp_dir
  test "Windows lookup expands dotted names but rejects unsupported extensions", %{tmp_dir: root} do
    expected = executable_fixture(root, "python3.12.exe")
    executable_fixture(root, "tool.vbs")
    adapter = struct(Adapter, os_family: fn -> :windows end)
    opts = [path: root, pathext: ".VBS;.EXE", adapter: adapter]

    assert {:ok, %{path: ^expected, kind: :native}} = Executable.resolve("python3.12", opts)
    assert {:error, :unsupported_extension} = Executable.resolve("tool.vbs", opts)
  end

  @tag :tmp_dir
  test "Windows lookup reads partial quotes and padding and defaults empty PATHEXT", %{
    tmp_dir: root
  } do
    parent = Path.join(root, "Program Space; with semicolon")
    bin = Path.join(parent, "bin")
    File.mkdir_p!(bin)
    expected = executable_fixture(bin, "tool.exe")

    adapter =
      struct(Adapter,
        os_family: fn -> :windows end,
        get_env: fn "PATHEXT" -> "" end
      )

    for path <- [
          " \"#{parent}\"/bin ; #{root}/other",
          "#{root}/\"Program Space; with semicolon\"/bin"
        ] do
      assert {:ok, %{path: ^expected, kind: :native}} =
               Executable.resolve("tool", path: path, adapter: adapter)
    end

    assert {:error, :enoent} =
             Executable.resolve("tool", path: "#{root}/other;\"#{bin}", adapter: adapter)

    assert {:error, :invalid_path} =
             Executable.resolve("NUL.exe", path: root, adapter: adapter)
  end

  @tag :tmp_dir
  test "bare lookups on an absolute PATH do not read the working directory", %{tmp_dir: root} do
    suffix = if Platform.os_family() == :windows, do: ".exe", else: ""
    expected = executable_fixture(root, "tool" <> suffix)
    supervisor = start_supervised!(Task.Supervisor)

    task =
      Task.Supervisor.async_nolink(supervisor, fn ->
        receive do
          :resolve -> Executable.resolve("tool", path: root, pathext: ".EXE")
        after
          5_000 -> {:error, :timeout}
        end
      end)

    session = :trace.session_create(:ab_platform_executable_lookup, self(), [])
    pid = task.pid

    try do
      :trace.function(session, {File, :cwd, 0}, true, [])
      :trace.process(session, pid, true, [:call])
      send(pid, :resolve)
      assert {:ok, %{path: ^expected}} = Task.await(task)
      delivered = :trace.delivered(session, pid)
      assert_receive {:trace_delivered, ^pid, ^delivered}
      refute_received {:trace, ^pid, :call, {File, :cwd, []}}
    after
      :trace.session_destroy(session)
    end
  end

  @tag :tmp_dir
  test "Windows lookup retries a preferred executable before using fallback candidates", %{
    tmp_dir: root
  } do
    preferred = executable_fixture(root, "tool.exe")
    executable_fixture(root, "tool.cmd")
    send(self(), {:stat_error, :eacces})
    send(self(), {:stat_error, :ebusy})
    caller = self()

    adapter =
      struct(Adapter,
        os_family: fn -> :windows end,
        stat: fn
          ^preferred ->
            receive do
              {:stat_error, reason} -> {:error, reason}
            after
              0 -> File.stat(preferred)
            end

          _ ->
            flunk("skipped the preferred executable before retrying it")
        end,
        sleep: fn delay -> send(caller, {:delay, delay}) end
      )

    assert {:ok, %{path: ^preferred, kind: :native}} =
             Executable.resolve("tool", path: root, pathext: ".CMD;.EXE", adapter: adapter)

    assert_received {:delay, first}
    assert_received {:delay, second}
    assert [first, second] == [10, 20]
    refute_received {:delay, _}
  end

  @tag :tmp_dir
  test "batch preparation reports an absent or persistently locked interpreter", %{tmp_dir: root} do
    executable = %Executable{path: Path.join(root, "tool.cmd"), kind: :batch}
    windows = struct(Adapter, os_family: fn -> :windows end, get_env: fn "SystemRoot" -> nil end)

    assert {:error, :batch_adapter_unavailable} =
             Executable.prepare(executable, [], "", adapter: windows)

    cmd = Path.join([root, "System32", "cmd.exe"])
    caller = self()

    locked =
      struct!(windows,
        get_env: fn "SystemRoot" -> root end,
        stat: fn ^cmd -> {:error, :eacces} end,
        sleep: fn delay -> send(caller, {:delay, delay}) end
      )

    assert {:error, :batch_adapter_unavailable} =
             Executable.prepare(executable, [], "", adapter: locked)

    delays =
      for _ <- 1..4 do
        assert_received {:delay, delay}
        delay
      end

    assert delays == [10, 20, 40, 80]
    refute_received {:delay, _}
  end

  if :os.type() |> elem(0) == :win32 do
    @tag :tmp_dir
    test "prefers a native exe across PATH and otherwise honors PATHEXT order", %{tmp_dir: root} do
      first = Path.join(root, "a; with space")
      second = Path.join(root, "b")
      File.mkdir!(first)
      File.mkdir!(second)
      batch = executable_fixture(first, "tool.bat")
      cmd = executable_fixture(first, "tool.cmd")
      exe = executable_fixture(second, "tool.exe")
      opts = [path: ~s("#{first}";#{second}), pathext: ".Bat;.CMD;.Exe"]

      assert {:ok, %{path: ^exe, kind: :native}} = Executable.resolve("tool", opts)
      assert {:ok, %{path: ^cmd, kind: :batch}} = Executable.resolve("tool.cmd", opts)

      assert {:ok, %{path: ^cmd, kind: :batch}} =
               Executable.resolve("tool", Keyword.put(opts, :pathext, ".CMD;.Bat"))

      assert {:ok, %{path: ^batch, kind: :batch}} =
               Executable.resolve("tool", Keyword.put(opts, :pathext, ".Bat;.CMD"))

      assert {:error, :unsupported_extension} = Executable.resolve("tool.vbs", opts)
    end

    @tag :tmp_dir
    test "the batch adapter uses fixed argv syntax and keeps text in stdin", %{tmp_dir: root} do
      script = executable_fixture(root, "é & (%NAME%!) ^ script.cmd")
      input = :binary.copy("%PATH% & | ^ ! \"中\"\r\n", 1_024)

      assert {:ok, executable} = Executable.resolve(script)
      assert {:ok, launch} = Executable.prepare(executable, ["--stdin", "mode-raw"], input)
      assert String.ends_with?(String.downcase(launch.executable), "\\system32\\cmd.exe")
      assert launch.args == ["/d", "/v:off", "/c", "%AB_PLATFORM_BATCH%", "--stdin", "mode-raw"]
      assert launch.env == [{"AB_PLATFORM_BATCH", ~s("#{String.replace(script, "/", "\\")}")}]
      assert launch.stdin == input

      for arg <- [
            "a b",
            "&",
            "|",
            "^",
            "%PATH%",
            "!",
            "\"x\"",
            "a\r\nb",
            "a(b)",
            "é",
            "a=b",
            "a,b"
          ] do
        assert {:error, :unsafe_batch_argument} = Executable.prepare(executable, [arg], "")
      end

      assert {:error, :batch_command_too_long} =
               Executable.prepare(executable, [:binary.copy("x", 8_200)], "")
    end

    for extension <- [".cmd", ".bat"] do
      @tag :tmp_dir
      @tag :windows_native_port
      @tag timeout: 45_000
      test "native #{extension} scripts receive exact flags and binary stdin", %{tmp_dir: root} do
        input = :binary.copy("%PATH% & | ^ ! \"中\"\r\n", 1_024) <> <<0, 255>>

        script =
          """
          @echo off
          if not "%~1"=="--stdin" exit /b 21
          if not "%~2"=="mode-raw" exit /b 22
          if not "%~3"=="" exit /b 23
          "%SystemRoot%\\System32\\WindowsPowerShell\\v1.0\\powershell.exe" -NoProfile -NonInteractive -Command "$reader = [IO.BinaryReader]::new([Console]::OpenStandardInput()); $bytes = $reader.ReadBytes(#{byte_size(input)}); [Console]::OpenStandardOutput().Write($bytes, 0, $bytes.Length)"
          exit /b %ERRORLEVEL%
          """
          |> String.replace("\n", "\r\n")

        batch = Path.join(root, "é & (%PATH%!) ^ script" <> unquote(extension))
        File.write!(batch, script)
        assert {:ok, executable} = Executable.resolve(batch)
        assert {:ok, launch} = Executable.prepare(executable, ["--stdin", "mode-raw"], input)
        assert {^input, 0} = run_batch(launch)
      end
    end

    defp run_batch(launch) do
      env = Enum.map(launch.env, fn {key, value} -> {to_charlist(key), to_charlist(value)} end)

      port =
        Port.open({:spawn_executable, launch.executable}, [
          :binary,
          :exit_status,
          :hide,
          :stderr_to_stdout,
          {:args, launch.args},
          {:env, env}
        ])

      try do
        assert Port.command(port, launch.stdin)
        deadline = System.monotonic_time(:millisecond) + 30_000

        case receive_output(port, [], deadline) do
          {:ok, output, status} ->
            {output, status}

          :timeout ->
            terminate_batch(port)
            flunk("batch test program did not exit")
        end
      after
        if Port.info(port), do: Port.close(port)
      end
    end

    defp receive_output(port, chunks, deadline) do
      remaining = max(deadline - System.monotonic_time(:millisecond), 0)

      receive do
        {^port, {:data, chunk}} when remaining > 0 ->
          receive_output(port, [chunk | chunks], deadline)

        {^port, {:exit_status, status}} ->
          {:ok, chunks |> Enum.reverse() |> IO.iodata_to_binary(), status}
      after
        remaining -> :timeout
      end
    end

    defp terminate_batch(port) do
      with {:os_pid, pid} <- Port.info(port, :os_pid),
           root when is_binary(root) <- System.get_env("SystemRoot") do
        taskkill = Path.join([root, "System32", "taskkill.exe"]) |> String.replace("/", "\\")

        killer =
          Port.open({:spawn_executable, taskkill}, [
            :binary,
            :exit_status,
            :hide,
            :stderr_to_stdout,
            {:args, ["/PID", Integer.to_string(pid), "/T", "/F"]}
          ])

        try do
          receive do
            {^killer, {:exit_status, _}} -> :ok
          after
            5_000 -> :timeout
          end
        after
          if Port.info(killer), do: Port.close(killer)
        end
      end
    end
  else
    @tag :tmp_dir
    test "Unix search skips files without execute bits and honors directory order", %{
      tmp_dir: root
    } do
      first = Path.join(root, "first")
      second = Path.join(root, "second")
      File.mkdir!(first)
      File.mkdir!(second)
      non_executable = Path.join(first, "tool")
      File.write!(non_executable, "")
      File.chmod!(non_executable, 0o644)
      path = executable_fixture(second, "tool")
      opts = [path: "#{first}:#{second}"]
      assert {:ok, %{path: ^path, kind: :native}} = Executable.resolve("tool", opts)
      File.chmod!(non_executable, 0o755)
      assert {:ok, %{path: ^non_executable, kind: :native}} = Executable.resolve("tool", opts)
    end
  end

  defp executable_fixture(dir, name) do
    path = Path.join(dir, name)
    File.write!(path, "")
    if Platform.os_family() != :windows, do: File.chmod!(path, 0o755)
    path
  end
end
