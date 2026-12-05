ExUnit.start()
ExUnit.configure(exclude: [:bench | ExUnit.configuration()[:exclude] || []])

defmodule AB.Process.TestFixture do
  import ExUnit.Assertions

  alias AB.Platform.Executable

  def configure_process_app(settings) do
    previous =
      Enum.map(settings, fn {key, _} -> {key, Application.fetch_env(:ab_process, key)} end)

    ExUnit.Callbacks.on_exit(fn ->
      :ok = Application.stop(:ab_process)

      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:ab_process, key, value)
        {key, :error} -> Application.delete_env(:ab_process, key)
      end)

      assert {:ok, _} = Application.ensure_all_started(:ab_process)
    end)

    restart_process_app(settings)
  end

  def restart_process_app(settings) do
    assert :ok = Application.stop(:ab_process)
    Enum.each(settings, fn {key, value} -> Application.put_env(:ab_process, key, value) end)
    started = System.monotonic_time()
    assert {:ok, _} = Application.ensure_all_started(:ab_process)
    started
  end

  def unix_helper_shell do
    case AB.Process.Transport.helper_config() do
      {:ok, {bash_path, _args, _env}} -> Executable.resolve(bash_path)
      _ -> Executable.resolve("bash")
    end
  end

  def elixir(code, args \\ [], input \\ "") do
    elixir_launch(["-e", code, "--" | args], input)
  end

  def elixir_file(path, code) do
    File.write!(path, code)
    elixir_launch([Path.expand(path)], "")
  end

  defp elixir_launch(cli_args, input) do
    {:ok, executable} = Executable.resolve("erl")
    ebin = :code.lib_dir(:elixir) |> List.to_string() |> Path.join("ebin")
    lib = ebin |> Path.dirname() |> Path.dirname()

    argv =
      [
        "+S",
        "1:1",
        "+SDcpu",
        "1",
        "+SDio",
        "1",
        "-noshell",
        "-elixir_root",
        lib,
        "-pa",
        ebin,
        "-s",
        "elixir",
        "start_cli",
        "-extra"
      ] ++ cli_args

    {:ok, launch} = Executable.prepare(executable, argv, input)
    launch
  end

  def port(launch, options \\ []) do
    env =
      Enum.map(launch.env, fn {key, value} ->
        {String.to_charlist(key), String.to_charlist(value)}
      end)

    Port.open(
      {:spawn_executable, launch.executable},
      [:binary, :exit_status, :hide, {:args, launch.args}, {:env, env}] ++ options
    )
  end

  def listen do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, {:ip, {127, 0, 0, 1}}, {:active, false}, {:packet, :line}])

    {:ok, {_, number}} = :inet.sockname(listener)
    {listener, Integer.to_string(number)}
  end

  def accept(listener, expected_roles) do
    result = :gen_tcp.accept(listener, 15_000)
    assert {:ok, _} = result, "waiting for #{Enum.join(expected_roles, ", ")}: #{inspect(result)}"
    {:ok, connection} = result
    assert {:ok, line} = :gen_tcp.recv(connection, 0, 5_000)
    [role, pid] = line |> String.trim_trailing() |> String.split(" ")
    {role, String.to_integer(pid), connection}
  end

  def heartbeat(number, role) do
    """
    {:ok, s} = :gen_tcp.connect({127, 0, 0, 1}, #{number}, [:binary, active: false, packet: :line], 10_000)
    :ok = :gen_tcp.send(s, [#{inspect(role)}, " ", System.pid(), "\\n"])
    case :gen_tcp.recv(s, 0, 60_000) do
      {:ok, "probe\\n"} ->
        :ok = :gen_tcp.send(s, "alive\\n")
        :gen_tcp.recv(s, 0, 30_000)
      _ ->
        :ok
    end
    """
  end

  def child_code(launch) do
    """
    Port.open({:spawn_executable, #{inspect(launch.executable)}},
      [:binary, :exit_status, :hide, {:args, #{inspect(launch.args)}},
       {:env, #{inspect(launch.env)}}])
    """
  end

  def tree(number, child \\ "child", grandchild \\ "grandchild") do
    child_code(elixir(heartbeat(number, grandchild))) <> heartbeat(number, child)
  end

  def die(pid) do
    {program, args} =
      if AB.Platform.os_family() == :windows do
        exe = Path.join(System.get_env("SystemRoot"), "System32/taskkill.exe")
        {exe, ["/F", "/PID", Integer.to_string(pid)]}
      else
        {"/bin/kill", ["-KILL", Integer.to_string(pid)]}
      end

    assert {:ok, executable} = Executable.resolve(program)
    assert {:ok, launch} = Executable.prepare(executable, args, "")
    killer = port(launch)
    assert_receive {^killer, {:exit_status, 0}}, 5_000
  end

  def dead(connection) do
    assert {:error, reason} = :gen_tcp.recv(connection, 0, 15_000)
    assert reason in [:closed, :econnreset]
  end
end
