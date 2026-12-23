defmodule OptimalSystemAgent.Providers.FireworksLiveOfferTest do
  @moduledoc """
  Regressions found by checking the Fireworks provider against a live account.

  Each one looked healthy from inside the build: the id was listed, the gate had
  tests, and nothing failed until a user's next turn.
  """
  use ExUnit.Case, async: false

  alias OptimalSystemAgent.Agent.Tier
  alias OptimalSystemAgent.Providers.{FireworksModels, OpenAICompatProvider, Registry}

  @cache_key {FireworksModels, :ids}
  @ultrafast "accounts/fireworks/routers/deepseek-v4p1-flash-1214-ultrafast"

  # Answered 404 on 2026-12-22.
  @dead ~w(
    accounts/fireworks/models/kimi-k2p7-code
    accounts/fireworks/models/deepseek-v4-flash
    accounts/fireworks/models/gpt-oss-20b
    accounts/fireworks/models/gpt-oss-120b
  )

  setup do
    FireworksModels.forget()
    on_exit(&FireworksModels.forget/0)
  end

  describe "the model gate after a restart" do
    test "accepts a namespaced id while the catalog has not been read" do
      # The catalog cache lives in memory, so a restart empties it. A session
      # saved on an Ultra-fast router was then refused as an unknown model.
      assert Registry.known_model?(:fireworks, @ultrafast)
      assert Registry.known_model?(:fireworks, "accounts/fireworks/models/shipped-later")
    end

    test "still rejects ids that are not Fireworks ids" do
      refute Registry.known_model?(:fireworks, "accounts/someone-else/models/x")
      refute Registry.known_model?(:fireworks, "accounts/fireworks/models/")
      refute Registry.known_model?(:fireworks, "not-a-model")
    end

    test "trusts the account's catalog once it has been read" do
      :persistent_term.put(@cache_key, ["auto", @ultrafast])

      assert Registry.known_model?(:fireworks, @ultrafast)
      refute Registry.known_model?(:fireworks, "accounts/fireworks/models/not-entitled")
    end
  end

  describe "chat capability" do
    test "keeps tool-capable models that Fireworks flags supports_chat: false" do
      # Kimi K3.1 Pro carries this flag and serves chat completions normally.
      kimi = "accounts/fireworks/models/kimi-k3p1-pro"

      body = %{
        "data" => [
          %{
            "id" => kimi,
            "kind" => "HF_BASE_MODEL",
            "supports_chat" => false,
            "supports_tools" => true
          }
        ]
      }

      assert FireworksModels.model_ids(body) == [kimi]
    end

    test "drops models that support neither chat nor tools, and embeddings" do
      body = %{
        "data" => [
          %{"id" => "auto"},
          %{"id" => "rune", "supports_chat" => false, "supports_tools" => false},
          %{"id" => "embed", "kind" => "EMBEDDING_MODEL", "supports_chat" => true}
        ]
      }

      assert FireworksModels.model_ids(body) == ["auto"]
    end
  end

  test "no sub-agent tier or offline fallback names a dead model" do
    tiers = for tier <- [:elite, :specialist, :utility], do: Tier.model_for(tier, :fireworks)

    assert Enum.filter(tiers ++ FireworksModels.published(), &(&1 in @dead)) == []
  end

  describe "provider keys" do
    test "go only to the auto router, the one model that can use them" do
      keys = ["ANTHROPIC_API_KEY", "OPENAI_API_KEY"]
      prev = Map.new(keys, &{&1, System.get_env(&1)})

      on_exit(fn ->
        Enum.each(prev, fn
          {k, nil} -> System.delete_env(k)
          {k, v} -> System.put_env(k, v)
        end)
      end)

      System.put_env("ANTHROPIC_API_KEY", "sk-ant-scope")
      System.put_env("OPENAI_API_KEY", "sk-openai-scope")

      expected = [
        {"x-anthropic-api-key", "sk-ant-scope"},
        {"x-openai-api-key", "sk-openai-scope"}
      ]

      assert OpenAICompatProvider.provider_key_headers(:fireworks, "auto") == expected
      assert OpenAICompatProvider.provider_key_headers(:fireworks, @ultrafast) == []
      assert OpenAICompatProvider.provider_key_headers(:groq, "auto") == []
    end
  end
end
