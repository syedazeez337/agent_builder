defmodule AB.Process.WinDaemonContainmentTest do
  use ExUnit.Case, async: false

  alias AB.Platform.Executable.Launch
  alias AB.Process.WinDaemon

  test "WinDaemon runs commands, reaps descendant trees on timeout, and recovers after crash" do
    if AB.Platform.os_family() != :windows do
      :ok
    else
      wait_until(fn -> WinDaemon.ready?() end, 15_000)
      assert WinDaemon.ready?()

      # 1. Normal execution through AB.Process uses WinDaemon cleanly.
      {:ok, pwsh} = AB.Platform.Executable.resolve("pwsh")

      launch = %Launch{
        executable: pwsh.path,
        args: ["-NoLogo", "-NoProfile", "-NonInteractive", "-Command", "Write-Output 'ok_win'"],
        env: [],
        stdin: ""
      }

      assert {:ok, 0, lines} = run_and_collect(launch, timeout: 10_000)
      assert Enum.join(lines, "\n") |> String.trim() == "ok_win"

      # 2. Timeout reaps parent and spawned grandchild via KILL_ON_JOB_CLOSE.
      pid_file =
        Path.join(System.tmp_dir!(), "ab_wd_grandchild_#{System.unique_integer([:positive])}.pid")

      on_exit(fn -> File.rm(pid_file) end)

      spawn_cmd =
        "$p = Start-Process -FilePath '#{pwsh.path}' -ArgumentList '-NoLogo','-NoProfile','-Command','Start-Sleep -Seconds 60' -PassThru -WindowStyle Hidden; " <>
          "[IO.File]::WriteAllText('#{pid_file}', [string]$p.Id); Start-Sleep -Seconds 60"

      timeout_launch = %Launch{
        executable: pwsh.path,
        args: ["-NoLogo", "-NoProfile", "-NonInteractive", "-Command", spawn_cmd],
        env: [],
        stdin: ""
      }

      assert {:error, :timeout} = run_and_collect(timeout_launch, timeout: 2_500)

      if File.exists?(pid_file) do
        grandchild_pid = pid_file |> File.read!() |> String.trim()

        wait_until(
          fn ->
            {out, _} = System.cmd("tasklist.exe", ["/FI", "PID eq #{grandchild_pid}", "/NH"])
            not String.contains?(out, grandchild_pid)
          end,
          5_000
        )
      end

      # 3. Crash WinDaemon (W1) and verify supervision restarts it and subsequent runs succeed.
      daemon_pid = Process.whereis(WinDaemon)
      assert is_pid(daemon_pid)
      Process.exit(daemon_pid, :kill)

      wait_until(
        fn ->
          new_pid = Process.whereis(WinDaemon)
          is_pid(new_pid) and new_pid != daemon_pid and WinDaemon.ready?()
        end,
        15_000
      )

      assert {:ok, 0, lines2} = run_and_collect(launch, timeout: 10_000)
      assert Enum.join(lines2, "\n") |> String.trim() == "ok_win"
    end
  end

  defp run_and_collect(launch, opts) do
    case AB.Process.start(launch, opts) do
      {:ok, job} -> collect_loop(job, [])
      {:error, reason} -> {:error, reason}
    end
  end

  defp collect_loop(job, acc) do
    case AB.Process.next(job, 15_000) do
      {:ok, {:line, line}} -> collect_loop(job, [line | acc])
      {:ok, {:data, data}} -> collect_loop(job, [data | acc])
      {:ok, {:exit, code}} -> {:ok, code, Enum.reverse(acc)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp wait_until(fun, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_until(fun, deadline)
  end

  defp do_wait_until(fun, deadline) do
    if fun.() do
      :ok
    else
      if System.monotonic_time(:millisecond) >= deadline do
        flunk("condition not met before timeout")
      else
        receive do
        after
          50 -> do_wait_until(fun, deadline)
        end
      end
    end
  end
end
