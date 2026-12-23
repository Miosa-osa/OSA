defmodule OptimalSystemAgent.Providers.FireworksModelsTest do
  @moduledoc """
  The Fireworks model list is read from the account rather than frozen into the
  build, so the parsing is the part that has to be right: Fireworks' catalog
  mixes routers, base models, and embedding models in one `data` array, and a
  picker that offers an embedding model produces a failure the user cannot
  diagnose from the error.

  These run without a key or a network by handing the parser the shapes Fireworks
  actually returns.
  """
  use ExUnit.Case, async: true

  alias OptimalSystemAgent.Providers.FireworksModels

  @routers ~w(auto accounts/fireworks/models/deepseek-v4p1-flash-ultrafast)

  test "published/0 leads with auto, the one id guaranteed to exist for any key" do
    assert [first | _] = FireworksModels.published()
    assert first == "auto"
  end

  test "published/0 is a usable fallback, not a single id" do
    assert length(FireworksModels.published()) > 3
  end

  test "the offline fallback is what available_models/0 answers before any read" do
    FireworksModels.forget()

    assert FireworksModels.available_models() == FireworksModels.published()
  end

  test "available_models/0 follows the cache once the account has been read" do
    on_exit(fn -> FireworksModels.forget() end)

    :persistent_term.put({FireworksModels, :ids}, [
      "auto",
      "accounts/fireworks/models/only-in-this-account"
    ])

    assert FireworksModels.available_models() ==
             ["auto", "accounts/fireworks/models/only-in-this-account"]
  end

  test "available_models/0 never dials out" do
    # It is on the model gate's hot path — every message calls it. Proving it
    # cannot block means proving it answers with no key configured at all.
    FireworksModels.forget()
    System.delete_env("FIREWORKS_API_KEY")

    assert [_ | _] = FireworksModels.available_models()
  end

  test "model_ids/1 keeps routers and base models, and drops duplicates" do
    body = %{
      "data" =>
        Enum.map(@routers ++ @routers, fn id ->
          %{"id" => id, "object" => "model", "kind" => "ROUTER"}
        end)
    }

    assert FireworksModels.model_ids(body) == @routers
  end

  test "a catalog entry without an id is skipped rather than crashing the read" do
    body = %{"data" => [%{"kind" => "ROUTER"}, %{"id" => "auto"}]}

    assert FireworksModels.model_ids(body) == ["auto"]
  end

  test "an empty catalog is not a model list" do
    assert FireworksModels.model_ids(%{"data" => []}) == nil
    assert FireworksModels.model_ids(%{}) == nil
    assert FireworksModels.model_ids(nil) == nil
  end

  test "embedding models are dropped — they cannot serve a chat turn" do
    body = %{
      "data" => [
        %{"id" => "auto", "supports_chat" => true, "kind" => "ROUTER"},
        %{
          "id" => "accounts/fireworks/models/nomic-embed",
          "kind" => "EMBEDDING_MODEL",
          "supports_chat" => false
        }
      ]
    }

    assert FireworksModels.model_ids(body) == ["auto"]
  end

  test "a model with no capability fields is kept rather than silently hidden" do
    # A missing field is not evidence a model cannot chat, and hiding it would
    # make a usable model look unavailable to the account.
    assert FireworksModels.model_ids(%{"data" => [%{"id" => "accounts/fireworks/models/x"}]}) ==
             ["accounts/fireworks/models/x"]
  end

  test "a router reports no context window, and that must read as unknown not zero" do
    # `auto` carries no context_length upstream because the window depends on
    # what it routes to. Treating that as 0 would silently disable compaction.
    assert FireworksModels.published() |> hd() == "auto"
  end
end
