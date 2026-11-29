defmodule AB.Provider.CrowLLMLiveTest do
  use ExUnit.Case, async: false

  alias AB.Provider.{Failover, OpenAICompatible, Request}
  alias AB.Provider.Test.LiveSmoke

  @moduletag :live

  if Enum.any?(["CROWLLM_API_KEY", "CROWLLM_MODEL"], &(System.get_env(&1) in [nil, ""])) do
    @moduletag skip: "CROWLLM_API_KEY and CROWLLM_MODEL are required"
  end

  test "CrowLLM returns a short streaming answer from the configured model" do
    LiveSmoke.guard!()

    model = System.fetch_env!("CROWLLM_MODEL")

    request = %Request{
      model: model,
      messages: [{:user, "Reply with the single word BLUE."}],
      max_tokens: 256
    }

    {adapter, opts} = OpenAICompatible.crowllm_target(model)
    target = {adapter, Keyword.put(opts, :include_usage, true)}

    LiveSmoke.assert_turn!(
      fn -> Failover.turn(request, targets: [target], on_event: nil) end,
      targets: [:crowllm]
    )
  end
end
