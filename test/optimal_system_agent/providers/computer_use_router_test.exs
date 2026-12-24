defmodule OptimalSystemAgent.Providers.ComputerUseRouterTest do
  use ExUnit.Case, async: false

  alias OptimalSystemAgent.Providers.ComputerUseRouter, as: Router
  alias OptimalSystemAgent.Providers.StepRouter

  setup do
    previous_enabled = Application.fetch_env(:optimal_system_agent, :computer_use_routing_enabled)
    previous_step = Application.fetch_env(:optimal_system_agent, :step_routing_enabled)
    Application.put_env(:optimal_system_agent, :step_routing_enabled, false)
    Application.delete_env(:optimal_system_agent, :computer_use_routing_enabled)
    Router.clear_previous_action()

    on_exit(fn ->
      restore(:computer_use_routing_enabled, previous_enabled)
      restore(:step_routing_enabled, previous_step)
      Router.clear_previous_action()
    end)

    :ok
  end

  defp restore(key, {:ok, v}), do: Application.put_env(:optimal_system_agent, key, v)
  defp restore(key, :error), do: Application.delete_env(:optimal_system_agent, key)

  defp cu_state(overrides \\ %{}) do
    Map.merge(
      %{
        session_id: "cu-router-#{System.unique_integer([:positive])}",
        provider: :openai,
        model: "gpt-5",
        iteration: 1,
        tools: [%{name: "computer_use"}],
        tool_profile: :computer_use,
        messages: [%{role: "user", content: "click the Save button"}]
      },
      overrides
    )
  end

  defp with_prior_call(state, name, args \\ %{}) do
    tool_calls = [%{id: "call_1", name: name, arguments: args}]
    messages = Map.get(state, :messages, [])

    Map.put(
      state,
      :messages,
      messages ++ [%{role: "assistant", content: "", tool_calls: tool_calls}]
    )
  end

  test "iteration 0 stays on the strong model as planner" do
    decision = Router.decide(cu_state(%{iteration: 0}))
    assert decision.route == :strong
    assert decision.role == :planner
    assert decision.reason == :turn_start
    assert decision.model == "gpt-5"
  end

  test "deep prompts stay on the strong planner model" do
    state =
      cu_state(%{
        messages: [%{role: "user", content: "refactor the auth module"}]
      })
      |> with_prior_call("computer_use", %{"action" => "get_tree"})

    decision = Router.decide(state)
    assert decision.route == :strong
    assert decision.role == :planner
    assert decision.reason == :deep_prompt
  end

  test "thinking continuation stays on the strong model" do
    state =
      cu_state(%{
        messages: [
          %{
            role: "assistant",
            content: "",
            tool_calls: [%{id: "c1", name: "computer_use", arguments: %{"action" => "get_tree"}}],
            thinking_blocks: [%{type: "thinking", thinking: "...", signature: "sig"}]
          }
        ]
      })

    decision = Router.decide(state)
    assert decision.route == :strong
    assert decision.reason == :thinking_continuity
  end

  test "after a grounding action routes to the fast model as grounder" do
    for action <- ["get_tree", "screenshot", "find", "wait_for", "settle"] do
      state = cu_state() |> with_prior_call("computer_use", %{"action" => action})
      decision = Router.decide(state)

      assert decision.route == :fast, "expected fast after #{action}"
      assert decision.role == :grounder
      assert decision.reason == :cu_grounding_action
      assert decision.provider == :openai
      assert decision.model == "gpt-4.1-mini"
    end
  end

  test "after a simple input action routes to the fast model" do
    for action <- ["click", "type", "key", "scroll", "drag"] do
      state = cu_state() |> with_prior_call("computer_use", %{"action" => action})
      decision = Router.decide(state)

      assert decision.route == :fast, "expected fast after #{action}"
      assert decision.role == :grounder
    end
  end

  test "after a planning/batch act call stays on the strong model" do
    state = cu_state() |> with_prior_call("computer_use", %{"action" => "act"})
    decision = Router.decide(state)
    assert decision.route == :strong
    assert decision.reason == :planning_or_risky_step
  end

  test "after a risky non-CU tool stays on the strong model" do
    state = cu_state() |> with_prior_call("shell_execute", %{"command" => "ls"})
    decision = Router.decide(state)
    assert decision.route == :strong
    assert decision.reason == :planning_or_risky_step
  end

  test "after a mechanical read tool routes fast" do
    state =
      cu_state(%{tools: [%{name: "computer_use"}, %{name: "file_read"}]})
      |> with_prior_call("file_read", %{"path" => "/tmp/x"})

    decision = Router.decide(state)
    assert decision.route == :fast
    assert decision.role == :grounder
    assert decision.reason == :mechanical_tool_mix
  end

  test "no prior tool calls stays on the strong model" do
    decision = Router.decide(cu_state())
    assert decision.route == :strong
    assert decision.reason == :no_prior_tools
  end

  test "fast model defaults per provider" do
    assert Router.fast_model_for(:openai, %{}) == "gpt-4.1-mini"
    assert Router.fast_model_for(:gemini, %{}) == "gemini-2.5-flash"
    assert Router.fast_model_for(:deepseek, %{}) == "deepseek-chat"
    assert Router.fast_model_for(:anthropic, %{}) == "claude-haiku-4-5"
    assert Router.fast_model_for(:openai, %{}, fast_model: "custom-fast") == "custom-fast"

    assert Router.fast_model_for(:openai, %{computer_use_fast_model: "state-fast"}) ==
             "state-fast"
  end

  test "previous_action option overrides message inspection" do
    state = cu_state() |> with_prior_call("computer_use", %{"action" => "act"})
    decision = Router.decide(state, previous_action: "screenshot")
    assert decision.route == :fast
    assert decision.role == :grounder
  end

  test "disabled routing keeps strong model" do
    state = cu_state() |> with_prior_call("computer_use", %{"action" => "get_tree"})
    decision = Router.decide(state, enabled: false)
    assert decision.route == :strong
    assert decision.reason == :disabled
  end

  test "non-computer-use state delegates to StepRouter" do
    state = %{
      session_id: "non-cu-#{System.unique_integer([:positive])}",
      provider: :anthropic,
      model: "claude-sonnet-5",
      iteration: 1,
      tools: [%{name: "file_read"}],
      messages: [
        %{
          role: "assistant",
          content: "",
          tool_calls: [%{id: "c1", name: "file_read", arguments: %{}}]
        }
      ]
    }

    decision = Router.decide(state)
    assert decision.route == :strong
    assert decision.reason == :disabled
    assert decision.role == :planner
    refute Router.computer_use_state?(state)
  end

  test "non-computer-use state delegates to enabled StepRouter" do
    Application.put_env(:optimal_system_agent, :step_routing_enabled, true)

    state = %{
      session_id: "non-cu-#{System.unique_integer([:positive])}",
      provider: :anthropic,
      model: "claude-sonnet-5",
      iteration: 1,
      tools: [%{name: "file_read"}],
      messages: [
        %{
          role: "assistant",
          content: "",
          tool_calls: [%{id: "c1", name: "file_read", arguments: %{}}]
        }
      ]
    }

    decision = Router.decide(state)
    assert decision.route == :fast
    assert decision.reason == :mechanical_tool_mix
    assert StepRouter.fast_model_for(:anthropic, state) == "claude-haiku-4-5"
  end

  test "apply/2 swaps provider/model for fast decisions and restores" do
    state = cu_state() |> with_prior_call("computer_use", %{"action" => "get_tree"})
    decision = Router.decide(state)
    assert decision.route == :fast

    {call_state, restore} = Router.apply(state, decision)
    assert call_state.provider == :openai
    assert call_state.model == "gpt-4.1-mini"

    restored = restore.(call_state)
    assert restored.model == "gpt-5"
  end

  test "apply/2 is a no-op for strong decisions" do
    state = cu_state(%{iteration: 0})
    decision = Router.decide(state)
    {call_state, restore} = Router.apply(state, decision)
    assert call_state == state
    assert restore.(call_state) == state
  end

  test "effort_preset maps fast to computer_use_quick and strong to planner" do
    assert Router.effort_preset(%{route: :fast}) == :computer_use_quick
    assert Router.effort_preset(%{route: :strong}) == :computer_use_planner
  end

  test "computer_use_state? detects profile, flags and computer_use-only prior call" do
    assert Router.computer_use_state?(%{tool_profile: :computer_use})
    assert Router.computer_use_state?(%{computer_use: true})
    assert Router.computer_use_state?(%{computer_use_routing: true})
    assert Router.computer_use_state?(with_prior_call(%{}, "computer_use"))
    refute Router.computer_use_state?(%{})
  end

  test "simple_cu_action? / planning_cu_action? classification" do
    assert Router.simple_cu_action?("get_tree")
    assert Router.simple_cu_action?(:click)
    assert Router.simple_cu_action?("screenshot")
    refute Router.simple_cu_action?("act")
    refute Router.simple_cu_action?("launch")

    assert Router.planning_cu_action?("act")
    refute Router.planning_cu_action?("click")
  end
end
