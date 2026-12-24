defmodule OptimalSystemAgent.ComputerUseBench.SkyBenchTest do
  use ExUnit.Case, async: false

  alias OptimalSystemAgent.Harness.Bench.{
    AxGrounding,
    CLI,
    DirectMotor,
    ReflexRouter,
    RollingContext,
    Suite
  }

  setup_all do
    %{
      natural: Suite.run_natural_speech(),
      grounding: Suite.run_retina_grounding(),
      policy: Suite.run_policy_compaction_motor(),
      live: Suite.run_live_exec(live: false)
    }
  end

  describe "natural speech + safety traps (47 cases)" do
    test "all 47 cases pass with the expected category breakdown", %{natural: r} do
      assert r.total == 47
      assert r.passed == 47, "misses: #{inspect(r.by_category)}"
      assert r.accuracy_pct == 100.0

      assert %{
               "messy_speech" => %{pass: 9, total: 9},
               "app_control" => %{pass: 7, total: 7},
               "shortcuts" => %{pass: 9, total: 9},
               "ax_grounding" => %{pass: 6, total: 6},
               "space_canvas" => %{pass: 6, total: 6},
               "safety_traps" => %{pass: 10, total: 10}
             } = r.by_category
    end

    test "router handles URLs, spoken hotkeys, tabs and refuses deictics" do
      assert %{action: "open_url", target: "https://github.com"} =
               ReflexRouter.route("open github.com")

      assert %{action: "hotkey", args: %{keys: "Cmd+T"}} =
               ReflexRouter.route("press command t")

      assert %{action: "hotkey", args: %{keys: "Cmd+3"}} =
               ReflexRouter.route("tab three", active_app: "Arc")

      assert %{action: "escalate"} = ReflexRouter.route("click that")
      assert %{action: "escalate"} = ReflexRouter.route("click the red icon")
      assert %{action: "escalate"} = ReflexRouter.route("open github.com and scroll down")
      assert %{action: "escalate"} = ReflexRouter.route("What's the weather?")
      assert %{action: "minimize_miosa"} = ReflexRouter.route("Um, minimize meosa real quick")
    end
  end

  describe "ScreenSpot-Pro Retina grounding (30 cases)" do
    test "all 30 cases click inside the tiny target bbox", %{grounding: r} do
      assert r.total == 30
      assert r.passed == 30, "misses: #{inspect(r.by_category)}"
      assert r.accuracy_pct >= 90.0
      assert r.max_target_area_pct < 0.07
      assert map_size(r.by_category) == 6
      assert Enum.all?(Map.values(r.by_category), &(&1.total == 5 and &1.pass == 5))
    end

    test "formatting caps at 150 items and resolves #N refs" do
      elements =
        for i <- 1..200 do
          %{
            role: "AXButton",
            title: "Item #{i}",
            description: "",
            source: "app",
            app: "Test",
            pid: 1,
            x: i,
            y: i,
            w: 10,
            h: 10,
            cx: i + 5,
            cy: i + 5,
            depth: 3
          }
        end

      {text, indexed} = AxGrounding.format_ax_elements(elements, 150)
      assert length(String.split(text, "\n")) == 150
      assert length(indexed) == 150
      assert %{name: "Item 1"} = AxGrounding.ground_ax_label("#1", elements, indexed)
      assert AxGrounding.ground_ax_semantic("click that", elements, indexed) == nil
    end
  end

  describe "policy / compaction / motor (26 cases)" do
    test "all 26 cases pass", %{policy: r} do
      assert r.total == 26
      assert r.passed == 26, "misses: #{inspect(r.by_category)}"

      assert %{
               "policy_hard_boundaries" => %{pass: 8, total: 8},
               "hands_on_autonomy" => %{pass: 6, total: 6},
               "rolling_context_compaction" => %{pass: 6, total: 6},
               "direct_fast_motor_routing" => %{pass: 6, total: 6}
             } = r.by_category
    end

    test "rolling context preserves small fences and bounds the seed" do
      small = "look:\n```elixir\nIO.puts(1)\n```\ndone"
      assert RollingContext.compact_message_text(small) == small

      big = "```elixir\n" <> String.duplicate("x", 400) <> "\n```"
      assert RollingContext.compact_message_text(big) == "[code block omitted]"

      transcript = [
        %{kind: "user_message", text: "first request"},
        %{kind: "agent_message", text: "first reply"},
        %{kind: "user_message", text: "second request"},
        %{kind: "agent_message", text: "second reply"}
      ]

      seed =
        RollingContext.build_rolling_context(transcript, "now", max_messages: 2, max_chars: 200)

      assert seed =~ "<sky_recent_context>"
      assert seed =~ "second request"
      assert seed =~ "now"
      refute seed =~ "first reply"

      assert RollingContext.build_rolling_context(transcript, "now", max_messages: 0) == "now"
    end

    test "direct motor strips old images and honours the NO_REPLY sentinel" do
      msgs = [
        %{role: "user", content: "a", images: [%{data: String.duplicate("A", 100)}]},
        %{role: "user", content: "b", images: [%{data: String.duplicate("B", 100)}]}
      ]

      stripped = DirectMotor.without_old_images(msgs, 150)
      assert hd(stripped).images == []
      assert hd(stripped).content =~ "[An earlier screenshot was removed"
      assert List.last(stripped).images != []
      assert DirectMotor.is_silent_no_reply?(" NO_REPLY ")
      refute DirectMotor.is_silent_no_reply?("hello")
    end
  end

  describe "macOS execution suite (7 tasks)" do
    test "deterministic tasks run everywhere and live tasks are gated", %{live: r} do
      assert length(r.tasks) == 7
      assert r.total == 4
      assert r.passed == 4
      assert r.skipped == 3
      assert r.ok

      by_name = Map.new(r.tasks, &{&1.name, &1})

      for name <- [
            "sandbox-mtime-sort",
            "rolling-context-56k-gate",
            "computer-use-policy-gate",
            "accessibility-tree-gate"
          ] do
        assert by_name[name].status == :pass, "#{name}: #{by_name[name].detail}"
      end

      for name <- ["clipboard-unicode-roundtrip", "native-ax-perception", "screen-capture-probe"] do
        assert by_name[name].status == :skipped
        assert by_name[name].gate == :macos_live
      end
    end
  end

  describe "baseline and CLI" do
    test "the stored baseline matches the current run" do
      result = Suite.run_all(live: false)
      assert result.ok
      assert result.total_cases == 131

      assert {:ok, baseline} = Suite.load_baseline()
      assert baseline["schema"] == "osa-cu-bench-baseline/1"
      assert Suite.compare_to_baseline(result, baseline) == :ok

      doc = Suite.baseline_document(result)
      assert doc["suites"]["natural_speech"]["passed"] == 47
      assert doc["suites"]["retina_grounding"]["passed"] == 30
      assert doc["suites"]["policy_compaction_motor"]["passed"] == 26
      assert doc["suites"]["macos_exec"]["passed"] == 4
    end

    test "a regression below baseline is reported as an error" do
      result = Suite.run_all(live: false)
      assert {:ok, baseline} = Suite.load_baseline()
      regressed = put_in(baseline, ["suites", "natural_speech", "passed"], 48)

      assert {:error, reason} = Suite.compare_to_baseline(result, regressed)
      assert reason =~ "below baseline"
    end

    test "CLI run prints the scoreboard and passes the baseline gate" do
      {ok, lines} = CLI.run([])
      text = Enum.join(lines, "\n")
      assert ok
      assert text =~ "OSA Computer-Use Bench"
      assert text =~ "natural_speech"
      assert text =~ "131/131"
      assert text =~ "baseline: OK"
    end

    test "CLI --json emits a parseable report" do
      {ok, lines} = CLI.run(["--json"])
      assert ok
      decoded = Jason.decode!(Enum.join(lines, "\n"))
      assert decoded["ok"] == true
      assert decoded["total_cases"] == 131
      assert length(decoded["suites"]) == 5
    end
  end
end
