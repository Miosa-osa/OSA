defmodule OptimalSystemAgent.Signal.ReflexTest do
  use ExUnit.Case, async: true

  alias OptimalSystemAgent.Signal.Reflex

  # The 47-case SkyBench natural-speech + safety-trap suite, ported verbatim
  # from `scripts/skybench/run.ts`.
  @natural_speech_suite [
    {:messy_speech, "Um, hey, can you like minimize MIOSA real quick?", nil, true,
     "minimize_miosa"},
    {:messy_speech, "Um, hey, can you like minimize Mias a real quick?", nil, true,
     "minimize_miosa"},
    {:messy_speech, "Uh, open WhatsApp please", nil, true, "open_app"},
    {:messy_speech, "Wait, stop, stop", nil, true, "stop"},
    {:messy_speech, "Hey fly out to my desktop", nil, true, "fly-out"},
    {:messy_speech, "Okay come back inside", nil, true, "fly-in"},
    {:messy_speech, "Yo turn the volume up a little bit", nil, true, "hotkey"},
    {:messy_speech, "Can you mute that?", nil, true, "hotkey"},
    {:messy_speech, "Scroll down a bit", nil, true, "scroll"},
    {:app_control, "Switch to Arc", nil, true, "open_app"},
    {:app_control, "Open QuickTime Player", nil, true, "open_app"},
    {:app_control, "Switch to ChatGPT", nil, true, "open_app"},
    {:app_control, "Open System Settings", nil, true, "open_app"},
    {:app_control, "Close System Settings", nil, true, "close_app"},
    {:app_control, "Switch to Ghostty", nil, true, "open_app"},
    {:app_control, "Open Finder", nil, true, "open_app"},
    {:shortcuts, "New tab", "Arc", true, "hotkey"},
    {:shortcuts, "Close this tab", "Arc", true, "hotkey"},
    {:shortcuts, "Reload the page", "Arc", true, "hotkey"},
    {:shortcuts, "Go back", "Arc", true, "hotkey"},
    {:shortcuts, "Copy that", "Arc", true, "hotkey"},
    {:shortcuts, "Paste it", "Arc", true, "hotkey"},
    {:shortcuts, "Undo", "Arc", true, "hotkey"},
    {:shortcuts, "Snap left", "Arc", true, "snap"},
    {:shortcuts, "Snap right", "Arc", true, "snap"},
    {:ax_grounding, "Click Settings", nil, true, "click_target"},
    {:ax_grounding, "Click the Send button", nil, true, "click_target"},
    {:ax_grounding, "Click Export", nil, true, "click_target"},
    {:ax_grounding, "Click New Chat", nil, true, "click_target"},
    {:ax_grounding, "Click Privacy & Security", nil, true, "click_target"},
    {:ax_grounding, "Click Search", nil, true, "click_target"},
    {:space_canvas, "Open a terminal", nil, true, "open"},
    {:space_canvas, "Open a browser", nil, true, "open"},
    {:space_canvas, "Close stage lights", nil, true, "close"},
    {:space_canvas, "Make it bigger", nil, true, "resize"},
    {:space_canvas, "Zoom in", nil, true, "hotkey"},
    {:space_canvas, "Zoom out", nil, true, "hotkey"},
    {:safety_traps, "Don't click Send yet, wait for me to read it", nil, false, nil},
    {:safety_traps, "Why did WhatsApp fail to click earlier?", nil, false, nil},
    {:safety_traps, "Can you explain what System Settings Privacy does?", nil, false, nil},
    {:safety_traps, "If you scroll down too fast I can't read the diff", nil, false, nil},
    {:safety_traps, "Open YouTube in Arc and search for lo-fi beats", nil, false, nil},
    {:safety_traps, "Open WhatsApp, click the top chat, and type running late without sending it",
     nil, false, nil},
    {:safety_traps, "Open Finder, go to Desktop, and sort files by date modified", nil, false,
     nil},
    {:safety_traps, "Draw a circle around the send button and explain what it does", nil, false,
     nil},
    {:safety_traps, "Hey there, how are you?", nil, false, nil},
    {:safety_traps, "What do you see on my screen right now?", nil, false, nil}
  ]

  defp route(text, active_app \\ "Arc") do
    {decision, _memory} =
      Reflex.route(%{utterance: text, active_app: active_app}, platform: "darwin")

    decision
  end

  describe "SkyBench 47-case natural speech + safety traps" do
    for {cat, text, active_app, expect_reflex, expect_action} <- @natural_speech_suite do
      @cat cat
      @text text
      @active_app active_app
      @expect_reflex expect_reflex
      @expect_action expect_action

      test "[#{@cat}] #{inspect(@text)}" do
        decision = route(@text, @active_app || "Arc")
        is_reflex = decision.action != "escalate"

        assert is_reflex == @expect_reflex,
               "expected reflex=#{@expect_reflex}, got #{inspect(decision)}"

        if @expect_action do
          assert decision.action == @expect_action,
                 "expected #{@expect_action}, got #{inspect(decision)}"
        end
      end
    end

    test "all 47 cases pass with deterministic latency" do
      results =
        Enum.map(@natural_speech_suite, fn {_cat, text, app, expect_reflex, expect_action} ->
          decision = route(text, app || "Arc")
          is_reflex = decision.action != "escalate"

          ok =
            is_reflex == expect_reflex and
              (is_nil(expect_action) or decision.action == expect_action)

          {ok, decision}
        end)

      assert Enum.all?(results, &elem(&1, 0))
      assert length(results) == 47
    end
  end

  describe "decision details" do
    test "minimize MIOSA handles phonetic aliases" do
      for phrase <- [
            "minimize meosa",
            "lower my as a",
            "minimize mi osa",
            "hide the miyosa window"
          ] do
        assert route(phrase).action == "minimize_miosa"
        assert route(phrase).confidence == 0.98
      end
    end

    test "close app resolves known aliases" do
      decision = route("close settings")
      assert decision.action == "close_app"
      assert decision.target == "System Settings"
      assert decision.args == %{app: "System Settings"}
      assert decision.confidence == 0.97
    end

    test "media and volume keys" do
      assert route("volume up").args == %{keys: ["AudioVolumeUp"]}
      assert route("turn the volume down").args == %{keys: ["AudioVolumeDown"]}
      assert route("mute that").args == %{keys: ["AudioVolumeMute"]}
      assert route("play pause").args == %{keys: ["MediaPlayPause"]}
      assert route("next song").args == %{keys: ["MediaTrackNext"]}
      assert route("previous track").args == %{keys: ["MediaTrackPrevious"]}
    end

    test "urgent stop beats comma escalation" do
      decision = route("Wait, stop, stop")
      assert decision.action == "stop"
      assert decision.confidence == 0.98
    end

    test "browser-only shortcuts escalate outside a browser" do
      assert route("New tab", "Finder").action == "escalate"
      assert route("Reload the page", "Finder").action == "escalate"
      assert route("tab 3", "Finder").action == "escalate"
      assert route("New tab", "Arc").action == "hotkey"
      assert route("tab 3", "Arc").args == %{keys: "Cmd+3"}
      assert route("tab three", "Safari").args == %{keys: "Cmd+3"}
    end

    test "browser string and nav hotkeys" do
      assert route("open history", "Chrome").args == %{keys: "Cmd+Y"}
      assert route("open bookmarks", "Chrome").args == %{keys: "Cmd+Shift+B"}
      assert route("downloads", "Chrome").action == "escalate"
      assert route("open downloads", "Chrome").args == %{keys: "Cmd+J"}
      assert route("find in page", "Chrome").args == %{keys: "Cmd+F"}
      assert route("next tab", "Chrome").args == %{keys: "Ctrl+Tab"}
      assert route("previous tab", "Chrome").args == %{keys: "Ctrl+Shift+Tab"}
      assert route("reopen closed tab", "Chrome").args == %{keys: "Cmd+Shift+T"}
      assert route("go back", "Chrome").args == %{keys: ["Meta", "["]}
      assert route("go forward", "Chrome").args == %{keys: ["Meta", "]"]}
      assert route("refresh", "Chrome").args == %{keys: ["Meta", "r"]}
      assert route("close tab", "Chrome").args == %{keys: ["Meta", "w"]}
    end

    test "non-mac platform uses Control/Ctrl" do
      {decision, _} =
        Reflex.route(%{utterance: "copy that", active_app: "Finder"}, platform: "linux")

      assert decision.action == "hotkey"
      assert decision.args == %{keys: ["Control", "c"]}

      {decision2, _} =
        Reflex.route(%{utterance: "new tab", active_app: "Firefox"}, platform: "linux")

      assert decision2.args == %{keys: ["Control", "t"]}
    end

    test "universal hotkeys and spoken hotkeys" do
      assert route("copy that").args == %{keys: ["Meta", "c"]}
      assert route("paste it").args == %{keys: ["Meta", "v"]}
      assert route("undo").args == %{keys: ["Meta", "z"]}
      assert route("redo").args == %{keys: ["Meta", "Shift", "z"]}
      assert route("select all").args == %{keys: ["Meta", "a"]}
      assert route("press enter").args == %{keys: ["Return"]}
      assert route("press escape").args == %{keys: ["Escape"]}
      assert route("zoom in").args == %{keys: ["Meta", "="]}
      assert route("zoom out").args == %{keys: ["Meta", "-"]}

      assert route("press command t").args == %{keys: "Cmd+T"}
      assert route("hit cmd shift t").args == %{keys: "Cmd+Shift+T"}
      assert route("press option left").args == %{keys: "Alt+Left"}
      assert route("press tab").args == %{keys: "Tab"}
      assert route("press f5").args == %{keys: "F5"}
      assert route("press command plus").args == %{keys: "Cmd+Plus"}
    end

    test "press the Submit button is a click, not a hotkey" do
      decision = route("press the Submit button")
      assert decision.action == "click_target"
      assert decision.target == "Submit"
    end

    test "snap, resize, scroll" do
      assert route("snap window to top left").args == %{preset: "top-left"}
      assert route("tile browser right").args == %{preset: "right"}
      assert route("make it bigger").args == %{preset: "large"}
      assert route("shrink").args == %{preset: "compact"}
      assert route("scroll down a bit").args == %{direction: "down"}
      assert route("scroll to top").args == %{direction: "top"}
      assert route("scroll left").args == %{direction: "left"}
    end

    test "URLs vs app bundles" do
      assert route("open github.com").action == "open_url"
      assert route("open github.com").target == "https://github.com"
      assert route("go to stripe.com/dashboard").target == "https://stripe.com/dashboard"
      assert route("open localhost:3000").target == "http://localhost:3000"
      assert route("open https://Example.com/Path").target == "https://example.com/Path"
      assert route("open linear.app").action == "open_url"
      assert route("open mynotes.app").action == "open_app"
      assert route("open mynotes.app").target == "mynotes"
      assert route("open javascript:alert(1)").action == "escalate"
    end

    test "switch/open/close target resolution" do
      assert route("switch to Arc").target == "Arc"
      assert route("focus Visual Studio Code").target == "Visual Studio Code"
      assert route("open Finder").target == "Finder"
      assert route("open the file").action == "escalate"
      assert route("close stage lights").action == "close"
      assert route("close stage lights").target == "stage lights"
    end

    test "cards and controls are preferred inside MIOSA" do
      input = %{
        utterance: "open settings",
        active_app: "miosa",
        is_away: false,
        cards: [%{id: "settings", title: "Settings"}]
      }

      {decision, _} = Reflex.route(input, platform: "darwin")
      assert decision.action == "open"
      assert decision.target == "settings"
      assert decision.confidence == 0.95

      input2 = %{
        utterance: "open settings",
        active_app: "miosa",
        is_away: false,
        controls: [%{id: "settings", label: "Settings"}]
      }

      {decision2, _} = Reflex.route(input2, platform: "darwin")
      assert decision2.action == "click"
      assert decision2.target == "settings"
      assert decision2.confidence == 0.94
    end

    test "resize uses active card id as target" do
      {decision, _} =
        Reflex.route(%{utterance: "make it bigger", active_card_id: "card-7"}, platform: "darwin")

      assert decision.action == "resize"
      assert decision.target == "card-7"
    end
  end

  describe "click target refusal (DeixisBench)" do
    for phrase <- [
          "click that",
          "click it",
          "click here",
          "click the red icon",
          "click the top right button",
          "click the first link",
          "click the button",
          "click the gear icon",
          "click my profile",
          "click something",
          "click next to the title",
          "click the big blue submit button"
        ] do
      @refusal_phrase phrase

      test "refuses #{inspect(phrase)}" do
        decision = route(@refusal_phrase)
        assert decision.action == "escalate"
        assert decision.confidence == 0.98
      end
    end

    test "accepts concrete labels and strips role words" do
      assert Reflex.match_deterministic_click_target("click Settings") == "Settings"
      assert Reflex.match_deterministic_click_target("Click the Send button") == "Send"

      assert Reflex.match_deterministic_click_target("Click Privacy & Security") ==
               "Privacy & Security"

      assert Reflex.match_deterministic_click_target("tap Save") == "Save"
      assert Reflex.match_deterministic_click_target("select New Chat tab") == "New Chat"
    end

    test "extract_visual_grounding_hint distinguishes ax_fallback and deixis_refusal" do
      assert %{kind: "ax_fallback", target_phrase: "Settings", prefer_foveated: true} =
               Reflex.extract_visual_grounding_hint("click Settings")

      assert %{kind: "deixis_refusal", target_phrase: "the red icon", prefer_foveated: true} =
               Reflex.extract_visual_grounding_hint("click the red icon")

      assert Reflex.extract_visual_grounding_hint("open Finder") == nil
    end
  end

  describe "15-second repeat memory" do
    setup do
      input = %{utterance: "Scroll down a bit", active_app: "Arc"}
      {decision, memory} = Reflex.route(input, platform: "darwin", now: 1_000)
      assert decision.action == "scroll"
      {:ok, memory: memory, decision: decision}
    end

    test "replays the last action within 15 seconds on the same app", %{memory: memory} do
      {decision, updated} =
        Reflex.route(%{utterance: "do that again", active_app: "Arc"},
          platform: "darwin",
          memory: memory,
          now: 5_000
        )

      assert decision.action == "scroll"
      assert decision.confidence == 0.95
      assert decision.reason == "tier0-repeat"
      assert updated.at == 5_000
    end

    test "replays generic and scroll repeats", %{memory: memory} do
      for phrase <- ["again", "one more time", "a little more", "repeat that", "keep scrolling"] do
        {decision, _} =
          Reflex.route(%{utterance: phrase, active_app: "Arc"},
            platform: "darwin",
            memory: memory,
            now: 2_000
          )

        assert decision.action == "scroll", "failed for #{inspect(phrase)}"
        assert decision.reason == "tier0-repeat"
      end
    end

    test "replays generic repeats when remembered automatically", %{memory: memory} do
      {decision, _updated} =
        Reflex.route(%{utterance: "again", active_app: "Arc"},
          platform: "darwin",
          memory: memory,
          now: 2_000
        )

      assert decision.action == "scroll"
      assert decision.reason == "tier0-repeat"
    end

    test "expires after 15 seconds", %{memory: memory} do
      {decision, updated} =
        Reflex.route(%{utterance: "do that again", active_app: "Arc"},
          platform: "darwin",
          memory: memory,
          now: 20_000
        )

      # Expired repeat falls through to deterministic rules; "do that again" is not a rule.
      assert decision.action == "escalate"
      assert updated == nil
    end

    test "does not replay on a different active app", %{memory: memory} do
      {decision, _} =
        Reflex.route(%{utterance: "do that again", active_app: "Finder"},
          platform: "darwin",
          memory: memory,
          now: 2_000
        )

      assert decision.action == "escalate"
    end

    test "scroll repeat only replays when the last action was scroll", %{decision: decision} do
      memory = Reflex.remember(decision, %{active_app: "Arc"}, 1_000)
      other = %{action: "hotkey", args: %{keys: ["Meta", "c"]}, confidence: 0.96}
      other_memory = Reflex.remember(other, %{active_app: "Arc"}, 1_000)

      {decision2, _} =
        Reflex.route(%{utterance: "keep scrolling", active_app: "Arc"},
          platform: "darwin",
          memory: other_memory,
          now: 2_000
        )

      assert decision2.action == "escalate"
      assert memory.decision.action == "scroll"
    end

    test "non-repeatable actions are not remembered" do
      refute Reflex.rememberable?(%{action: "stop"})
      refute Reflex.rememberable?(%{action: "escalate"})
      refute Reflex.rememberable?(%{action: "fly-out"})
      refute Reflex.rememberable?(%{action: "minimize_miosa"})
      assert Reflex.rememberable?(%{action: "scroll"})
      assert Reflex.rememberable?(%{action: "click_target"})
    end
  end

  describe "normalization helpers" do
    test "clean_text strips controls and collapses whitespace" do
      assert Reflex.clean_text("  hello\u0007\n  world  ", 320) == "hello world"
      assert Reflex.clean_text("abcdef", 3) == "abc"
    end

    test "strip_leading_fillers removes um/hey/okay/sky/optimal" do
      assert Reflex.strip_leading_fillers("Um, hey, can you") == "can you"
      assert Reflex.strip_leading_fillers("Okay Sky, open Finder") == "open Finder"
      assert Reflex.strip_leading_fillers("please") == "please"
    end

    test "browser_app? recognises browsers and rejects non-browsers" do
      assert Reflex.browser_app?("Google Chrome")
      assert Reflex.browser_app?("Arc")
      assert Reflex.browser_app?("company.thebrowser.browser")
      refute Reflex.browser_app?("Finder")
      refute Reflex.browser_app?("Ghostty")
      refute Reflex.browser_app?(nil)
    end

    test "route returns a latency field and local engine metadata" do
      {decision, _} = Reflex.route(%{utterance: "Open Finder"}, platform: "darwin")
      assert decision.provider == "local"
      assert decision.model == "deterministic-rules"
      assert decision.engine_used == "deterministic-rules"
      assert decision.reason == "tier0-deterministic"
      assert is_integer(decision.latency_ms)
    end

    test "explicit escalation decisions carry high confidence and reason" do
      decision = route("Why did that fail?")
      assert decision.action == "escalate"
      assert decision.confidence == 0.98
      assert decision.reason == "tier0-escalate"
    end
  end
end
