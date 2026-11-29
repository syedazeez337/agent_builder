defmodule AB.Harness.NativePluginTest do
  use ExUnit.Case, async: false

  alias AB.Data.Contracts
  alias AB.Harness
  alias AB.Harness.{Event, Result}

  @moduletag :tmp_dir

  defmodule FakeProvider do
    @behaviour AB.Provider
    alias AB.Provider.Mock

    @impl true
    def turn(request, opts) do
      history =
        Enum.map(request.messages, fn
          {role, text} -> [Atom.to_string(role), text]
          {:tool_result, id, text} -> ["tool_result", id, text]
        end)

      events = [
        ["text_delta", "Verified hello.txt in worktree."],
        ["usage", %{"input_tokens" => 12, "output_tokens" => 8}],
        ["message_stop", "end_turn"]
      ]

      fixture = %{"version" => 1, "turns" => [%{"messages" => history, "events" => events}]}
      {:ok, script} = Mock.decode(JSON.encode!(fixture))
      Mock.turn(request, Keyword.put(opts, :script, script))
    end
  end

  test "native plugin is always discovered as available without external binaries" do
    assert {:ok, info} = Harness.discover(:native)
    assert info.available?
    assert info.id == "native"
    refute info.capabilities.external?
  end

  test "runs one brief end-to-end through the native engine with a schema-valid result", %{
    tmp_dir: root
  } do
    worktree = Path.join(root, "wt")
    journal_root = Path.join(root, "journal")
    File.mkdir_p!(worktree)
    File.write!(Path.join(worktree, "hello.txt"), "world\n")

    parent = self()

    brief = %{
      task: "Inspect hello.txt and confirm its contents.",
      worktree: worktree,
      issue_id: "issue-12",
      timeout_ms: 15_000,
      on_event: fn %Event{} = ev -> send(parent, {:harness_event, ev}) end,
      config: %{
        root: journal_root,
        adapter: FakeProvider,
        model: "mock-1"
      }
    }

    assert {:ok, %Result{} = result} = Harness.run(:native, brief)
    assert result.plugin == "native"
    assert result.status == :completed
    assert result.exit_code == 0
    assert is_binary(result.report["summary"]) and byte_size(result.report["summary"]) > 0
    assert result.report["issue_id"] == "issue-12"
    assert {:ok, _validated} = Contracts.validate_plugin_result(result.contract)

    assert_receive {:harness_event, %Event{type: :started, plugin: "native"}}
    assert_receive {:harness_event, %Event{type: :completed, plugin: "native"}}
  end
end
