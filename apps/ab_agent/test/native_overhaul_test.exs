defmodule AB.Agent.NativeOverhaulTest do
  use ExUnit.Case, async: false

  alias AB.Agent
  alias AB.Agent.Result
  alias AB.Provider.Usage

  defmodule ScriptedAdapter do
    @behaviour AB.Provider

    @impl true
    def turn(request, opts) do
      agent = Keyword.fetch!(opts, :script)
      step = Elixir.Agent.get_and_update(agent, fn [next | rest] -> {next, rest} end)
      step.(request)
    end
  end

  defp tmp_dirs do
    base =
      Path.join(
        System.tmp_dir!(),
        "ab_agent_overhaul_#{System.unique_integer([:positive, :monotonic])}"
      )

    wt = Path.join(base, "worktree")
    root = Path.join(base, "journal")
    File.mkdir_p!(wt)
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(base) end)
    {wt, root}
  end

  test "single read_file > 40 KiB succeeds without dispatch wipeout and exports cache_read_tokens" do
    {wt, root} = tmp_dirs()

    large_content =
      "FIRST_LINE\n" <> String.duplicate("abcdefghij0123456789\n", 2_500) <> "LAST_LINE\n"

    assert byte_size(large_content) > 40_000
    File.write!(Path.join(wt, "big.txt"), large_content)

    script =
      start_supervised!(
        {Elixir.Agent,
         fn ->
           [
             fn _req ->
               {:ok,
                %{
                  content: [
                    %{"id" => "r1", "tool" => "read_file", "arguments" => %{"path" => "big.txt"}}
                  ],
                  stop_reason: :tool_use,
                  target: nil,
                  usage: %Usage{input_tokens: 100, output_tokens: 20, cache_read_tokens: 900}
                }}
             end,
             fn req ->
               tool_msg =
                 Enum.find_value(req.messages, fn
                   {:tool_result, "r1", text} -> text
                   _ -> nil
                 end)

               assert tool_msg =~ "FIRST_LINE"
               assert tool_msg =~ "LAST_LINE"
               refute tool_msg =~ "Tool did not return a usable result."

               {:ok,
                %{
                  content: ["Done."],
                  stop_reason: :end_turn,
                  target: nil,
                  usage: %Usage{input_tokens: 200, output_tokens: 10, cache_read_tokens: 1_800}
                }}
             end
           ]
         end}
      )

    assert {:ok, id, _pid} =
             Agent.start(
               root: root,
               worktree: wt,
               task: "Read big.txt",
               mode: :native,
               provider: :openai_compatible,
               model: "test-model",
               adapter: ScriptedAdapter,
               provider_options: [script: script],
               notify: self()
             )

    assert_receive {:ab_agent_result, ^id, %Result{} = result}, 10_000
    assert result.status == :completed
    assert result.input_tokens == 3_000
    assert result.cache_read_tokens == 2_700
  end

  test "single read_file error recovers cleanly instead of halting the run" do
    {wt, root} = tmp_dirs()

    script =
      start_supervised!(
        {Elixir.Agent,
         fn ->
           [
             fn _req ->
               {:ok,
                %{
                  content: [
                    %{
                      "id" => "r1",
                      "tool" => "read_file",
                      "arguments" => %{"path" => "missing.txt"}
                    }
                  ],
                  stop_reason: :tool_use,
                  target: nil,
                  usage: %Usage{input_tokens: 50, output_tokens: 10}
                }}
             end,
             fn req ->
               tool_msg =
                 Enum.find_value(req.messages, fn
                   {:tool_result, "r1", text} -> text
                   _ -> nil
                 end)

               assert tool_msg =~ "Tool error:"

               {:ok,
                %{
                  content: ["Handled missing file."],
                  stop_reason: :end_turn,
                  target: nil,
                  usage: %Usage{input_tokens: 80, output_tokens: 10}
                }}
             end
           ]
         end}
      )

    assert {:ok, id, _pid} =
             Agent.start(
               root: root,
               worktree: wt,
               task: "Read missing.txt",
               mode: :native,
               provider: :openai_compatible,
               model: "test-model",
               adapter: ScriptedAdapter,
               provider_options: [script: script],
               notify: self()
             )

    assert_receive {:ab_agent_result, ^id, %Result{} = result}, 10_000
    assert result.status == :completed
  end
end
