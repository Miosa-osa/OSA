defmodule OptimalSystemAgent.Agent.ReflexFastPathTest do
  use ExUnit.Case, async: false

  alias OptimalSystemAgent.Agent.ReflexFastPath

  defp state(text, overrides \\ %{}) do
    Map.merge(
      %{
        session_id: "reflex-fast-#{System.unique_integer([:positive])}",
        messages: [%{role: "user", content: text}],
        active_app: "Arc"
      },
      overrides
    )
  end

  setup do
    on_exit(fn -> :ok end)
    :ok
  end

  test "handles a simple open-app command" do
    assert {:handled, decision} =
             ReflexFastPath.intercept(state("Open Finder"), platform: "darwin")

    assert decision.action == "open_app"
    assert decision.target == "Finder"
  end

  test "handles a browser hotkey when the active app is a browser" do
    assert {:handled, %{action: "hotkey", args: %{keys: ["Meta", "t"]}}} =
             ReflexFastPath.intercept(state("New tab"), platform: "darwin")
  end

  test "passes safety traps through to the LLM" do
    for trap <- [
          "Don't click Send yet, wait for me to read it",
          "Why did WhatsApp fail to click earlier?",
          "What do you see on my screen right now?",
          "Open YouTube in Arc and search for lo-fi beats"
        ] do
      assert ReflexFastPath.intercept(state(trap), platform: "darwin") == :passthrough
    end
  end

  test "passes through empty or missing user messages" do
    assert ReflexFastPath.intercept(%{messages: []}) == :passthrough

    assert ReflexFastPath.intercept(%{messages: [%{role: "assistant", content: "hi"}]}) ==
             :passthrough

    assert ReflexFastPath.intercept(state("   ")) == :passthrough
  end

  test "ignores scaffold user messages" do
    st =
      state("placeholder", %{
        messages: [
          %{role: "user", content: "Open Finder"},
          %{role: "user", content: "[Request interrupted by user]", scaffold: true}
        ]
      })

    assert {:handled, %{action: "open_app", target: "Finder"}} =
             ReflexFastPath.intercept(st, platform: "darwin")
  end

  test "reads multimodal content blocks" do
    st =
      state("x", %{
        messages: [
          %{role: "user", content: [%{type: "text", text: "scroll down"}, %{type: "image"}]}
        ]
      })

    assert {:handled, %{action: "scroll", args: %{direction: "down"}}} =
             ReflexFastPath.intercept(st, platform: "darwin")
  end

  test "repeat memory persists across intercept calls within 15s" do
    sid = "reflex-repeat-#{System.unique_integer([:positive])}"
    st = state("Scroll down a bit", %{session_id: sid})

    assert {:handled, %{action: "scroll"}} =
             ReflexFastPath.intercept(st, platform: "darwin", now: 10_000)

    st2 = state("again", %{session_id: sid})

    assert {:handled, %{action: "scroll", reason: "tier0-repeat"}} =
             ReflexFastPath.intercept(st2, platform: "darwin", now: 12_000)

    # Expired after 15 s.
    st3 = state("again", %{session_id: sid})
    assert ReflexFastPath.intercept(st3, platform: "darwin", now: 40_000) == :passthrough

    on_exit(fn -> ReflexFastPath.clear_memory(sid) end)
  end

  test "explicit memory option bypasses ETS" do
    memory = %{
      at: 1_000,
      active_app: "Arc",
      decision: %{action: "scroll", args: %{direction: "down"}, confidence: 0.96}
    }

    st = state("do that again")

    assert {:handled, %{action: "scroll", reason: "tier0-repeat"}} =
             ReflexFastPath.intercept(st,
               platform: "darwin",
               memory: memory,
               now: 2_000
             )
  end

  test "maps decisions to computer_use calls" do
    assert ReflexFastPath.to_computer_use_call(%{action: "open_app", target: "Finder"}) ==
             %{"action" => "launch", "app" => "Finder"}

    assert ReflexFastPath.to_computer_use_call(%{
             action: "hotkey",
             args: %{keys: ["Meta", "t"]}
           }) == %{"action" => "key", "text" => "Meta+t"}

    assert ReflexFastPath.to_computer_use_call(%{
             action: "scroll",
             args: %{direction: "down"}
           }) == %{"action" => "scroll", "direction" => "down"}

    assert ReflexFastPath.to_computer_use_call(%{action: "stop"}) == nil
  end

  test "fast_response renders a human-readable line" do
    assert ReflexFastPath.fast_response(%{action: "open_app", target: "Finder"}) ==
             "Opening Finder."

    assert ReflexFastPath.fast_response(%{action: "scroll", args: %{direction: "up"}}) ==
             "Scrolling up."

    assert ReflexFastPath.fast_response(%{action: "hotkey", args: %{keys: "Cmd+T"}}) ==
             "Pressed Cmd+T."
  end

  test "uses active_app override" do
    st = state("New tab", %{active_app: "Finder"})
    assert ReflexFastPath.intercept(st, platform: "darwin") == :passthrough

    assert {:handled, %{action: "hotkey"}} =
             ReflexFastPath.intercept(st, platform: "darwin", active_app: "Arc")
  end
end
