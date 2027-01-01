defmodule AB.Web.ConsoleLiveTest do
  use ExUnit.Case, async: false

  import Plug.Test

  alias AB.Factory
  alias AB.Web.Console.Hub
  alias AB.Web.ConsoleLive
  alias AB.Web.LiveHarness

  setup do
    Hub.reset()
    :ok
  end

  test "live run streams transcripts, tool calls, budgets, and gate decisions to ConsoleLive, can be paused/resumed, and answers owner questions" do
    view = LiveHarness.mount(ConsoleLive)

    # Start a live run via Hub and verify PubSub delivers the update to the LiveView process
    {:ok, run} =
      Hub.put_run(%{
        id: "run-live-1",
        title: "Harden tier C deployment",
        repo: "acme/service",
        tier: "C",
        status: :running
      })

    assert_receive {:console_event, {:run_updated, %{id: "run-live-1"}}}, 1_000
    view = LiveHarness.info(view, {:console_event, {:run_updated, run}})
    assert LiveHarness.html(view) =~ "Harden tier C deployment"
    LiveHarness.assert_accessible!(view)

    # Stream transcript, tool call, budget, and gate decision
    {:ok, _} = Hub.append_transcript("run-live-1", "assistant", "Inspecting gate invariants.")
    assert_receive {:console_event, {:run_updated, updated1}}, 1_000
    view = LiveHarness.info(view, {:console_event, {:run_updated, updated1}})
    assert LiveHarness.html(view) =~ "Inspecting gate invariants."

    {:ok, _} =
      Hub.record_tool_call("run-live-1", %{tool: "read_file", status: "ok", summary: "gate.ex"})

    assert_receive {:console_event, {:run_updated, updated2}}, 1_000
    view = LiveHarness.info(view, {:console_event, {:run_updated, updated2}})
    view = LiveHarness.event(view, "select_tab", %{"tab" => "tools"})
    assert LiveHarness.html(view) =~ "read_file"
    assert LiveHarness.html(view) =~ "gate.ex"

    {:ok, _} = Hub.update_budget("run-live-1", %{turns: 6, tokens: 42_000})
    assert_receive {:console_event, {:run_updated, updated3}}, 1_000
    view = LiveHarness.info(view, {:console_event, {:run_updated, updated3}})
    assert LiveHarness.html(view) =~ "6 / 200"
    assert LiveHarness.html(view) =~ "42000 / 4000000"

    # Pause and resume from the browser UI
    view = LiveHarness.event(view, "pause_run", %{"id" => "run-live-1"})
    assert {:ok, %{status: :paused}} = Hub.get_run("run-live-1")
    assert LiveHarness.html(view) =~ "Run run-live-1 paused."
    assert LiveHarness.html(view) =~ "Resume"

    view = LiveHarness.event(view, "resume_run", %{"id" => "run-live-1"})
    assert {:ok, %{status: :running}} = Hub.get_run("run-live-1")
    assert LiveHarness.html(view) =~ "Run run-live-1 resumed."

    # Raise an owner question and answer it from the browser console
    {:ok, _} = Hub.ask_owner("run-live-1", "Approve tier C migration script?")
    assert_receive {:console_event, {:run_updated, updated4}}, 1_000
    view = LiveHarness.info(view, {:console_event, {:run_updated, updated4}})
    assert LiveHarness.html(view) =~ "Approve tier C migration script?"
    LiveHarness.assert_accessible!(view)

    view =
      LiveHarness.event(view, "answer_owner", %{
        "run_id" => "run-live-1",
        "answer" => "Approved for staging rollout",
        "decision" => "approve"
      })

    assert {:ok,
            %{
              status: :running,
              owner_question: %{
                status: :answered,
                answer: "Approved for staging rollout",
                decision: :approve
              }
            }} =
             Hub.get_run("run-live-1")

    assert LiveHarness.html(view) =~ "Approved for staging rollout"

    # Cancel from console
    view = LiveHarness.event(view, "cancel_run", %{"id" => "run-live-1"})
    assert {:ok, %{status: :cancelled}} = Hub.get_run("run-live-1")
    assert LiveHarness.html(view) =~ "cancelled"
  end

  test "console integrates with a real AB.Factory ledger root and serves /console over HTTP" do
    root =
      Path.join(
        System.tmp_dir!(),
        "ab_web_factory_#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)

    {:ok, issue_id} =
      Factory.add(root, %{
        "title" => "Fix parser edge case",
        "body" => "Ensure bounded framing",
        "repo" => "acme/core",
        "base" => "main",
        "tier" => "C"
      })

    {:ok, runs} = Hub.attach_factory(root)
    assert Enum.any?(runs, &(&1.id == issue_id and &1.title == "Fix parser edge case"))

    # Queue another issue from the console UI directly into the durable AB.Factory ledger
    view = LiveHarness.mount(ConsoleLive)

    view =
      LiveHarness.event(view, "queue_issue", %{
        "title" => "Add console telemetry",
        "body" => "Track browser control events",
        "repo" => "acme/core",
        "base" => "main",
        "tier" => "A"
      })

    assert LiveHarness.html(view) =~ "Add console telemetry"
    {:ok, all_issues} = Factory.status(root)
    assert length(all_issues) == 2

    # HTTP GET /console and /healthz
    conn = conn(:get, "/console") |> AB.Web.Endpoint.call([])
    assert conn.status == 200
    assert conn.resp_body =~ "Factory Runs"

    health = conn(:get, "/healthz") |> AB.Web.Endpoint.call([])
    assert health.status == 200
    assert JSON.decode!(health.resp_body)["status"] == "ok"
  end

  test "answering a held Tier C owner question in ConsoleLive transitions the durable AB.Factory ledger" do
    root =
      Path.join(
        System.tmp_dir!(),
        "ab_web_tier_c_#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)

    {:ok, issue_id} =
      Factory.add(root, %{
        "title" => "Rotate signing key",
        "body" => "Tier C change requiring owner approval",
        "repo" => "acme/security",
        "base" => "main",
        "tier" => "C"
      })

    # Advance the durable ledger issue through legal transitions to :held_for_owner
    :ok =
      AB.Factory.Ledger.open(root, issue_id, false, fn journal ->
        {:ok, issue} = AB.Factory.Ledger.read(journal)
        {:ok, issue} = AB.Factory.Ledger.transition(journal, issue, :working, %{})
        {:ok, issue} = AB.Factory.Ledger.transition(journal, issue, :verifying, %{})
        {:ok, issue} = AB.Factory.Ledger.transition(journal, issue, :in_review, %{})

        {:ok, issue} =
          AB.Factory.Ledger.transition(journal, issue, :approved, %{
            "head" => "abc123def456",
            "review" => %{"policy" => AB.Factory.Gate.version(), "decision" => "approve"}
          })

        {:ok, _issue} = AB.Factory.Ledger.transition(journal, issue, :held_for_owner, %{})
        :ok
      end)

    {:ok, _runs} = Hub.attach_factory(root)
    view = LiveHarness.mount(ConsoleLive)
    assert LiveHarness.html(view) =~ "Rotate signing key"
    assert LiveHarness.html(view) =~ "requires owner approval before merge"

    view =
      LiveHarness.event(view, "answer_owner", %{
        "run_id" => issue_id,
        "answer" => "Verified key rotation plan",
        "decision" => "approve"
      })

    assert LiveHarness.html(view) =~ "Verified key rotation plan"
    {:ok, updated_issue} = Factory.status(root, issue_id)
    assert updated_issue.phase == :approved
  end
end
