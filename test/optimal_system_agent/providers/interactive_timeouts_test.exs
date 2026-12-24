defmodule OptimalSystemAgent.Providers.InteractiveTimeoutsTest do
  @moduledoc """
  SP-7: stream idle timeout and retry budget are mode/effort-aware. Fast /
  interactive turns fail fast (60 s idle, 2-3 attempts); long-running agents
  keep the long defaults.
  """
  use ExUnit.Case, async: false

  alias OptimalSystemAgent.Agent.Effort
  alias OptimalSystemAgent.Agent.Loop.LLMClient
  alias OptimalSystemAgent.Providers.Resilience

  defp no_sleep, do: fn _ms -> :ok end

  describe "Resilience interactive retry profile" do
    test "default (long-running) budget is unchanged" do
      assert Resilience.max_attempts_for([]) == Resilience.max_attempts()
      refute Resilience.interactive?([])
    end

    test "interactive profile caps attempts at 3" do
      assert Resilience.interactive?(retry_profile: :interactive)
      assert Resilience.interactive?(interactive?: true)
      assert Resilience.interactive?(effort: :fast)
      assert Resilience.interactive?(effort: "fast")

      assert Resilience.max_attempts_for(retry_profile: :interactive) == 3
      assert Resilience.max_attempts_for(effort: :fast) == 3
    end

    test "an explicit :max_attempts always wins over the profile" do
      assert Resilience.max_attempts_for(retry_profile: :interactive, max_attempts: 7) == 7
    end

    test "with_retry stops after 3 attempts in the interactive profile" do
      {:ok, counter} = Agent.start_link(fn -> 0 end)

      result =
        Resilience.with_retry(
          fn ->
            Agent.update(counter, &(&1 + 1))
            {:error, {:http_error, 503, "busy"}}
          end,
          sleep: no_sleep(),
          retry_profile: :interactive
        )

      assert result == {:error, {:http_error, 503, "busy"}}
      assert Agent.get(counter, & &1) == 3
    end

    test "config can tune the interactive attempt budget" do
      prev = Application.get_env(:optimal_system_agent, :interactive_max_attempts)
      Application.put_env(:optimal_system_agent, :interactive_max_attempts, 2)

      on_exit(fn ->
        case prev do
          nil -> Application.delete_env(:optimal_system_agent, :interactive_max_attempts)
          v -> Application.put_env(:optimal_system_agent, :interactive_max_attempts, v)
        end
      end)

      assert Resilience.max_attempts_for(retry_profile: :interactive) == 2
    end
  end

  describe "LLMClient interactive request profile" do
    test "interactive signals are recognised, ordinary requests are not" do
      Effort.with_process_override(:medium, fn ->
        refute LLMClient.interactive_request?([])
        refute LLMClient.interactive_request?(effort: :high)
        assert LLMClient.interactive_request?(retry_profile: :interactive)
        assert LLMClient.interactive_request?(effort: :fast)
      end)
    end

    test "an explicit fast request is interactive with a 60s receive timeout" do
      Effort.with_process_override(:medium, fn ->
        opts = LLMClient.maybe_put_request_profile(temperature: 0.2, effort: :fast)
        assert opts[:retry_profile] == :interactive
        assert opts[:receive_timeout] == 60_000
      end)
    end

    test "medium effort leaves request opts untouched" do
      Effort.with_process_override(:medium, fn ->
        assert LLMClient.maybe_put_request_profile(temperature: 0.2) == [temperature: 0.2]
      end)
    end

    test "idle timeout: 300s default, 60s interactive, explicit wins" do
      Effort.with_process_override(:medium, fn ->
        assert LLMClient.request_idle_timeout_ms([], "claude-sonnet-4-6") == 300_000
        assert LLMClient.request_idle_timeout_ms([retry_profile: :interactive], "m") == 60_000
        assert LLMClient.request_idle_timeout_ms([idle_timeout: 1_234], "m") == 1_234

        # Cloud reasoning model keeps its 120s window, floored to 60s interactive.
        assert LLMClient.request_idle_timeout_ms([], "glm-5.2:cloud") == 120_000

        assert LLMClient.request_idle_timeout_ms([retry_profile: :interactive], "glm-5.2:cloud") ==
                 60_000
      end)
    end

    # Every tool-loop continuation runs at ambient :fast. A local model reading
    # a large tool result there needs the full window.
    test "ambient fast effort keeps the patient limits" do
      Effort.with_process_override(:fast, fn ->
        refute LLMClient.interactive_request?([])
        assert LLMClient.maybe_put_request_profile(temperature: 0.2) == [temperature: 0.2]
        assert LLMClient.request_idle_timeout_ms([], "claude-sonnet-4-6") == 300_000
      end)
    end
  end
end
