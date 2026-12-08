defmodule AB.ReleaseTest do
  use ExUnit.Case, async: true

  alias AB.Release.{Drain, Service}

  test "Rung 28: generates valid per-user service definitions for Windows, macOS, and Linux" do
    tmp = Path.join(System.tmp_dir!(), "ab_rel_test_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf(tmp) end)

    {:ok, win} =
      Service.render(:windows, release_bin: "C:\\ab\\bin\\agent_builder.bat", port: 4040)

    assert win.filename =~ ".ps1"
    assert win.content =~ "Register-ScheduledTask"
    assert win.content =~ "RestartCount 3"

    {:ok, mac} =
      Service.render(:macos, release_bin: "/usr/local/ab/bin/agent_builder", port: 4040)

    assert mac.filename =~ ".plist"
    assert mac.content =~ "<key>KeepAlive</key><true/>"

    {:ok, lin} = Service.render(:linux, release_bin: "/opt/ab/bin/agent_builder", port: 4040)
    assert lin.filename =~ ".service"
    assert lin.content =~ "Restart=on-failure"

    assert {:ok, written} = Service.write(tmp, :linux, release_bin: "/opt/ab/bin/agent_builder")
    assert File.exists?(written)
  end

  test "Rung 28: Drain executes registered hooks in LIFO order with bounded timeouts" do
    drain = start_supervised!({Drain, name: :"drain_test_#{System.unique_integer([:positive])}"})
    log = start_supervised!({Agent, fn -> [] end})

    assert :ok = Drain.register("first", fn -> Agent.update(log, &[:first | &1]) end, drain)
    assert :ok = Drain.register("second", fn -> Agent.update(log, &[:second | &1]) end, drain)

    assert {:ok, %{drained: 2, errors: 0}} = Drain.drain(drain, 2_000)
    # LIFO order: second registered drains before first
    assert Agent.get(log, &Enum.reverse/1) == [:second, :first]
  end
end
