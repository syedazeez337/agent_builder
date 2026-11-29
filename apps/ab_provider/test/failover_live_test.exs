defmodule AB.Provider.FailoverLiveTest do
  use ExUnit.Case, async: false

  alias AB.Provider.{Failover, OpenAICompatible, Request}
  alias AB.Provider.Test.LiveSmoke

  @moduletag :live

  if Enum.any?(
       ["NUMES_API_KEY", "NUMES_MODEL", "CROWLLM_API_KEY", "CROWLLM_MODEL"],
       &(System.get_env(&1) in [nil, ""])
     ) do
    @moduletag skip: "NUMES_API_KEY, NUMES_MODEL, CROWLLM_API_KEY and CROWLLM_MODEL are required"
  end

  setup do
    LiveSmoke.guard!()
  end

  test "the configured chain answers and identifies the selected target" do
    model = System.fetch_env!("NUMES_MODEL")

    target =
      LiveSmoke.assert_turn!(
        fn -> Failover.turn(request(model), targets: targets(model), on_event: nil) end,
        targets: [:numes, :crowllm],
        require_usage: false
      )

    IO.puts("Failover smoke answered on #{target}")
  end

  test "CrowLLM answers after Numes rejects an invalid model" do
    invalid_model = "deepseek/ab-provider-live-smoke-nonexistent-7f6d9:free"

    LiveSmoke.assert_turn!(
      fn ->
        Failover.turn(request(invalid_model), targets: targets(invalid_model), on_event: nil)
      end,
      targets: [:crowllm],
      require_usage: false
    )
  end

  defp request(model) do
    %Request{
      model: model,
      messages: [{:user, "Reply with the single word BLUE."}],
      max_tokens: 256
    }
  end

  defp targets(numes_model) do
    [
      {OpenAICompatible,
       name: :numes,
       base_url: "https://api.numes.ai/api/v1",
       api_key_env: "NUMES_API_KEY",
       model: numes_model},
      OpenAICompatible.crowllm_target(System.fetch_env!("CROWLLM_MODEL"))
    ]
  end
end
