defmodule AB.Harness.RunnerWeatherTest do
  use ExUnit.Case, async: true

  alias AB.Data.Contracts
  alias AB.Harness
  alias AB.Harness.{Plugin, Result}

  @moduletag :tmp_dir

  defmodule CrashingPlugin do
    @behaviour AB.Harness.Plugin
    def id, do: "crashing_test"

    def capabilities,
      do: %Plugin.Capabilities{external?: false, streaming?: false, modes: [:build]}

    def discover(_opts),
      do:
        {:ok,
         %Plugin.Info{
           id: id(),
           module: __MODULE__,
           available?: true,
           capabilities: capabilities()
         }}

    def execute(_brief, _opts), do: exit(:boom)
  end

  defmodule BlockingPlugin do
    @behaviour AB.Harness.Plugin
    def id, do: "blocking_test"

    def capabilities,
      do: %Plugin.Capabilities{external?: false, streaming?: false, modes: [:build]}

    def discover(_opts),
      do:
        {:ok,
         %Plugin.Info{
           id: id(),
           module: __MODULE__,
           available?: true,
           capabilities: capabilities()
         }}

    def execute(brief, opts) do
      if notify = Keyword.get(opts, :started_notify), do: send(notify, {:started, brief.id})

      receive do
        :never -> :ok
      end
    end
  end

  test "W1: plugin crash produces schema-valid :unknown result and leaves sibling runs unaffected",
       %{tmp_dir: wt} do
    assert {:ok, %Result{status: :unknown} = crashed} =
             Harness.run(CrashingPlugin, %{task: "Crash cleanly", worktree: wt})

    assert crashed.error["code"] == "plugin_crashed"
    assert {:ok, _} = Contracts.validate_plugin_result(crashed.contract)

    # Supervisor and sibling runs stay healthy
    assert {:ok, %Result{status: :completed}} =
             Harness.run(:codex, %{task: "Sibling", worktree: wt},
               recorded_stream: [
                 ~s({"type":"item.completed","item":{"type":"agent_message","text":"ok"}}),
                 ~s({"type":"turn.completed"})
               ],
               exit_code: 0
             )
  end

  test "W7/W8: cancellation stops a hanging plugin and yields a schema-valid :cancelled result",
       %{
         tmp_dir: wt
       } do
    {:ok, run_id, _pid} =
      Harness.start(BlockingPlugin, %{task: "Hang", worktree: wt, timeout_ms: 10_000},
        started_notify: self(),
        notify: self()
      )

    assert_receive {:started, ^run_id}, 2_000
    assert {:ok, %{status: :running}} = Harness.status(run_id)
    assert :ok = Harness.cancel(run_id)

    assert_receive {:ab_harness_result, ^run_id, {:ok, %Result{status: :cancelled} = res}}, 2_000
    assert {:ok, _} = Contracts.validate_plugin_result(res.contract)
  end

  test "W7: deadline expiry stops a hanging plugin and yields a schema-valid :unknown result", %{
    tmp_dir: wt
  } do
    assert {:ok, %Result{status: :unknown} = res} =
             Harness.run(BlockingPlugin, %{task: "Expire", worktree: wt, timeout_ms: 80})

    assert res.error["code"] == "timeout"
    assert {:ok, _} = Contracts.validate_plugin_result(res.contract)
  end

  test "W9: invalid briefs and unknown plugins return tagged error tuples", %{tmp_dir: wt} do
    assert {:error, :unknown_plugin} = Harness.run("nonexistent", %{task: "x", worktree: wt})
    assert {:error, {:invalid_brief, :task}} = Harness.run(:native, %{task: "   ", worktree: wt})

    assert {:error, {:invalid_brief, :worktree_not_found}} =
             Harness.run(:native, %{task: "ok", worktree: Path.join(wt, "missing")})

    assert {:error, {:invalid_brief, :timeout_ms}} =
             Harness.run(:native, %{task: "ok", worktree: wt, timeout_ms: 0})
  end
end
