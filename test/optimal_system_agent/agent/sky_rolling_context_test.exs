defmodule OptimalSystemAgent.Agent.SkyRollingContextTest do
  use ExUnit.Case, async: true

  alias OptimalSystemAgent.Agent.SkyRollingContext, as: RC

  defp user(text), do: %{kind: :user_message, text: text}
  defp agent(text), do: %{kind: :agent_message, text: text}

  describe "constants" do
    test "match Sky thresholds" do
      assert RC.rotate_input_tokens() == 50_000
      assert RC.rotate_max_turns() == 40
      assert RC.rotate_idle_ms() == 3_600_000
      assert RC.rotate_journal_chars() == 32_000
      assert RC.default_max_image_bytes() == 16_000_000
      assert RC.default_max_messages() == 16
      assert RC.default_max_chars() == 6_000

      assert RC.anti_replay_header() ==
               "Later live turns supersede this summary; do not repeat an action just because it appears here."
    end
  end

  describe "telemetry" do
    test "create_telemetry returns zeroed struct-like map" do
      t = RC.create_telemetry()

      assert t == %{
               input_tokens: 0,
               compactions: 0,
               turns: 0,
               last_turn_at: nil,
               has_normal_chat_turns: false,
               image_bytes: 0
             }
    end

    test "record_image_bytes accumulates positive values only" do
      t = RC.create_telemetry()
      t = RC.record_image_bytes(t, 100)
      t = RC.record_image_bytes(t, 50)
      assert t.image_bytes == 150
      assert RC.record_image_bytes(t, 0) == t
      assert RC.record_image_bytes(t, -5) == t
      assert RC.record_image_bytes(t, :nan) == t
    end

    test "record_context_notice folds used tokens, compactions and text" do
      t = RC.create_telemetry()

      t1 =
        RC.record_context_notice(t, %{
          context_reading: %{used_tokens: 12_000, input_tokens: 40_000, compactions: 0}
        })

      assert t1.input_tokens == 12_000
      assert t1.compactions == 0

      t2 =
        RC.record_context_notice(t1, %{
          context_reading: %{input_tokens: 9_000},
          text: "Context compacted"
        })

      assert t2.input_tokens == 12_000
      assert t2.compactions == 1

      assert RC.record_context_notice(t2, %{text: "nothing"}) == t2

      # string keys (persisted journal shape)
      t3 = RC.record_context_notice(t2, %{"context_reading" => %{"used_tokens" => 20_000}})
      assert t3.input_tokens == 20_000
    end

    test "record_turn_completed tracks turns, idle time and normal chat" do
      t = RC.record_turn_completed(RC.create_telemetry(), 5_000, true)
      assert t.turns == 1
      assert t.last_turn_at == 5_000
      refute t.has_normal_chat_turns

      t2 = RC.record_turn_completed(t, 6_000, false)
      assert t2.turns == 2
      assert t2.last_turn_at == 6_000
      assert t2.has_normal_chat_turns
    end
  end

  describe "estimate_journal_chars/2" do
    test "counts Sky items and OSA messages" do
      items = [
        user("hello"),
        agent("world!"),
        %{kind: :reasoning, text: "think"},
        %{
          kind: :tool_call,
          verb: "click",
          target: "e3",
          content: [
            %{type: :text, text: "abc"},
            %{type: :diff, old_text: "old", new_text: "newer"}
          ]
        },
        %{role: "user", content: "plain"},
        %{role: "assistant", content: [%{type: "text", text: "block"}]}
      ]

      # hello 5 + world! 6 + think 5 + (click 5 + e3 2 + abc 3 + old 3 + newer 5 = 18) + plain 5 + block 5
      assert RC.estimate_journal_chars(items) == 44
    end

    test "stops early at limit" do
      items = [user(String.duplicate("a", 100)), user("bbbbbbbbbb")]
      assert RC.estimate_journal_chars(items, 50) == 100
    end
  end

  describe "decide_thread_rotation/1" do
    defp decide(overrides) do
      base = %{
        telemetry: RC.create_telemetry(),
        now: 10_000,
        has_native_session: false,
        prior_items: [],
        image_bytes: 0
      }

      RC.decide_thread_rotation(Map.merge(base, overrides))
    end

    test "no rotate on a fresh thread" do
      assert decide(%{}) == :no_rotate
    end

    test "image_bytes wins over everything" do
      t = %{
        RC.create_telemetry()
        | input_tokens: 60_000,
          compactions: 1,
          turns: 50,
          has_normal_chat_turns: true
      }

      t = Map.put(t, :has_normal_chat_turns, true)

      assert decide(%{telemetry: t, has_native_session: true, image_bytes: 16_000_000}) ==
               {:rotate, :image_bytes}
    end

    test "input_tokens threshold at 50K" do
      assert decide(%{telemetry: %{RC.create_telemetry() | input_tokens: 50_000}}) ==
               {:rotate, :input_tokens}

      assert decide(%{telemetry: %{RC.create_telemetry() | input_tokens: 49_999}}) == :no_rotate
    end

    test "any compaction rotates" do
      assert decide(%{telemetry: %{RC.create_telemetry() | compactions: 1}}) ==
               {:rotate, :compaction}
    end

    test "max turns threshold at 40" do
      assert decide(%{telemetry: %{RC.create_telemetry() | turns: 40}}) == {:rotate, :max_turns}
      assert decide(%{telemetry: %{RC.create_telemetry() | turns: 39}}) == :no_rotate
    end

    test "idle timeout after 1 hour" do
      t = %{RC.create_telemetry() | last_turn_at: 10_000 - 3_600_001}
      assert decide(%{telemetry: t, now: 10_000}) == {:rotate, :idle_timeout}
      t2 = %{RC.create_telemetry() | last_turn_at: 10_000 - 3_600_000}
      assert decide(%{telemetry: t2, now: 10_000}) == :no_rotate
    end

    test "normal chat history rotates only with a native session" do
      t = %{RC.create_telemetry() | has_normal_chat_turns: true}
      assert decide(%{telemetry: t, has_native_session: true}) == {:rotate, :normal_chat_history}
      assert decide(%{telemetry: t, has_native_session: false}) == :no_rotate
    end

    test "journal bloat rotates only with a native session and 32K chars" do
      items = [user(String.duplicate("x", 32_000))]
      assert decide(%{has_native_session: true, prior_items: items}) == {:rotate, :journal_bloat}
      assert decide(%{has_native_session: false, prior_items: items}) == :no_rotate
      assert decide(%{has_native_session: true, prior_items: [user("short")]}) == :no_rotate
    end

    test "custom thresholds override defaults" do
      assert decide(%{
               telemetry: %{RC.create_telemetry() | input_tokens: 100},
               thresholds: %{max_input_tokens: 100}
             }) == {:rotate, :input_tokens}
    end
  end

  describe "compact_message_text/1" do
    test "strips nested sky_recent_context wrappers" do
      raw = "<sky_recent_context>\nheader\nUser: old\n</sky_recent_context>\nUser: new"
      assert RC.compact_message_text(raw) == "User: new"
    end

    test "replaces base64 image data URIs" do
      b64 = String.duplicate("A", 120)
      raw = "see ![img](data:image/png;base64,#{b64}) now"
      assert RC.compact_message_text(raw) == "see ![img]([image omitted]) now"
    end

    test "keeps short code blocks and omits large code blocks" do
      short = "```js\nconst x = 1\n```"
      assert RC.compact_message_text(short) == short

      large_body = String.duplicate("x = 1\n", 100)
      large = "```js\n#{large_body}```"
      assert RC.compact_message_text(large) == "[code block omitted]"
    end

    test "marks large diff code blocks and raw diffs as diff omitted" do
      diff_body = "diff --git a/x b/x\n" <> String.duplicate("+line\n", 100)
      fenced = "```diff\n#{diff_body}```"
      assert RC.compact_message_text(fenced) == "[diff omitted]"

      raw_diff = "diff --git a/x b/x\n" <> String.duplicate("+line\n", 100)
      assert RC.compact_message_text(raw_diff) == "[diff omitted]"
    end

    test "collapses 3+ newlines and trims" do
      assert RC.compact_message_text("a\n\n\n\nb  ") == "a\n\nb"
    end
  end

  describe "build_rolling_context/3" do
    test "returns prompt unchanged for empty transcript or zero budgets" do
      assert RC.build_rolling_context([], "hello") == "hello"
      assert RC.build_rolling_context([user("hi")], "hello", max_messages: 0) == "hello"
      assert RC.build_rolling_context([user("hi")], "hello", max_chars: 0) == "hello"
    end

    test "wraps recent messages with the anti-replay header and prompt" do
      transcript = [user("open Finder"), agent("Opened Finder."), user("now scroll down")]
      out = RC.build_rolling_context(transcript, "next please")

      assert String.starts_with?(out, "<sky_recent_context>\n")
      assert out =~ RC.anti_replay_header()
      assert out =~ "User: open Finder"
      assert out =~ "Assistant: Opened Finder."
      assert out =~ "User: now scroll down"
      assert String.ends_with?(out, "</sky_recent_context>\n\nnext please")
    end

    test "caps recent messages to max_messages and pins earlier user requests" do
      transcript =
        for i <- 1..20 do
          if rem(i, 2) == 1, do: user("request #{i}"), else: agent("reply #{i}")
        end

      out = RC.build_rolling_context(transcript, "go", max_messages: 4, max_chars: 6_000)

      assert out =~ "User: request 17"
      assert out =~ "User: request 19"
      # the last 4 earlier user requests before the recent window are pinned
      assert out =~ "Earlier User: request 9"
      assert out =~ "Earlier User: request 11"
      assert out =~ "Earlier User: request 13"
      assert out =~ "Earlier User: request 15"
      refute out =~ "request 7"
    end

    test "pins earlier requests only when they fit within a third of the room" do
      long = String.duplicate("a", 190)
      transcript = [user("old1 " <> long), user("old2 " <> long)] ++ [user("recent")]

      # room = 6000 - header ~ 94; earlier ~ 2*(200+...) > room/3 -> dropped
      out = RC.build_rolling_context(transcript, "go", max_messages: 1, max_chars: 300)
      refute out =~ "Earlier "
      assert out =~ "User: recent"
    end

    test "honors max_chars and keeps the newest content" do
      transcript = [user(String.duplicate("a", 1000)), user(String.duplicate("b", 1000))]
      out = RC.build_rolling_context(transcript, "prompt", max_chars: 300)

      # prompt is always appended verbatim; max_chars bounds header + body,
      # wrapper tags are outside the budget (same as Sky)
      assert String.ends_with?(out, "\n\nprompt")
      context_part = String.split(out, "\n\nprompt") |> hd()

      inner =
        String.replace(context_part, ~r/^<sky_recent_context>\n|\n<\/sky_recent_context>$/, "")

      assert String.length(inner) <= 300
      assert out =~ "bbb"
    end

    test "includes tool lines only when include_tools: true" do
      transcript = [
        %{kind: :tool_call, verb: "click", target: "e3", status: "ok"},
        user("hi")
      ]

      without = RC.build_rolling_context(transcript, "p")
      refute without =~ "(Tool: click e3, ok)"

      with_tools = RC.build_rolling_context(transcript, "p", include_tools: true)
      assert with_tools =~ "(Tool: click e3, ok)"
    end

    test "supports OSA role-based message maps" do
      transcript = [
        %{role: "user", content: "click Settings"},
        %{role: "assistant", content: "Done."},
        %{role: "tool", content: "ignored"}
      ]

      out = RC.build_rolling_context(transcript, "next")
      assert out =~ "User: click Settings"
      assert out =~ "Assistant: Done."
      refute out =~ "ignored"
    end

    test "strips base64 blobs from transcript entries" do
      b64 = String.duplicate("A", 5000)
      transcript = [user("look at data:image/png;base64,#{b64} done")]
      out = RC.build_rolling_context(transcript, "next")
      refute out =~ b64
      assert out =~ "[image omitted]"
    end

    test "compacts a 56K transcript by >= 95% in under 5 ms" do
      # 56K tokens ~= 224K chars
      transcript =
        for i <- 1..56 do
          user("turn #{i} " <> String.duplicate("x", 4000))
        end

      raw_chars = RC.estimate_journal_chars(transcript)
      assert raw_chars > 200_000

      {micros, out} =
        :timer.tc(fn -> RC.build_rolling_context(transcript, "next") end)

      reduction = 1 - String.length(out) / raw_chars
      assert reduction >= 0.95, "reduction was #{Float.round(reduction * 100, 2)}%"
      assert micros < 5_000, "took #{micros} microseconds"
    end

    test "compacts a 120K transcript by >= 98% in under 5 ms" do
      # 120K tokens ~= 480K chars
      transcript =
        for i <- 1..120 do
          user("turn #{i} " <> String.duplicate("y", 4000))
        end

      raw_chars = RC.estimate_journal_chars(transcript)
      assert raw_chars > 450_000

      {micros, out} =
        :timer.tc(fn -> RC.build_rolling_context(transcript, "next") end)

      reduction = 1 - String.length(out) / raw_chars
      assert reduction >= 0.98, "reduction was #{Float.round(reduction * 100, 2)}%"
      assert micros < 5_000, "took #{micros} microseconds"
    end
  end
end
