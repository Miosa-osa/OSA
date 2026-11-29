defmodule OptimalSystemAgent.Providers.SilkModelsTest do
  use ExUnit.Case, async: true

  alias OptimalSystemAgent.Providers.{OpenAICompatProvider, Registry, SilkModels}

  test "Silk is routed through the OpenAI-compatible provider" do
    assert Registry.compat_routed?(:silk)
    assert OpenAICompatProvider.base_url(:silk) == "https://api.silkcompute.com"
    assert OpenAICompatProvider.default_model(:silk) == "deepseek-v4.1-flash-1017-uncensored"
  end

  test "the streaming request uses native Silk effort for every catalog model" do
    alias OptimalSystemAgent.Providers.OpenAICompat

    for {level, expected} <- [
          fast: "low",
          medium: "high",
          xhigh: "max",
          ultra: "max",
          off: "none"
        ] do
      request =
        OpenAICompat.build_stream_body("future-model", [],
          provider: :silk,
          reasoning_effort: level
        )

      assert request.reasoning_effort == expected
    end
  end

  test "the live catalog keeps new model IDs and ignores malformed or duplicate entries" do
    assert SilkModels.model_ids(%{
             "data" => [
               %{"id" => "current-model"},
               %{"id" => "future-model"},
               %{"id" => "current-model"},
               %{"id" => ""},
               %{}
             ]
           }) == ["current-model", "future-model"]

    assert SilkModels.model_ids(%{"error" => %{}}) == []
  end
end
