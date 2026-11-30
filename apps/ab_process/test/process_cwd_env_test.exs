defmodule AB.Process.CwdEnvTest do
  use ExUnit.Case, async: false

  alias AB.Platform.Path, as: PlatformPath
  alias AB.Process.{Admissions, TestFixture, Transport}

  setup do
    base =
      Path.join(System.tmp_dir!(), "ab-process-cwd-env-#{System.unique_integer([:positive])}")

    File.mkdir_p!(base)
    on_exit(fn -> File.rm_rf!(base) end)
    {:ok, base: base}
  end

  @tag :native_process
  test "runs a child in the requested working directory", %{base: base} do
    dir = Path.join(base, "child dir with spaces")
    File.mkdir_p!(dir)
    expected = File.cd!(dir, &File.cwd!/0)

    launch = TestFixture.elixir("IO.puts(File.cwd!())")
    assert {:ok, job} = AB.Process.start(launch, cwd: dir, timeout: 15_000)
    assert {:ok, {:line, actual}} = AB.Process.next(job, 10_000)
    assert {:ok, {:exit, 0}} = AB.Process.next(job, 10_000)
    assert {:ok, true} = PlatformPath.equal?(expected, actual)
  end

  test "rejects lexically invalid cwd and dotdot paths before admission", %{base: base} do
    real = Path.join(base, "real")
    File.mkdir_p!(real)
    dotdot = Path.join([base, "missing", "..", "real"])
    launch = TestFixture.elixir("IO.puts(:ok)")

    assert {:error, :invalid_cwd} = AB.Process.start(launch, cwd: "relative/path")
    assert {:error, :invalid_cwd} = AB.Process.start(launch, cwd: "")
    assert {:error, :invalid_cwd} = AB.Process.start(launch, cwd: 123)
    assert {:error, :invalid_cwd} = AB.Process.start(launch, cwd: Path.join(base, "bad\0dir"))
    assert {:error, :invalid_cwd} = AB.Process.start(launch, cwd: dotdot)
  end

  test "validates cwd existence inside admission starter and bounds stalled stat", %{base: base} do
    file = Path.join(base, "not-a-dir.txt")
    File.write!(file, "content")
    missing = Path.join(base, "missing-dir")
    session = %{guardian: self(), dir: base, helper: nil}

    for bad_cwd <- [missing, file] do
      token = make_ref()
      deadline = System.monotonic_time(:millisecond) + 2_000
      assert {:ok, _pid} = admit_cwd(token, session, deadline, 1_000, cwd: bad_cwd)
      assert_receive {^token, {:error, :invalid_cwd}}, 1_000
    end

    test_pid = self()

    stalled_stat = fn _path ->
      send(test_pid, {:stat_started, self()})

      receive do
        :never -> :ok
      end
    end

    token = make_ref()
    deadline = System.monotonic_time(:millisecond) + 120
    opts = [cwd: base, stat_cwd: stalled_stat]
    assert {:ok, starter} = admit_cwd(token, session, deadline, 500, opts)

    ref = Process.monitor(starter)
    assert_receive {:stat_started, ^starter}, 1_000
    assert_receive {:DOWN, ^ref, :process, ^starter, :killed}, 1_000
    assert Admissions.cancelled?(token)
  end

  @tag :native_process
  test "rejects missing or non-directory cwd before launch", %{base: base} do
    marker = Path.join(base, "should-not-exist")
    launch = TestFixture.elixir("File.write!(#{inspect(marker)}, \"ran\")")
    file = Path.join(base, "not-a-dir.txt")
    File.write!(file, "content")
    missing = Path.join(base, "missing-dir")

    assert {:error, :invalid_cwd} = AB.Process.start(launch, cwd: missing)
    assert {:error, :invalid_cwd} = AB.Process.start(launch, cwd: file)
    refute File.exists?(marker)
  end

  @tag :native_process
  test "reports spawn_failed when Unix cwd cannot be entered", %{base: base} do
    if AB.Platform.os_family() != :windows do
      dir = Path.join(base, "no-search")
      File.mkdir_p!(dir)
      File.chmod!(dir, 0o600)
      on_exit(fn -> File.chmod(dir, 0o700) end)

      # Root ignores directory mode bits on Unix.
      case File.stat(Path.join(dir, ".")) do
        {:error, :eacces} ->
          launch = TestFixture.elixir("IO.puts(:ok)")
          assert {:ok, job} = AB.Process.start(launch, cwd: dir, timeout: 15_000)
          assert {:error, :spawn_failed} = AB.Process.next(job, 10_000)

        _ ->
          :ok
      end
    end
  end

  @tag :native_process
  test "env_mode :clean strips BEAM secrets and keeps allow-list, overrides and children" do
    with_env("AB_TEST_SECRET", "beam-secret-value", fn ->
      grandchild =
        TestFixture.elixir(~s|IO.puts("ok:" <> inspect(System.get_env("AB_TEST_SECRET")))|)

      child_code = """
      secret = System.get_env("AB_TEST_SECRET")
      override = System.get_env("AB_EXPLICIT_OVERRIDE")
      path = System.get_env("PATH")
      erl = System.find_executable("erl")
      {out, 0} = System.cmd(erl, #{inspect(grandchild.args)})
      IO.puts("secret=" <> inspect(secret))
      IO.puts("override=" <> inspect(override))
      IO.puts("has_path=" <> inspect(is_binary(path) and path != ""))
      IO.puts("grandchild=" <> String.trim(out))
      """

      base_launch = TestFixture.elixir(child_code)
      launch = %{base_launch | env: base_launch.env ++ [{"AB_EXPLICIT_OVERRIDE", "kept-value"}]}

      assert {:ok, job} = AB.Process.start(launch, env_mode: :clean, timeout: 20_000)
      assert {:ok, {:line, "secret=nil"}} = AB.Process.next(job, 15_000)
      assert {:ok, {:line, ~s(override="kept-value")}} = AB.Process.next(job, 10_000)
      assert {:ok, {:line, "has_path=true"}} = AB.Process.next(job, 10_000)
      assert {:ok, {:line, "grandchild=ok:nil"}} = AB.Process.next(job, 10_000)
      assert {:ok, {:exit, 0}} = AB.Process.next(job, 10_000)
    end)
  end

  @tag :native_process
  test "env_mode :inherit preserves BEAM environment by default and when explicit" do
    with_env("AB_TEST_SECRET", "beam-secret-value", fn ->
      launch = TestFixture.elixir(~s[IO.puts(System.get_env("AB_TEST_SECRET") || "")])

      for opts <- [[timeout: 15_000], [env_mode: :inherit, timeout: 15_000]] do
        assert {:ok, job} = AB.Process.start(launch, opts)
        assert {:ok, {:line, "beam-secret-value"}} = AB.Process.next(job, 10_000)
        assert {:ok, {:exit, 0}} = AB.Process.next(job, 10_000)
      end
    end)
  end

  test "rejects invalid env_mode" do
    launch = TestFixture.elixir("IO.puts(:ok)")
    assert {:error, :invalid_options} = AB.Process.start(launch, env_mode: :unknown)
  end

  test "Transport.encode/3 encodes cwd and env_mode and validates them", %{base: base} do
    launch = TestFixture.elixir("IO.puts(:ok)")

    assert {:ok, {wire_default, ""}} = Transport.encode(launch, 1024)
    assert String.ends_with?(IO.iodata_to_binary(wire_default), <<0, 0, "inherit", 0>>)

    opts = %{cwd: base, env_mode: :clean}
    assert {:ok, {wire_clean, ""}} = Transport.encode(launch, 1024, opts)
    suffix = <<0>> <> base <> <<0, "clean", 0>>
    assert String.ends_with?(IO.iodata_to_binary(wire_clean), suffix)
    assert {:error, :invalid_launch} = Transport.encode(launch, 1024, %{cwd: "relative"})
    assert {:error, :invalid_launch} = Transport.encode(launch, 1024, %{env_mode: :bogus})
  end

  defp admit_cwd(token, session, deadline, timeout, opts) do
    Admissions.start_admission(self(), token, session, deadline, timeout, Admissions, opts)
  end

  defp with_env(key, value, fun) do
    previous = System.get_env(key)
    System.put_env(key, value)

    try do
      fun.()
    after
      if is_nil(previous) do
        System.delete_env(key)
      else
        System.put_env(key, previous)
      end
    end
  end
end
