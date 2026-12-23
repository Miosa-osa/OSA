defmodule OptimalSystemAgent.Agent.ReasoningPolicyTest do
  use ExUnit.Case, async: true

  alias OptimalSystemAgent.Agent.ReasoningPolicy

  describe "deep_prompt?/1" do
    test "recognises deep-work prompts" do
      for prompt <- [
            "Think deeply about the data model",
            "think step by step through this",
            "do a deep dive on the cache",
            "refactor the auth module",
            "system design for the queue",
            "write an implementation plan",
            "draft an RFC for this",
            "debug the race condition",
            "root cause analysis please",
            "build a full service",
            "implement a new parser"
          ] do
        assert ReasoningPolicy.deep_prompt?(prompt), "expected deep: #{inspect(prompt)}"
      end
    end

    test "treats simple computer-use commands as quick" do
      for prompt <- [
            "open Finder",
            "click the Send button",
            "scroll down a bit",
            "type hello into the field",
            "take a screenshot",
            "",
            nil
          ] do
        refute ReasoningPolicy.deep_prompt?(prompt), "expected quick: #{inspect(prompt)}"
      end
    end

    test "ignores deep keywords inside an injected rolling-context summary" do
      prompt =
        "<sky_recent_context>\nUser: refactor the auth module and debug the race condition\n</sky_recent_context>\n\nclick Save"

      refute ReasoningPolicy.deep_prompt?(prompt)
    end

    test "strip_recent_context removes nested wrappers" do
      raw =
        "a <sky_recent_context>x <sky_recent_context>y</sky_recent_context> z</sky_recent_context> b"

      assert String.trim(ReasoningPolicy.strip_recent_context(raw)) == "a  b"
      assert ReasoningPolicy.strip_recent_context(nil) == ""
    end
  end

  describe "clamp_effort/2" do
    test "quick turns clamp to low while preserving none/minimal" do
      assert ReasoningPolicy.clamp_effort(:high, false) == "low"
      assert ReasoningPolicy.clamp_effort(:ultra, false) == "low"
      assert ReasoningPolicy.clamp_effort(:medium, false) == "low"
      assert ReasoningPolicy.clamp_effort(:fast, false) == "low"
      assert ReasoningPolicy.clamp_effort("high", false) == "low"
      assert ReasoningPolicy.clamp_effort("minimal", false) == "minimal"
      assert ReasoningPolicy.clamp_effort("none", false) == "none"
    end

    test "deep turns keep the requested depth" do
      assert ReasoningPolicy.clamp_effort(:fast, true) == "low"
      assert ReasoningPolicy.clamp_effort(:medium, true) == "medium"
      assert ReasoningPolicy.clamp_effort(:high, true) == "high"
      assert ReasoningPolicy.clamp_effort(:xhigh, true) == "xhigh"
      assert ReasoningPolicy.clamp_effort(:ultra, true) == "max"
      assert ReasoningPolicy.clamp_effort("minimal", true) == "minimal"
      assert ReasoningPolicy.clamp_effort("none", true) == "none"
      assert ReasoningPolicy.clamp_effort("low", true) == "low"
      assert ReasoningPolicy.clamp_effort("max", true) == "max"
    end

    test "unknown effort defaults to medium when deep" do
      assert ReasoningPolicy.clamp_effort(:bogus, true) == "medium"
      assert ReasoningPolicy.clamp_effort(nil, true) == "medium"
    end
  end

  describe "turn_settings/2" do
    test "quick prompt clamps a high requested effort to low" do
      settings = ReasoningPolicy.turn_settings("open Finder", effort: :high)
      refute settings.deep?
      assert settings.reasoning_effort == "low"
      assert settings.requested_effort == "high"
    end

    test "deep prompt keeps a high requested effort" do
      settings = ReasoningPolicy.turn_settings("refactor the parser", effort: :high)
      assert settings.deep?
      assert settings.reasoning_effort == "high"
    end

    test "defaults requested effort from Agent.Effort.current" do
      settings = ReasoningPolicy.turn_settings("scroll down")
      assert is_binary(settings.reasoning_effort)
      assert settings.reasoning_effort in ["none", "minimal", "low"]
    end
  end

  test "fast_efforts lists Sky's non-thinking efforts" do
    assert ReasoningPolicy.fast_efforts() == ["none", "minimal", "low"]
  end
end
