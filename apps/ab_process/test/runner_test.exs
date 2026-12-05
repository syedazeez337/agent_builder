defmodule AB.Process.RunnerTest do
  use ExUnit.Case, async: false

  alias AB.Process, as: Runner
  alias AB.Platform.Executable
  alias AB.Process.TestFixture

  @moduletag :native_process

  setup_all do
    if AB.Platform.os_family() == :windows and System.get_env("AB_PROCESS_TEST_BACKEND") == "warm" do
      TestFixture.configure_process_app(windows_backend: :warm)
      assert {:ok, session} = AB.Process.Guardian.session()
      assert {:ok, %{warm: _}} = AB.Process.Launcher.session(session)
    end

    :ok
  end

  test "streams merged output and reports the actual exit status" do
    job = start("IO.write(\"notice\\r\\ntail\"); System.halt(7)")
    assert Runner.next(job) == {:ok, {:line, "notice"}}
    assert Runner.next(job) == {:ok, {:line, "tail"}}
    assert Runner.next(job) == {:ok, {:exit, 7}}
  end

  test "streams stderr output" do
    job = start(~S|IO.puts(:stderr, "notice")|)
    assert Runner.next(job) == {:ok, {:line, "notice"}}
    assert Runner.next(job) == {:ok, {:exit, 0}}
  end

  test "preserves argument boundaries, Unicode, empty values and stdin EOF" do
    expected = ["", "spaces & % !", "雪", "literal\\\"quote", "trailing\\", "two\nlines"]
    data = <<0xEF, 0, 1, 128, 255, 10>>

    code = """
    :ok = :io.setopts(:standard_io, encoding: :latin1)
    payload = IO.binread(:stdio, :eof)
    true = is_binary(payload)
    IO.binwrite(JSON.encode!([System.argv(), Base.encode64(payload)]))
    """

    job = start(code, [format: :json_lines], expected, data)
    assert Runner.next(job) == {:ok, {:json, [expected, Base.encode64(data)]}}
    assert Runner.next(job) == {:ok, {:exit, 0}}
  end

  @tag :tmp_dir
  test "launches paths with spaces, Unicode and shell metacharacters", %{tmp_dir: root} do
    if AB.Platform.os_family() == :windows do
      path = Path.join(root, "é & (%PATH%!) ^ fixture.cmd")

      File.write!(
        path,
        "@echo off\r\nif not \"%~1\"==\"mode-raw\" exit /b 21\r\necho windows\r\n"
      )

      assert {:ok, executable} = Executable.resolve(path)
      assert {:ok, launch} = Executable.prepare(executable, ["mode-raw"], "")
      assert {:ok, job} = Runner.start(launch)
      assert Runner.next(job, 12_000) == {:ok, {:line, "windows"}}
      assert Runner.next(job, 12_000) == {:ok, {:exit, 0}}
    else
      path = Path.join(root, "é & $(literal) fixture")
      File.write!(path, "#!/usr/bin/env bash\nprintf '%s\\n' \"$1\"\n")
      File.chmod!(path, 0o700)
      assert {:ok, executable} = Executable.resolve(path)
      assert {:ok, launch} = Executable.prepare(executable, ["unix & $(literal)"], "")
      assert {:ok, job} = Runner.start(launch)
      assert Runner.next(job, 12_000) == {:ok, {:line, "unix & $(literal)"}}
      assert Runner.next(job, 12_000) == {:ok, {:exit, 0}}
    end
  end

  test "passes launch environment overrides to the target" do
    base =
      fixture("""
      :ok = :io.setopts(:standard_io, encoding: :unicode)
      IO.write(System.fetch_env!("AB_PROCESS_FIXTURE"))
      """)

    assert {:ok, job} = Runner.start(%{base | env: [{"AB_PROCESS_FIXTURE", "雪 & %PATH%"}]})
    assert Runner.next(job) == {:ok, {:line, "雪 & %PATH%"}}
    assert Runner.next(job) == {:ok, {:exit, 0}}
  end

  test "stdin can be written incrementally and half-closed" do
    job =
      start(
        """
        :ok = :io.setopts(:standard_io, encoding: :latin1)
        IO.puts("ready")
        payload = IO.binread(:stdio, :eof)
        true = is_binary(payload)
        IO.binwrite(payload)
        """,
        stdin: :open
      )

    assert Runner.next(job) == {:ok, {:line, "ready"}}
    assert Runner.write(job, <<0xEF, "first">>) == :ok
    assert Runner.write(job, " second") == :ok
    assert Runner.close_stdin(job) == :ok
    assert Runner.write(job, "!") == {:error, :stdin_closed}
    assert Runner.next(job) == {:ok, {:line, <<0xEF, "first second">>}}
    assert Runner.next(job) == {:ok, {:exit, 0}}
  end

  test "write returns :ok when a target exits immediately after reading the bytes" do
    for _ <- 1..5 do
      job =
        start(
          """
          :ok = :io.setopts(:standard_io, encoding: :latin1)
          IO.puts("ready")
          "quit" = IO.binread(:stdio, 4)
          System.halt(0)
          """,
          stdin: :open
        )

      assert Runner.next(job, 12_000) == {:ok, {:line, "ready"}}
      assert Runner.write(job, "quit") == :ok
      assert Runner.next(job, 12_000) == {:ok, {:exit, 0}}
    end
  end

  test "malformed JSON is a tagged failure and never returned as an event" do
    job = start(~S|IO.puts(~s({"value":null})); IO.puts("nope")|, format: :json_lines)
    assert Runner.next(job) == {:ok, {:json, %{"value" => nil}}}
    assert Runner.next(job) == {:error, :invalid_json}
  end

  @tag :tmp_dir
  test "a target that closes stdin can still write output and exit normally", %{tmp_dir: root} do
    for payload <- [:binary.copy("x", 512 * 1024), <<0xEF>>] do
      {listener, number} = TestFixture.listen()
      assert {:ok, job} = Runner.start(close_stdin_fixture(root, number), stdin: :open)
      assert {:ok, control} = :gen_tcp.accept(listener, 8_000)
      :gen_tcp.close(listener)

      assert Runner.next(job, 8_000) == {:ok, {:line, "ready"}}
      assert Runner.write(job, payload) == {:error, :stdin_closed}
      assert :ok = :gen_tcp.send(control, "go\n")
      assert Runner.next(job) == {:ok, {:line, "done"}}
      assert Runner.next(job) == {:ok, {:exit, 0}}
      :gen_tcp.close(control)
    end
  end

  test "an output flood trips the byte limit" do
    job = start(~S|IO.binwrite(:binary.copy("x", 800_000))|, max_output_bytes: 4096)
    assert Runner.next(job) == {:error, :output_limit}
  end

  test "an unterminated line trips the line limit" do
    job = start(~S|IO.write("123456789")|, max_line_bytes: 8)
    assert Runner.next(job) == {:error, :line_limit}
  end

  test "a receive timeout allows the next read, while the run deadline cancels the job" do
    job =
      start(
        """
        IO.puts("ready")
        receive do
        after
          30_000 -> System.halt(99)
        end
        """,
        stdin: :open,
        timeout: 4_000
      )

    assert Runner.next(job) == {:ok, {:line, "ready"}}
    assert Runner.next(job, 10) == {:error, :receive_timeout}
    assert Runner.next(job, 10_000) == {:error, :timeout}
  end

  @tag native_process: false
  test "validation rejects invalid options and forged launch fields" do
    base = fixture(~S|IO.puts("unused")|)
    assert Runner.start(:invalid) == {:error, :invalid_launch}
    assert Runner.start(%{base | args: ["bad\0arg"]}) == {:error, :invalid_launch}
    assert Runner.start(%{base | env: [{"bad=key", "x"}]}) == {:error, :invalid_launch}
    assert Runner.start(%{base | executable: "relative"}) == {:error, :invalid_launch}
    assert Runner.start(base, timeout: 0) == {:error, :invalid_options}
    assert Runner.start(base, unexpected: true) == {:error, :invalid_options}
  end

  test "an unavailable executable returns a spawn error" do
    launch = %{
      fixture("")
      | executable: Path.expand("missing executable.exe"),
        stdin: :binary.copy(<<0xEF>>, 512 * 1024)
    }

    assert {:ok, job} = Runner.start(launch)
    assert Runner.next(job) == {:error, :spawn_failed}
  end

  test "an early exit preserves output and status while large stdin is unread" do
    data = :binary.copy(<<0xEF, 0xBB, 0xBF, 0>>, 128 * 1024)
    output = <<0xEF, 0xBB, 0xBF, 0, 255, 10>>

    code =
      ":ok = :io.setopts(:standard_io, encoding: :latin1); IO.binwrite(#{inspect(output, binaries: :as_binaries)}); System.halt(2)"

    job = start(code, [format: :bytes], [], data)
    assert read_bytes(job, "", byte_size(output)) == {output, 2}
  end

  test "initial input can wait more than two seconds for the child to read" do
    {listener, number} = TestFixture.listen()
    payload = :binary.copy(<<0xEF, 0, 255, 3>>, 128 * 1024)

    code =
      ":ok = :io.setopts(:standard_io, encoding: :latin1)\n" <>
        TestFixture.heartbeat(number, "reader") <>
        "\nIO.puts(byte_size(IO.binread(:stdio, :eof)))"

    job = start(code, [timeout: 20_000], [], payload)
    {"reader", _, connection} = TestFixture.accept(listener, ["reader"])
    assert Runner.next(job, 2_200) == {:error, :receive_timeout}
    assert :ok = :gen_tcp.send(connection, "read\n")
    assert Runner.next(job, 8_000) == {:ok, {:line, "524288"}}
    assert Runner.next(job) == {:ok, {:exit, 0}}
  end

  if AB.Platform.os_family() == :windows do
    test "Windows cleanup verifies process identities across lookup and taskkill races" do
      exe =
        Path.join(System.get_env("SystemRoot"), "System32/WindowsPowerShell/v1.0/powershell.exe")

      script = Path.join(__DIR__, "support/windows_helper_checks.ps1")
      helper = :ab_process |> :code.priv_dir() |> List.to_string() |> Path.join("process.ps1")

      flags = [
        "-NoProfile",
        "-NonInteractive",
        "-ExecutionPolicy",
        "Bypass",
        "-File",
        script,
        helper
      ]

      {:ok, executable} = Executable.resolve(exe)
      {:ok, launch} = Executable.prepare(executable, flags, "")
      port = TestFixture.port(launch, [:stderr_to_stdout])
      assert_receive {^port, {:exit_status, 0}}, 45_000
    end
  else
    @tag :tmp_dir
    test "Unix helper locking, lease cursors, controller cleanup and minimal env overrides", %{
      tmp_dir: root
    } do
      {:ok, bash} = TestFixture.unix_helper_shell()
      script = Path.join(__DIR__, "support/unix_helper_checks.sh")
      helper = :ab_process |> :code.priv_dir() |> List.to_string() |> Path.join("process.sh")
      flags = ["--noprofile", "--norc", script, helper, root]
      {:ok, launch} = Executable.prepare(bash, flags, "")
      port = TestFixture.port(launch, [:stderr_to_stdout])
      assert_receive {^port, {:exit_status, 0}}, 45_000
    end

    test "a Unix child can reopen stdin by path" do
      {:ok, executable} = Executable.resolve("cat")
      {:ok, launch} = Executable.prepare(executable, ["/dev/stdin"], "from stdin\n")
      assert {:ok, job} = Runner.start(launch)
      assert Runner.next(job) == {:ok, {:line, "from stdin"}}
      assert Runner.next(job) == {:ok, {:exit, 0}}
    end

    test "Unix targets inherit default SIGPIPE so pipelines like yes | head -n 1 exit 0" do
      {:ok, bash} = Executable.resolve("bash")

      cases = [
        {"yes | head -n 1", "y"},
        {"while true; do printf 'line\\n'; done | head -n 1", "line"},
        {"trap -p PIPE; printf 'ok\\n'", "ok"}
      ]

      for {script, expected} <- cases do
        {:ok, launch} = Executable.prepare(bash, ["--noprofile", "--norc", "-c", script], "")
        assert {:ok, job} = Runner.start(launch, max_output_bytes: 4096, timeout: 8_000)
        assert Runner.next(job, 8_000) == {:ok, {:line, expected}}
        assert Runner.next(job, 8_000) == {:ok, {:exit, 0}}
      end
    end

    @tag :tmp_dir
    test "Unix launch env overrides like PERL5OPT and UID work with and without '=' paths", %{
      tmp_dir: root
    } do
      env = [{"PERL5OPT", "-MNoSuchModule"}, {"UID", "fixture"}]

      body = """
      #!/usr/bin/env bash
      printf '%s\\n' "$PERL5OPT"
      printenv UID
      """

      plain = Path.join(root, "plain.sh")
      File.write!(plain, body)
      File.chmod!(plain, 0o700)
      {:ok, plain_exec} = Executable.resolve(plain)
      {:ok, base} = Executable.prepare(plain_exec, [], "")
      launch = %{base | env: env}
      assert {:ok, job} = Runner.start(launch, timeout: 8_000)
      assert Runner.next(job, 8_000) == {:ok, {:line, "-MNoSuchModule"}}
      assert Runner.next(job, 8_000) == {:ok, {:line, "fixture"}}
      assert Runner.next(job, 8_000) == {:ok, {:exit, 0}}

      # An executable path containing '=' bypasses direct env argv[0] parsing,
      # exercising env+nice on Linux and the Perl wrapper on macOS.
      script = Path.join(root, "perl=fallback.sh")
      File.write!(script, body)
      File.chmod!(script, 0o700)
      {:ok, fallback_exec} = Executable.resolve(script)
      {:ok, fallback_base} = Executable.prepare(fallback_exec, [], "")
      fallback_launch = %{fallback_base | env: env}
      assert {:ok, job} = Runner.start(fallback_launch, timeout: 8_000)
      assert Runner.next(job, 8_000) == {:ok, {:line, "-MNoSuchModule"}}
      assert Runner.next(job, 8_000) == {:ok, {:line, "fixture"}}
      assert Runner.next(job, 8_000) == {:ok, {:exit, 0}}
    end
  end

  test "cancellation ends the worker and releases its slot" do
    job = start(~S|IO.puts("ready"); IO.binread(:stdio, :eof)|, stdin: :open)
    assert Runner.next(job) == {:ok, {:line, "ready"}}
    assert Runner.cancel(job) == :ok
    assert Runner.next(job, 12_000) == {:error, :cancelled}
    assert Runner.next(job) == {:error, :closed}
  end

  defp start(code, opts \\ [], args \\ [], input \\ "") do
    assert {:ok, job} = Runner.start(fixture(code, args, input), opts)
    job
  end

  defp fixture(code, args \\ [], input \\ ""), do: TestFixture.elixir(code, args, input)

  defp close_stdin_fixture(root, number) do
    {program, args} =
      if AB.Platform.os_family() == :windows do
        exe =
          Path.join(
            System.get_env("SystemRoot"),
            "System32/WindowsPowerShell/v1.0/powershell.exe"
          )

        script = Path.join(__DIR__, "support/close_stdin.ps1")

        {exe,
         ["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", script, number]}
      else
        script = Path.join(root, "close-stdin.sh")

        File.write!(script, """
        exec 3<>"/dev/tcp/127.0.0.1/$1" || exit 2
        exec 0<&-
        printf 'ready\\n'
        IFS= read -r -t 10 -u 3 go && [[ $go == go ]] || exit 3
        printf 'done\\n'
        """)

        {"bash", [script, number]}
      end

    {:ok, executable} = Executable.resolve(program)
    {:ok, launch} = Executable.prepare(executable, args, "")
    launch
  end

  defp read_bytes(job, acc, bound) do
    case Runner.next(job) do
      {:ok, {:data, bytes}} when byte_size(acc) + byte_size(bytes) <= bound ->
        read_bytes(job, acc <> bytes, bound)

      {:ok, {:exit, status}} ->
        {acc, status}

      other ->
        flunk("unexpected byte-stream event #{inspect(other)}")
    end
  end
end
