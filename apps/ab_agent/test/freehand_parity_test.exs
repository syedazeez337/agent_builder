defmodule AB.Agent.FreehandParityTest do
  use ExUnit.Case, async: false

  alias AB.Agent
  alias AB.Agent.Result
  alias AB.Provider.Usage

  @moduletag :tmp_dir

  defmodule RecordingAdapter do
    @behaviour AB.Provider

    @impl true
    def turn(request, opts) do
      recorder = Keyword.fetch!(opts, :recorder)
      replies = Keyword.fetch!(opts, :replies)

      index =
        Elixir.Agent.get_and_update(recorder, fn state ->
          {length(state), state ++ [request]}
        end)

      Enum.fetch!(replies, index)
    end
  end

  test "converts provider_reported_cost to cost_nano_usd and formats compact tool output with meter",
       %{tmp_dir: root} do
    worktree = Path.join(root, "repo")
    journal_root = Path.join(root, "journal")
    File.mkdir_p!(worktree)

    big_line = String.duplicate("x", 100) <> "\n"
    big_content = "HEAD_MARKER\n" <> String.duplicate(big_line, 260) <> "TAIL_MARKER\n"
    File.write!(Path.join(worktree, "big.txt"), big_content)
    File.write!(Path.join(worktree, "small.txt"), "hello \"quoted\"\nsecond line\n")

    recorder = start_supervised!({Elixir.Agent, fn -> [] end})

    replies = [
      {:ok,
       %AB.Provider.Result{
         content: [
           %{"id" => "c1", "tool" => "read_file", "arguments" => %{"path" => "small.txt"}},
           %{"id" => "c2", "tool" => "read_file", "arguments" => %{"path" => "big.txt"}}
         ],
         stop_reason: :tool_use,
         usage: %Usage{
           input_tokens: 500,
           output_tokens: 100,
           cache_read_tokens: 0,
           cache_write_tokens: 0,
           cost_nano_usd: nil,
           provider_reported_cost: 0.00125
         },
         target: :openrouter
       }},
      {:ok,
       %AB.Provider.Result{
         content: ["All done."],
         stop_reason: :end_turn,
         usage: %Usage{
           input_tokens: 200,
           output_tokens: 50,
           cache_read_tokens: 500,
           cache_write_tokens: 0,
           cost_nano_usd: nil,
           provider_reported_cost: 0.0005
         },
         target: :openrouter
       }}
    ]

    assert {:ok, id, _pid} =
             Agent.start(
               root: journal_root,
               worktree: worktree,
               task: "Inspect files",
               provider: :openai_compatible,
               model: "deepseek/deepseek-v4.1-flash-1017",
               adapter: RecordingAdapter,
               provider_options: [recorder: recorder, replies: replies],
               notify: self()
             )

    assert_receive {:ab_agent_result, ^id, %Result{} = result}, 10_000
    assert result.status == :completed
    assert result.turns == 2
    assert result.cost_nano_usd == 1_750_000

    [_, second_req] = Elixir.Agent.get(recorder, & &1)

    tool_results =
      for {:tool_result, call_id, text} <- second_req.messages, into: %{}, do: {call_id, text}

    small_text = Map.fetch!(tool_results, "c1")
    big_text = Map.fetch!(tool_results, "c2")

    # Compact plain-text header without JSON-escaped quotes/newlines.
    assert small_text =~ "path: small.txt (lines 1-2/2, snapshot: sha256:"
    assert small_text =~ ~s(hello "quoted")
    assert small_text =~ "second line"
    # Meter is appended only to the final tool result of the turn (c2, not c1).
    refute small_text =~ "[meter:"

    # Oversized file is middle-truncated preserving head and tail, and full output saved to spillover file.
    assert big_text =~ "HEAD_MARKER"
    assert big_text =~ "TAIL_MARKER"
    assert big_text =~ "...[truncated "
    assert big_text =~ "full output saved to "
    [_, spill_path] = Regex.run(~r/full output saved to ([^\];\n]+)/, big_text)
    assert File.exists?(spill_path)
    assert File.read!(spill_path) =~ "HEAD_MARKER"
    assert File.read!(spill_path) =~ "TAIL_MARKER"

    assert big_text =~ "[meter: turn 1/200 |"
    assert big_text =~ "cost $0.0013"
    assert big_text =~ ~r/\|\s*\d+s(?:\s*\(\d+s left\))?\]/
  end

  test "mode: :freehand exposes only bash tool, executes compound commands, and supports self-edited transcript",
       %{tmp_dir: root} do
    worktree = Path.join(root, "fh_repo")
    journal_root = Path.join(root, "fh_journal")
    File.mkdir_p!(worktree)

    recorder = start_supervised!({Elixir.Agent, fn -> [] end}, id: :fh_rec)

    replies = [
      {:ok,
       %AB.Provider.Result{
         content: [
           %{"reasoning" => "run one compound command"},
           %{
             "id" => "b1",
             "tool" => "bash",
             "arguments" => %{"command" => "echo first_out && echo second_out"}
           }
         ],
         stop_reason: :tool_use,
         usage: %Usage{
           input_tokens: 100,
           output_tokens: 40,
           cache_read_tokens: 900,
           cache_write_tokens: 0,
           provider_reported_cost: 0.0004
         },
         target: :openrouter
       }},
      {:ok,
       %AB.Provider.Result{
         content: ["Finished in freehand mode."],
         stop_reason: :end_turn,
         usage: %Usage{
           input_tokens: 50,
           output_tokens: 20,
           cache_read_tokens: 950,
           cache_write_tokens: 0,
           provider_reported_cost: 0.0002
         },
         target: :openrouter
       }}
    ]

    assert {:ok, id, _pid} =
             Agent.start(
               root: journal_root,
               worktree: worktree,
               task: "Check freehand mode",
               mode: :freehand,
               provider: :openai_compatible,
               model: "deepseek/deepseek-v4.1-flash-1017",
               adapter: RecordingAdapter,
               provider_options: [recorder: recorder, replies: replies],
               notify: self()
             )

    assert_receive {:ab_agent_result, ^id, %Result{} = result}, 10_000
    assert result.status == :completed
    assert result.turns == 2
    assert result.cost_nano_usd == 600_000

    [first_req, second_req] = Elixir.Agent.get(recorder, & &1)
    assert Enum.map(first_req.tools, & &1["name"]) == ["bash"]

    tool_msg =
      Enum.find_value(second_req.messages, fn
        {:tool_result, "b1", text} -> text
        _ -> nil
      end)

    assert tool_msg =~ "exit_code: 0"
    assert tool_msg =~ "first_out"
    assert tool_msg =~ "second_out"
    assert tool_msg =~ "cache 90%"

    # Self-edited transcript file was materialized under the journal root.
    transcript = Path.join([journal_root, "transcripts", id <> ".json"])
    assert File.exists?(transcript)
    assert {:ok, groups} = JSON.decode(File.read!(transcript))
    assert length(groups) == 2
  end

  test "DockerNative resolves container paths and mirrors all native tool schemas" do
    alias AB.Agent.Tools.DockerNative

    assert DockerNative.resolve_container_path(".", "/app") == "/app"
    assert DockerNative.resolve_container_path("./", "/app") == "/app"
    assert DockerNative.resolve_container_path("src/main.c", "/app") == "/app/src/main.c"

    assert DockerNative.resolve_container_path("/etc/nginx/nginx.conf", "/app") ==
             "/etc/nginx/nginx.conf"

    pairs = [
      {DockerNative.ReadFile, AB.Tools.Native.ReadFile},
      {DockerNative.Search, AB.Tools.Native.Search},
      {DockerNative.EditFile, AB.Tools.Native.EditFile},
      {DockerNative.CreateFile, AB.Tools.Native.CreateFile},
      {DockerNative.Shell, AB.Tools.Native.Shell},
      {DockerNative.Write, AB.Agent.Tools.Write},
      {DockerNative.List, AB.Agent.Tools.List}
    ]

    for {docker_mod, local_mod} <- pairs do
      assert docker_mod.name() == local_mod.name()
      assert docker_mod.effect_class() == local_mod.effect_class()
      assert docker_mod.input_schema() == local_mod.input_schema()
      assert docker_mod.path_fields() == []
    end
  end
end
