defmodule AB.Platform.SharedHelpersTest do
  use ExUnit.Case, async: true

  alias AB.Platform
  alias AB.Platform.{Path, Retry}

  test "Retry.windows_fs retries transient lock errors on Windows and runs once on Unix" do
    win_counter = start_supervised!({Agent, fn -> 0 end}, id: :win_c)
    sleeps = start_supervised!({Agent, fn -> [] end}, id: :win_s)

    result =
      Retry.windows_fs(
        fn ->
          n = Agent.get_and_update(win_counter, fn c -> {c + 1, c + 1} end)
          if n < 3, do: {:error, :ebusy}, else: :ok
        end,
        os: :windows,
        retries: 3,
        delay_ms: 5,
        sleep: fn ms -> Agent.update(sleeps, &[ms | &1]) end
      )

    assert result == :ok
    assert Agent.get(win_counter, & &1) == 3
    assert Enum.reverse(Agent.get(sleeps, & &1)) == [5, 10]

    unix_counter = start_supervised!({Agent, fn -> 0 end}, id: :unix_c)

    unix_result =
      Retry.windows_fs(
        fn ->
          Agent.update(unix_counter, &(&1 + 1))
          {:error, :ebusy}
        end,
        os: :linux,
        retries: 3,
        sleep: fn _ -> flunk("must not sleep on unix") end
      )

    assert unix_result == {:error, :ebusy}
    assert Agent.get(unix_counter, & &1) == 1
  end

  test "Path.case_key matches OS case-folding rules" do
    assert {:ok, "c:/foo/bar"} = Path.case_key("C:/Foo/Bar", :windows)
    assert {:ok, "/Foo/Bar"} = Path.case_key("/Foo/Bar", :linux)

    base = System.tmp_dir!()
    assert {:ok, mac_a} = Path.case_key(Elixir.Path.join(base, "Cafe\u0301/./file"), :macos)
    assert {:ok, mac_b} = Path.case_key(Elixir.Path.join(base, "caf\u00E9/file"), :macos)
    assert mac_a == mac_b
  end

  test "Platform secret env var lists include OpenRouter and forge tokens" do
    assert "OPENROUTER_API_KEY" in Platform.provider_secret_env_vars()
    assert "NUMES_API_KEY" in Platform.provider_secret_env_vars()
    assert "CROWLLM_API_KEY" in Platform.provider_secret_env_vars()
    assert "ANTHROPIC_API_KEY" in Platform.provider_secret_env_vars()
    assert "AB_FORGE_READ_TOKEN" in Platform.forge_secret_env_vars()
    assert "AB_FORGE_WRITE_TOKEN" in Platform.forge_secret_env_vars()
  end

  test "Platform.start_registry starts a unique registry cleanly" do
    name = :"AB.Platform.TestRegistry.#{System.unique_integer([:positive])}"
    assert {:ok, pid} = Platform.start_registry(keys: :unique, name: name)
    assert Process.alive?(pid)
    Supervisor.stop(pid)
  end
end
