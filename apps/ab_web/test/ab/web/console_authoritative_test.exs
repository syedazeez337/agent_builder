defmodule AB.Web.ConsoleAuthoritativeTest do
  use ExUnit.Case, async: false

  alias AB.Factory
  alias AB.Observe.{Recorder, Telemetry}
  alias AB.Web.Console.Hub
  alias AB.Web.ConsoleLive
  alias AB.Web.LiveHarness

  setup do
    Hub.reset()
    Telemetry.reset_dedup()
    :ok
  end

  test "pause, resume, and cancel in ConsoleLive authoritatively control the live AB.Factory.Dispatcher" do
    root =
      Path.join(
        System.tmp_dir!(),
        "ab_web_auth_#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)

    forge_name = :"forge_web_auth_#{System.unique_integer([:positive])}"

    Application.put_env(:ab_factory, :read_token, "ghp_read_123")
    Application.put_env(:ab_factory, :write_token, "ghp_write_123")

    start_supervised!(
      {AB.Forge.Supervisor,
       name: forge_name,
       base_url: "https://api.github.com",
       read_token_source: {:app_env, :ab_factory, :read_token},
       httpc: AB.Factory.ForgeHTTP}
    )

    {:ok, issue_1} =
      Factory.add(root, %{
        "title" => "Concurrent issue A",
        "body" => "Control via LiveView",
        "repo" => "acme/core",
        "base" => "main",
        "tier" => "A"
      })

    {:ok, issue_2} =
      Factory.add(root, %{
        "title" => "Concurrent issue B",
        "body" => "Control via CLI and LiveView",
        "repo" => "acme/core",
        "base" => "main",
        "tier" => "B"
      })

    {:ok, _disp} =
      Factory.start_dispatcher(root,
        repo: "acme/core",
        checkout: root,
        remote: "https://github.com/acme/core.git",
        check: ["git", "--version"],
        token_source: {:app_env, :ab_factory, :write_token},
        forge: forge_name,
        poll_ms: :manual,
        agent_profiles:
          {[provider: :mock, model: "deepseek/v4"],
           [provider: :mock, model: "anthropic/claude-4"]}
      )

    on_exit(fn -> _ = Factory.stop_dispatcher(root) end)

    {:ok, _runs} = Hub.attach_factory(root)
    view = LiveHarness.mount(ConsoleLive)

    # Pause via LiveView -> reflected in live AB.Factory.Dispatcher
    view = LiveHarness.event(view, "pause_run", %{"id" => issue_1})
    assert {:ok, %{paused: paused}} = Factory.dispatcher_status(root)
    assert issue_1 in paused
    assert {:ok, %{status: :paused}} = Hub.get_run(issue_1)

    # Resume via LiveView -> cleared in live AB.Factory.Dispatcher
    view = LiveHarness.event(view, "resume_run", %{"id" => issue_1})
    assert {:ok, %{paused: paused2}} = Factory.dispatcher_status(root)
    refute issue_1 in paused2
    assert {:ok, %{status: :running}} = Hub.get_run(issue_1)

    # Cancel issue_2 via LiveView -> durable AB.Factory ledger transitions to :failed / operator_cancelled
    _view = LiveHarness.event(view, "cancel_run", %{"id" => issue_2})
    assert {:ok, %{phase: :failed, reason: "operator_cancelled"}} = Factory.status(root, issue_2)
    assert {:ok, %{status: :cancelled}} = Hub.get_run(issue_2)
  end

  test "chaos: crashing AB.Web.Console.Hub during an active factory dispatcher leaves factory intact" do
    root =
      Path.join(
        System.tmp_dir!(),
        "ab_web_chaos_#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)

    forge_name = :"forge_web_chaos_#{System.unique_integer([:positive])}"

    Application.put_env(:ab_factory, :read_token, "ghp_read_123")
    Application.put_env(:ab_factory, :write_token, "ghp_write_123")

    start_supervised!(
      {AB.Forge.Supervisor,
       name: forge_name,
       base_url: "https://api.github.com",
       read_token_source: {:app_env, :ab_factory, :read_token},
       httpc: AB.Factory.ForgeHTTP}
    )

    {:ok, issue_id} =
      Factory.add(root, %{
        "title" => "Survive web crash",
        "body" => "Factory must stay healthy when ab_web restarts",
        "repo" => "acme/core",
        "base" => "main",
        "tier" => "A"
      })

    {:ok, disp_pid} =
      Factory.start_dispatcher(root,
        repo: "acme/core",
        checkout: root,
        remote: "https://github.com/acme/core.git",
        check: ["git", "--version"],
        token_source: {:app_env, :ab_factory, :write_token},
        forge: forge_name,
        poll_ms: :manual,
        agent_profiles:
          {[provider: :mock, model: "deepseek/v4"],
           [provider: :mock, model: "anthropic/claude-4"]}
      )

    on_exit(fn -> _ = Factory.stop_dispatcher(root) end)

    {:ok, _} = Hub.attach_factory(root)

    # Kill the Hub process abruptly and wait for AB.Web.Supervisor to restart it
    hub_pid = Process.whereis(Hub)
    assert is_pid(hub_pid)
    ref = Process.monitor(hub_pid)
    Process.exit(hub_pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^hub_pid, :killed}, 1_000

    # Supervisor.which_children/1 synchronizes with AB.Web.Supervisor after restart
    new_hub = wait_for_restart(Hub, hub_pid, 200)
    assert is_pid(new_hub) and new_hub != hub_pid

    # Factory dispatcher and durable ledger are completely unaffected
    assert Process.alive?(disp_pid)
    assert {:ok, %{id: ^issue_id, phase: :queued}} = Factory.status(root, issue_id)
  end

  test "exactly-once telemetry suppresses duplicate event_ids in Telemetry.execute_once/4 and Recorder" do
    {:ok, rec} =
      Recorder.start_link(events: [[:ab, :factory, :transition]])

    assert :ok =
             Telemetry.execute_once(
               [:ab, :factory, :transition],
               %{count: 1},
               %{issue_id: "i-1"},
               {:transition, "i-1", 1}
             )

    assert :duplicate =
             Telemetry.execute_once(
               [:ab, :factory, :transition],
               %{count: 1},
               %{issue_id: "i-1"},
               {:transition, "i-1", 1}
             )

    # Even direct duplicate :telemetry.execute with the same :event_id is deduplicated by Recorder
    :telemetry.execute([:ab, :factory, :transition], %{count: 1}, %{
      issue_id: "i-1",
      event_id: {:transition, "i-1", 1}
    })

    {:ok, summary} = Recorder.stop(rec)
    assert summary.event_count == 1
  end

  defp wait_for_restart(name, old_pid, attempts) when attempts > 0 do
    _ = Supervisor.which_children(AB.Web.Supervisor)

    case Process.whereis(name) do
      pid when is_pid(pid) and pid != old_pid ->
        pid

      _ ->
        :erlang.yield()
        wait_for_restart(name, old_pid, attempts - 1)
    end
  end

  defp wait_for_restart(_name, _old_pid, 0), do: nil
end
