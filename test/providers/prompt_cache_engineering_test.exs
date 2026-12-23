defmodule OptimalSystemAgent.Providers.PromptCacheEngineeringTest do
  @moduledoc """
  Prompt-cache engineering: session-derived provider-appropriate cache key,
  append-only tool array, and Anthropic cache_control breakpoints.
  """
  use ExUnit.Case, async: false

  alias OptimalSystemAgent.Agent.Loop.ToolFilter
  alias OptimalSystemAgent.Providers.{Anthropic, OpenAICompat, PromptCacheKey}

  describe "PromptCacheKey" do
    test "derives a stable key from the session id for accepting providers" do
      opts = [session_id: "sess-123"]
      assert PromptCacheKey.for_request(opts, :openai_compat) == "sess-123"
      assert PromptCacheKey.for_request(opts, :openai_responses) == "sess-123"
      assert PromptCacheKey.for_request(opts, :openai) == "sess-123"

      assert PromptCacheKey.for_request(opts, :openai_compat) ==
               PromptCacheKey.for_request(opts, :openai_compat)
    end

    test "explicit :prompt_cache_key overrides the session id" do
      opts = [session_id: "sess-123", prompt_cache_key: "sub-agent-scope"]
      assert PromptCacheKey.for_request(opts, :openai_compat) == "sub-agent-scope"
    end

    test "providers that do not accept the field get nil" do
      opts = [session_id: "sess-123"]

      for provider <- [:anthropic, :google, :bedrock, :ollama, :cohere] do
        assert PromptCacheKey.for_request(opts, provider) == nil,
               "#{provider} does not accept prompt_cache_key"
      end
    end

    test "a long session id is hashed deterministically to <= 64 bytes" do
      long = String.duplicate("s", 200)
      key = PromptCacheKey.for_request([session_id: long], :openai_compat)

      assert byte_size(key) == 64
      assert key =~ ~r/^[0-9a-f]{64}$/
      assert key == PromptCacheKey.for_request([session_id: long], :openai_compat)
      refute key == PromptCacheKey.for_request([session_id: long <> "x"], :openai_compat)
    end

    test "no session identity means no key" do
      assert PromptCacheKey.for_request([], :openai_compat) == nil
      assert PromptCacheKey.for_request([session_id: ""], :openai_compat) == nil
    end

    test "OpenAICompat.maybe_add_prompt_cache_key uses the centralized key" do
      body =
        OpenAICompat.maybe_add_prompt_cache_key(
          %{model: "m"},
          [session_id: "sess-abc"],
          "https://api.openai.com/v1"
        )

      assert body[:prompt_cache_key] == "sess-abc"
    end
  end

  describe "append-only, byte-stable tool array" do
    defp tool(name),
      do: %{name: name, description: "tool #{name}", parameters: %{"type" => "object"}}

    test "reordered inputs pin to the session's first order; new tools append at the tail" do
      sid = "pin-#{System.unique_integer([:positive])}"

      state = %{
        session_id: sid,
        provider: :anthropic,
        model: "claude-sonnet-4-6",
        iteration: 0,
        messages: []
      }

      names = fn tools -> Enum.map(tools, & &1.name) end

      first = ToolFilter.filter([tool("a"), tool("b"), tool("c")], state)
      assert names.(first) == ["a", "b", "c"]

      second = ToolFilter.filter([tool("c"), tool("a"), tool("b")], state)
      assert names.(second) == ["a", "b", "c"]

      third = ToolFilter.filter([tool("b"), tool("a"), tool("c"), tool("d")], state)
      assert names.(third) == ["a", "b", "c", "d"]
      assert Enum.take(third, 3) == first
    end
  end

  describe "Anthropic cache_control breakpoints" do
    setup do
      prev = Application.get_env(:optimal_system_agent, :anthropic_history_cache_breakpoint)
      prev_caching = Application.get_env(:optimal_system_agent, :prompt_caching_enabled)
      Application.delete_env(:optimal_system_agent, :anthropic_history_cache_breakpoint)
      Application.put_env(:optimal_system_agent, :prompt_caching_enabled, true)

      on_exit(fn ->
        restore(:anthropic_history_cache_breakpoint, prev)
        restore(:prompt_caching_enabled, prev_caching)
      end)

      :ok
    end

    defp restore(key, nil), do: Application.delete_env(:optimal_system_agent, key)
    defp restore(key, v), do: Application.put_env(:optimal_system_agent, key, v)

    defp sample_body do
      %{
        tools: [
          %{"name" => "t1", "description" => "d", "input_schema" => %{}},
          %{
            "name" => "t2",
            "description" => "d",
            "input_schema" => %{},
            "cache_control" => %{"type" => "ephemeral"}
          }
        ],
        system: [
          %{"type" => "text", "text" => "static", "cache_control" => %{"type" => "ephemeral"}},
          %{"type" => "text", "text" => "world", "cache_control" => %{"type" => "ephemeral"}},
          %{"type" => "text", "text" => "volatile"}
        ],
        messages: [
          %{"role" => "user", "content" => "hello"},
          %{"role" => "assistant", "content" => [%{"type" => "text", "text" => "answer"}]}
        ]
      }
    end

    test "system and tools breakpoints are present and total <= 4" do
      body = sample_body()
      assert Anthropic.breakpoints_in(body) == 3
      assert Enum.any?(body.system, &Map.has_key?(&1, "cache_control"))
      assert Enum.any?(body.tools, &Map.has_key?(&1, "cache_control"))
    end

    test "history breakpoint is off by default" do
      body = Anthropic.mark_history_cache_boundary(sample_body())
      assert body == sample_body()
      assert Anthropic.breakpoints_in(body) == 3
    end

    test "opting in marks the last history message's last block, within the 4-breakpoint cap" do
      Application.put_env(:optimal_system_agent, :anthropic_history_cache_breakpoint, true)
      body = Anthropic.mark_history_cache_boundary(sample_body())

      last = List.last(body.messages)
      assert List.last(last["content"])["cache_control"] == %{"type" => "ephemeral"}
      assert Anthropic.breakpoints_in(body) == 4
    end

    test "does not add a breakpoint past the 4-breakpoint limit" do
      Application.put_env(:optimal_system_agent, :anthropic_history_cache_breakpoint, true)

      body = sample_body()

      body = %{
        body
        | messages:
            body.messages ++
              [
                %{
                  "role" => "user",
                  "content" => [
                    %{
                      "type" => "text",
                      "text" => "extra",
                      "cache_control" => %{"type" => "ephemeral"}
                    }
                  ]
                }
              ]
      }

      # Already at 4 markers -> the last message must stay unmarked.
      out = Anthropic.mark_history_cache_boundary(body)
      assert Anthropic.breakpoints_in(out) == 4
      assert out == body
    end

    test "respects the global prompt-caching kill switch" do
      Application.put_env(:optimal_system_agent, :anthropic_history_cache_breakpoint, true)
      Application.put_env(:optimal_system_agent, :prompt_caching_enabled, false)
      assert Anthropic.mark_history_cache_boundary(sample_body()) == sample_body()
    end
  end
end
