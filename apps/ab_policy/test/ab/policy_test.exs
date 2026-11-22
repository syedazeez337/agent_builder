defmodule AB.PolicyTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  test "smoke/0 reports the runtime and the application state" do
    output = capture_io(fn -> assert AB.Policy.smoke() == :ok end)

    assert output =~ "agent_builder ok: otp=#{System.otp_release()}"
    assert output =~ "elixir=#{System.version()}"
    assert output =~ "started=true"
  end

  test "started?/0 is true under mix test, where the app is started" do
    assert AB.Policy.started?()
  end

  test "os_family/0 matches the host" do
    expected =
      case :os.type() do
        {:win32, _} -> :windows
        {:unix, :darwin} -> :macos
        {:unix, :linux} -> :linux
        {:unix, _} -> :other_unix
      end

    assert AB.Policy.os_family() == expected
  end
end
