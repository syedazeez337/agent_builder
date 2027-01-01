defmodule AB.Tools.UnixSessionTest do
  use ExUnit.Case, async: false

  alias AB.Tools.UnixSession

  test "rejects cwd containing newline or NUL" do
    assert {:error, :invalid_cwd} =
             UnixSession.exec(:test_invalid, "echo hi", "/tmp\nbad", 1_000, 4096)

    assert {:error, :invalid_cwd} =
             UnixSession.exec(:test_invalid, "echo hi", "/tmp\0bad", 1_000, 4096)
  end

  if not match?({:win32, _}, :os.type()) do
    test "executes commands persistently, isolates exit/cd, strips secrets, and enforces timeouts" do
      key = {:unix_session_test, System.unique_integer([:positive])}
      on_exit(fn -> UnixSession.stop(key) end)
      tmp = System.tmp_dir!()

      assert {:ok, %{"exit_code" => 0, "output" => "hello"}} =
               UnixSession.exec(key, "printf 'hello'", tmp, 5_000, 4096)

      # Subshell isolation: exit 7 must not kill the persistent shell.
      assert {:ok, %{"exit_code" => 7}} =
               UnixSession.exec(key, "exit 7", tmp, 5_000, 4096)

      # Subsequent command still runs cleanly in the same warm session.
      assert {:ok, %{"exit_code" => 0, "output" => "alive"}} =
               UnixSession.exec(key, "printf 'alive'", tmp, 5_000, 4096)

      # Secret env vars are stripped while PATH is preserved.
      System.put_env("AB_TEST_SECRET_API_KEY", "sk-secret-12345")
      on_exit(fn -> System.delete_env("AB_TEST_SECRET_API_KEY") end)

      assert {:ok, %{"exit_code" => 0, "output" => out}} =
               UnixSession.exec(
                 key,
                 "printf '%s|%s' \"$AB_TEST_SECRET_API_KEY\" \"${PATH:+ok}\"",
                 tmp,
                 5_000,
                 4096
               )

      assert out == "|ok"

      # Timeout kills the running command and recovers cleanly on the next call.
      assert {:error, %{"error" => "command_timeout", "cleanup_confirmed" => true}} =
               UnixSession.exec(key, "sleep 5", tmp, 250, 4096)

      assert {:ok, %{"exit_code" => 0, "output" => "recovered"}} =
               UnixSession.exec(key, "printf 'recovered'", tmp, 5_000, 4096)
    end
  end
end
