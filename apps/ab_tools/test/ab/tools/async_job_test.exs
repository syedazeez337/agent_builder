defmodule AB.Tools.AsyncJobTest do
  use ExUnit.Case, async: true

  alias AB.Tools.{AsyncJob, Context, Policy}

  @moduletag :tmp_dir

  defp make_context(worktree, owner \\ self()) do
    {:ok, role} =
      Policy.role(:worker,
        allowed_tools: ["bash", "shell"],
        allowed_effects: [:read, :write, :shell],
        path_scopes: [worktree]
      )

    {:ok, actor} = Policy.new_actor("async-actor", role)

    {:ok, ctx} =
      Context.new(
        run_id: AB.Data.ID.new!(),
        actor: actor,
        worktree: worktree,
        metadata: %{agent_owner: owner}
      )

    ctx
  end

  test "starts background command, awaits completion, and returns exact output and exit_code", %{
    tmp_dir: root
  } do
    worktree = Path.join(root, "wt")
    File.mkdir_p!(worktree)
    ctx = make_context(worktree)

    assert {:ok, job_id} = AsyncJob.start_job("echo async_hello", worktree, ctx)
    assert String.starts_with?(job_id, "job_")

    assert {:ok, res} = AsyncJob.await(job_id, 5_000)
    assert res["job_id"] == job_id
    assert res["status"] == "completed"
    assert res["exit_code"] == 0
    assert res["output"] =~ "async_hello"
  end

  test "owner crash (W1) automatically stops the supervised async job", %{tmp_dir: root} do
    worktree = Path.join(root, "wt")
    File.mkdir_p!(worktree)

    owner =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    ctx = make_context(worktree, owner)

    cmd =
      if match?({:win32, _}, :os.type()),
        do: "Start-Sleep -Seconds 30",
        else: "sleep 30"

    assert {:ok, job_id} = AsyncJob.start_job(cmd, worktree, ctx, timeout_ms: 30_000)
    assert [{job_pid, _}] = Registry.lookup(AB.Tools.SessionRegistry, {:async_job, job_id})
    mon = Process.monitor(job_pid)

    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^mon, :process, ^job_pid, _reason}, 3_000
  end

  test "enforces run_id scoping and reports non-zero exits as failed", %{tmp_dir: root} do
    worktree = Path.join(root, "wt")
    File.mkdir_p!(worktree)
    ctx = make_context(worktree)

    cmd =
      if match?({:win32, _}, :os.type()),
        do: "cmd /c exit 7",
        else: "/bin/sh -c 'exit 7'"

    assert {:ok, job_id} = AsyncJob.start_job(cmd, worktree, ctx)
    assert {:error, :unauthorized} = AsyncJob.status(job_id, "other-run-id")
    assert {:error, :unauthorized} = AsyncJob.await(job_id, 1_000, "other-run-id")
    assert {:error, :unauthorized} = AsyncJob.kill_job(job_id, "other-run-id")

    assert {:ok, res} = AsyncJob.await(job_id, 5_000, ctx.run_id)
    assert res["status"] == "failed"
    assert res["exit_code"] == 7
  end

  test "wakes immediately on regex pattern match, returns incremental deltas, and emits telemetry",
       %{tmp_dir: root} do
    worktree = Path.join(root, "wt")
    File.mkdir_p!(worktree)
    ctx = make_context(worktree)

    test_pid = self()
    handler_id = "async_job_tel_#{System.unique_integer([:positive])}"

    :telemetry.attach_many(
      handler_id,
      [
        [:ab, :tools, :async_job, :start],
        [:ab, :tools, :async_job, :match],
        [:ab, :tools, :async_job, :heartbeat],
        [:ab, :tools, :async_job, :exit],
        [:ab, :tools, :async_job, :kill]
      ],
      fn event, meas, meta, _ -> send(test_pid, {:tel, event, meas, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    cmd =
      if match?({:win32, _}, :os.type()) do
        "[Console]::Out.WriteLine('Step 1'); [Console]::Out.Flush(); Start-Sleep -Milliseconds 200; [Console]::Out.WriteLine('Listening on :8080'); [Console]::Out.Flush(); Start-Sleep -Seconds 15"
      else
        "echo 'Step 1'; sleep 0.2; echo 'Listening on :8080'; sleep 15"
      end

    assert {:ok, job_id} = AsyncJob.start_job(cmd, worktree, ctx, timeout_ms: 20_000)
    assert_receive {:tel, [:ab, :tools, :async_job, :start], _, %{job_id: ^job_id}}, 1_000

    # Invalid regex is rejected safely.
    assert {:error, :invalid_pattern} =
             AsyncJob.await(job_id, 1_000, ctx.run_id, pattern: "[unclosed")

    # Pattern wakeup returns well before the 15s sleep finishes.
    t0 = System.monotonic_time(:millisecond)

    assert {:ok, matched} =
             AsyncJob.await(job_id, 10_000, ctx.run_id, pattern: "Listening on :\\d+")

    elapsed = System.monotonic_time(:millisecond) - t0
    assert elapsed < 8_000
    assert matched["status"] == "running"
    assert matched["matched"] == true
    assert matched["match"] == "Listening on :8080"
    assert matched["output_delta"] =~ "Listening on :8080"
    assert matched["bytes_read"] > 0
    assert_receive {:tel, [:ab, :tools, :async_job, :match], _, %{job_id: ^job_id}}, 1_000

    # Heartbeat timeout returns running status with zero new delta while sleeping.
    assert {:ok, hb} = AsyncJob.await(job_id, 150, ctx.run_id, pattern: "NEVER_APPEARS")
    assert hb["status"] == "running"
    assert hb["matched"] == false
    assert hb["bytes_delta"] == 0
    assert_receive {:tel, [:ab, :tools, :async_job, :heartbeat], _, %{job_id: ^job_id}}, 1_000

    # Kill tears down the job cleanly and emits :kill telemetry.
    assert {:ok, killed} = AsyncJob.kill_job(job_id, ctx.run_id)
    assert killed["status"] == "killed"
    assert_receive {:tel, [:ab, :tools, :async_job, :kill], _, %{job_id: ^job_id}}, 1_000
  end
end
