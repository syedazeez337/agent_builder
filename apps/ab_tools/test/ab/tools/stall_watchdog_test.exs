defmodule AB.Tools.StallWatchdogTest do
  use ExUnit.Case, async: false

  alias AB.Tools.{Context, Elish, Policy, ShellHygiene, StallWatchdog}

  setup do
    tmp = Path.join(System.tmp_dir!(), "ab_stall_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf(tmp) end)

    {:ok, role} =
      Policy.role(:worker,
        allowed_tools: ["bash", "shell"],
        allowed_effects: [:read, :write, :shell],
        path_scopes: [tmp]
      )

    {:ok, actor} = Policy.new_actor("worker_1", role)

    {:ok, ctx} =
      Context.new(
        run_id: AB.Data.ID.new!(),
        actor: actor,
        worktree: tmp,
        metadata: %{}
      )

    {:ok, tmp: tmp, ctx: ctx}
  end

  test "ShellHygiene provides canonical non-interactive environment defaults" do
    env = ShellHygiene.default_env_map()

    assert env["DEBIAN_FRONTEND"] == "noninteractive"
    assert env["TZ"] == "UTC"
    assert env["GIT_TERMINAL_PROMPT"] == "0"
    assert env["CI"] == "true"
    assert env["PIP_NO_INPUT"] == "1"
    assert env["NPM_CONFIG_YES"] == "true"
    assert env["PAGER"] == "cat"
    assert env["GIT_PAGER"] == "cat"
  end

  test "watchdog detects zero-output idle stall and emits telemetry" do
    test_pid = self()
    handler_id = "stall_telemetry_#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler_id,
      [:ab, :tools, :exec, :stall_detected],
      fn _event, meas, meta, _ -> send(test_pid, {:telemetry_stall, meas, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    {:ok, wd_pid, ref} =
      StallWatchdog.start(
        owner: self(),
        grace_ms: 120,
        poll_interval_ms: 30,
        command: "apt-get install -y r-base-core",
        probe: fn _pid, prev -> {:idle, prev} end
      )

    assert_receive {:stall_detected, ^ref, info}, 1_000
    assert info.reason == :no_output_no_cpu
    assert info.bytes_read == 0
    assert info.idle_ms >= 100
    assert is_binary(info.hint) and info.hint != ""

    assert_receive {:telemetry_stall, meas, meta}, 500
    assert meas.bytes_read == 0
    assert meta.reason == :no_output_no_cpu

    StallWatchdog.stop(wd_pid)
  end

  test "watchdog triggers immediately when child is blocked on TTY/stdin input" do
    {:ok, wd_pid, ref} =
      StallWatchdog.start(
        owner: self(),
        grace_ms: 10_000,
        poll_interval_ms: 25,
        command: "read -p 'Continue?' ans",
        probe: fn _pid, prev -> {:blocked_on_input, prev} end
      )

    assert_receive {:stall_detected, ^ref, info}, 1_000
    assert info.reason == :blocked_on_input
    assert info.hint =~ "interactive stdin"

    StallWatchdog.stop(wd_pid)
  end

  test "watchdog never falsely kills CPU-active silent workloads" do
    {:ok, wd_pid, ref} =
      StallWatchdog.start(
        owner: self(),
        grace_ms: 120,
        poll_interval_ms: 30,
        command: "make -j8",
        probe: fn _pid, prev -> {:active, (prev || 0) + 1} end
      )

    refute_receive {:stall_detected, ^ref, _}, 300
    assert Process.alive?(wd_pid)
    StallWatchdog.stop(wd_pid)
  end

  test "watchdog never falsely kills when probe returns :unknown" do
    {:ok, wd_pid, ref} =
      StallWatchdog.start(
        owner: self(),
        grace_ms: 100,
        poll_interval_ms: 25,
        command: "slow_unreadable_proc",
        probe: fn _pid, prev -> {:unknown, prev} end
      )

    refute_receive {:stall_detected, ^ref, _}, 300
    assert Process.alive?(wd_pid)
    StallWatchdog.stop(wd_pid)
  end

  test "Elish interrupts stalled shell command early and preserves non-interactive env", %{
    tmp: tmp,
    ctx: ctx
  } do
    # 1. Verify non-interactive env vars reach the shell session.
    env_cmd =
      if match?({:win32, _}, :os.type()) do
        "Write-Output \"$($env:DEBIAN_FRONTEND)|$($env:TZ)|$($env:PAGER)|$($env:GIT_TERMINAL_PROMPT)\""
      else
        "printf '%s|%s|%s|%s\\n' \"$DEBIAN_FRONTEND\" \"$TZ\" \"$PAGER\" \"$GIT_TERMINAL_PROMPT\""
      end

    assert {:ok, res} = Elish.run(env_cmd, tmp, ctx, timeout_ms: 15_000)
    assert res["exit_code"] == 0
    assert String.trim(res["output"]) == "noninteractive|UTC|cat|0"

    # 2. Verify stalled command is killed well before timeout_ms.
    sleep_cmd =
      if match?({:win32, _}, :os.type()) do
        "Start-Sleep -Seconds 30"
      else
        "sleep 30"
      end

    t0 = System.monotonic_time(:millisecond)

    assert {:error, {:stalled, info}} =
             Elish.run(sleep_cmd, tmp, ctx,
               timeout_ms: 20_000,
               stall_timeout_ms: 250,
               stall_probe: fn _pid, prev -> {:idle, prev} end
             )

    elapsed = System.monotonic_time(:millisecond) - t0
    assert elapsed < 10_000
    assert info.cleanup_confirmed == true
    assert info.reason == :no_output_no_cpu
    assert is_binary(info.hint)

    # 3. Verify CPU-active probe allows a short silent command to complete without false positive.
    short_cmd =
      if match?({:win32, _}, :os.type()) do
        "Start-Sleep -Milliseconds 350; Write-Output 'done'"
      else
        "sleep 0.35; echo done"
      end

    assert {:ok, res2} =
             Elish.run(short_cmd, tmp, ctx,
               timeout_ms: 15_000,
               stall_timeout_ms: 150,
               stall_probe: fn _pid, prev -> {:active, (prev || 0) + 1} end
             )

    assert res2["exit_code"] == 0
    assert String.trim(res2["output"]) == "done"
  end
end
