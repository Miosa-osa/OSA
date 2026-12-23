defmodule OptimalSystemAgent.Harness.Bench.RollingContext do
  @moduledoc """
  Pure bounded rolling-context compaction and thread-rotation decisions, ported
  from Optimal Sky's `session/skyRollingContext.ts`.

  Used by the SkyBench policy/compaction/motor port and available to OSA's
  fast-motor computer-use turns: bounds a fresh thread's seed to recent
  non-empty user/assistant turns, strips base64 blobs and large code/diff
  blocks, and decides when a long-lived thread should rotate.
  """

  @rotate_input_tokens 50_000
  @rotate_max_turns 40
  @rotate_idle_ms 60 * 60 * 1_000
  @rotate_journal_chars 32_000
  @default_max_image_bytes 16_000_000

  @default_max_messages 16
  @default_max_chars 6_000
  @anti_replay_header "Later live turns supersede this summary; do not repeat an action just because it appears here."

  @earlier_requests 4
  @earlier_request_chars 200
  @large_fenced_block_chars 320
  @large_raw_diff_chars 320

  def rotate_input_tokens, do: @rotate_input_tokens
  def rotate_max_turns, do: @rotate_max_turns
  def rotate_idle_ms, do: @rotate_idle_ms
  def rotate_journal_chars, do: @rotate_journal_chars
  def default_max_image_bytes, do: @default_max_image_bytes
  def anti_replay_header, do: @anti_replay_header

  def new_telemetry do
    %{
      input_tokens: 0,
      compactions: 0,
      turns: 0,
      last_turn_at: nil,
      has_normal_chat_turns: false,
      image_bytes: 0
    }
  end

  def record_image_bytes(telemetry, bytes) when is_number(bytes) and bytes > 0 do
    Map.update(telemetry, :image_bytes, trunc(bytes), &(&1 + trunc(bytes)))
  end

  def record_image_bytes(telemetry, _), do: telemetry

  @doc "Fold a `notice` item with a `context_reading` into thread telemetry."
  def record_context_notice(telemetry, notice) do
    cr = get_field(notice, :context_reading)
    text = to_string(get_field(notice, :text, ""))

    input_tokens =
      if is_map(cr) do
        max(
          Map.get(telemetry, :input_tokens, 0),
          num_or_zero(get_field(cr, :used_tokens))
          |> max(num_or_zero(get_field(cr, :input_tokens)))
        )
      else
        Map.get(telemetry, :input_tokens, 0)
      end

    compactions =
      if is_map(cr) do
        c = num_or_zero(get_field(cr, :compactions))

        if c > 0,
          do: max(Map.get(telemetry, :compactions, 0), c),
          else: Map.get(telemetry, :compactions, 0)
      else
        Map.get(telemetry, :compactions, 0)
      end

    compactions =
      if Regex.match?(~r/context compacted/iu, text), do: compactions + 1, else: compactions

    if input_tokens == Map.get(telemetry, :input_tokens) and
         compactions == Map.get(telemetry, :compactions) do
      telemetry
    else
      telemetry |> Map.put(:input_tokens, input_tokens) |> Map.put(:compactions, compactions)
    end
  end

  def record_turn_completed(telemetry, now, sky_fast_motor) do
    %{
      telemetry
      | turns: Map.get(telemetry, :turns, 0) + 1,
        last_turn_at: now,
        has_normal_chat_turns:
          Map.get(telemetry, :has_normal_chat_turns, false) or not sky_fast_motor
    }
  end

  @doc "Estimate total historical character weight of prior journal items, stopping at `limit`."
  def estimate_journal_chars(items, limit \\ :infinity) do
    Enum.reduce_while(items, 0, fn item, total ->
      kind = to_string(get_field(item, :kind, ""))

      add =
        case kind do
          k when k in ["user_message", "agent_message", "reasoning"] ->
            text = to_string(get_field(item, :text, ""))
            String.length(text)

          "tool_call" ->
            verb = to_string(get_field(item, :verb, ""))
            target = to_string(get_field(item, :target, ""))
            content = get_field(item, :content, [])

            content_chars =
              if is_list(content) do
                Enum.reduce(content, 0, fn block, acc ->
                  case to_string(get_field(block, :type, "")) do
                    "text" ->
                      acc + String.length(to_string(get_field(block, :text, "")))

                    "diff" ->
                      acc + String.length(to_string(get_field(block, :old_text, ""))) +
                        String.length(to_string(get_field(block, :new_text, "")))

                    _ ->
                      acc
                  end
                end)
              else
                0
              end

            String.length(verb) + String.length(target) + content_chars

          _ ->
            0
        end

      next = total + add

      if limit != :infinity and next >= limit do
        {:halt, next}
      else
        {:cont, next}
      end
    end)
  end

  @doc "Decide whether a fast-motor turn must rotate to a fresh thread."
  def decide_rotation(input) when is_map(input) do
    telemetry = Map.get(input, :telemetry) || new_telemetry()
    now = Map.get(input, :now, 0)
    has_native_session = Map.get(input, :has_native_session, false)
    prior_items = Map.get(input, :prior_items, [])
    thresholds = Map.get(input, :thresholds, %{})

    max_input_tokens = Map.get(thresholds, :max_input_tokens, @rotate_input_tokens)
    max_turns = Map.get(thresholds, :max_turns, @rotate_max_turns)
    max_idle_ms = Map.get(thresholds, :max_idle_ms, @rotate_idle_ms)
    max_journal_chars = Map.get(thresholds, :max_journal_chars, @rotate_journal_chars)
    max_image_bytes = Map.get(thresholds, :max_image_bytes, @default_max_image_bytes)

    image_bytes =
      max(Map.get(input, :image_bytes, 0), Map.get(telemetry, :image_bytes, 0))

    cond do
      image_bytes >= max_image_bytes ->
        %{rotate: true, reason: "image_bytes"}

      Map.get(telemetry, :input_tokens, 0) >= max_input_tokens ->
        %{rotate: true, reason: "input_tokens"}

      Map.get(telemetry, :compactions, 0) > 0 ->
        %{rotate: true, reason: "compaction"}

      Map.get(telemetry, :turns, 0) >= max_turns ->
        %{rotate: true, reason: "max_turns"}

      Map.get(telemetry, :last_turn_at) != nil and
          now - Map.get(telemetry, :last_turn_at) > max_idle_ms ->
        %{rotate: true, reason: "idle_timeout"}

      has_native_session and Map.get(telemetry, :has_normal_chat_turns, false) ->
        %{rotate: true, reason: "normal_chat_history"}

      has_native_session and prior_items != [] and
          estimate_journal_chars(prior_items, max_journal_chars) >= max_journal_chars ->
        %{rotate: true, reason: "journal_bloat"}

      true ->
        %{rotate: false}
    end
  end

  @doc "Strip nested recent-context wrappers, base64 data URIs and massive code/diff blocks."
  def compact_message_text(raw_text) when is_binary(raw_text) do
    text =
      if String.contains?(raw_text, "<sky_recent_context>") do
        Regex.replace(~r/<sky_recent_context>[\s\S]*?<\/sky_recent_context>/u, raw_text, "")
      else
        raw_text
      end

    text =
      if String.contains?(text, "data:image/") do
        Regex.replace(
          ~r/data:image\/[a-zA-Z0-9.+-]+;base64,[A-Za-z0-9+\/=]{64,}/u,
          text,
          "[image omitted]"
        )
      else
        text
      end

    text = if String.contains?(text, "```"), do: compact_fences(text), else: text
    text = if String.contains?(text, "diff --git "), do: compact_raw_diffs(text), else: text

    text =
      if String.contains?(text, "\n\n\n") do
        String.replace(text, ~r/\n{3,}/u, "\n\n")
      else
        text
      end

    String.trim(text)
  end

  # Linear-time fence scanner: large fenced blocks become a short placeholder,
  # small ones are preserved verbatim.
  defp compact_fences(text), do: do_fences(text, [])

  defp do_fences(text, acc) do
    case :binary.match(text, "```") do
      :nomatch ->
        IO.iodata_to_binary(Enum.reverse([text | acc]))

      {start, 3} ->
        before = binary_part(text, 0, start)
        rest = binary_part(text, start + 3, byte_size(text) - start - 3)

        case :binary.match(rest, "\n") do
          :nomatch ->
            IO.iodata_to_binary(Enum.reverse([text | acc]))

          {nl, 1} ->
            lang = binary_part(rest, 0, nl)
            body_rest = binary_part(rest, nl + 1, byte_size(rest) - nl - 1)

            case :binary.match(body_rest, "```") do
              :nomatch ->
                IO.iodata_to_binary(Enum.reverse([text | acc]))

              {end_pos, 3} ->
                body = binary_part(body_rest, 0, end_pos)

                after_text =
                  binary_part(body_rest, end_pos + 3, byte_size(body_rest) - end_pos - 3)

                replacement =
                  if String.length(body) <= @large_fenced_block_chars do
                    "```" <> lang <> "\n" <> body <> "```"
                  else
                    is_diff =
                      Regex.match?(~r/^diff\b/iu, String.trim(lang)) or
                        :binary.match(body, "diff --git ") != :nomatch or
                        :binary.match(body, "@@ -") != :nomatch

                    if is_diff, do: "[diff omitted]", else: "[code block omitted]"
                  end

                do_fences(after_text, [replacement, before | acc])
            end
        end
    end
  end

  # Raw unified diffs (not inside a fence) longer than 320 chars are omitted.
  defp compact_raw_diffs(text) do
    lines = String.split(text, "\n")

    {out, in_diff, buf} =
      Enum.reduce(lines, {[], false, []}, fn line, {out, in_diff, buf} ->
        cond do
          String.starts_with?(line, "diff --git ") ->
            {out, true, [line]}

          in_diff and (line == "" or String.starts_with?(line, [" ", "+", "-", "@"])) ->
            {out, true, [line | buf]}

          in_diff ->
            out = emit_diff(out, buf)
            {[line | out], false, []}

          true ->
            {[line | out], false, buf}
        end
      end)

    out = if in_diff, do: emit_diff(out, buf), else: out
    out |> Enum.reverse() |> Enum.join("\n")
  end

  defp emit_diff(out, buf) do
    match = buf |> Enum.reverse() |> Enum.join("\n")

    if String.length(match) <= @large_raw_diff_chars do
      [match | out]
    else
      ["[diff omitted]" | out]
    end
  end

  defp truncate_line(_text, max_len) when max_len <= 0, do: ""

  defp truncate_line(text, max_len) do
    if String.length(text) <= max_len do
      text
    else
      if max_len == 1 do
        "…"
      else
        String.slice(text, 0, max_len - 1) |> String.trim_trailing() |> Kernel.<>("…")
      end
    end
  end

  @doc "Build a bounded `<sky_recent_context>` rolling seed for fresh fast-motor threads."
  def build_rolling_context(transcript, prompt, opts \\ []) do
    max_messages = max(0, trunc(Keyword.get(opts, :max_messages, @default_max_messages)))
    max_chars = max(0, trunc(Keyword.get(opts, :max_chars, @default_max_chars)))
    include_tools = Keyword.get(opts, :include_tools, false) == true

    if max_messages == 0 or max_chars == 0 do
      prompt
    else
      lines =
        transcript
        |> Enum.flat_map(fn item ->
          kind = to_string(get_field(item, :kind, ""))

          case kind do
            "user_message" ->
              text = compact_message_text(to_string(get_field(item, :text, "")))
              if text != "", do: ["User: " <> text], else: []

            "agent_message" ->
              text = compact_message_text(to_string(get_field(item, :text, "")))
              if text != "", do: ["Assistant: " <> text], else: []

            "tool_call" when include_tools ->
              [
                "(Tool: #{get_field(item, :verb, "")} #{get_field(item, :target, "")}, #{get_field(item, :status, "")})"
              ]

            _ ->
              []
          end
        end)

      if lines == [] do
        prompt
      else
        assemble_context(lines, prompt, max_messages, max_chars)
      end
    end
  end

  defp assemble_context(lines, prompt, max_messages, max_chars) do
    header = @anti_replay_header
    header_overhead = String.length(header) + 1
    room = if max_chars > header_overhead, do: max_chars - header_overhead, else: max_chars

    total = length(lines)

    {earlier_lines, recent} =
      if total > max_messages do
        Enum.split(lines, total - max_messages)
      else
        {[], lines}
      end

    earlier =
      earlier_lines
      |> Enum.filter(&String.starts_with?(&1, "User: "))
      |> Enum.take(-@earlier_requests)
      |> Enum.map(fn line ->
        "Earlier " <>
          truncate_line(String.replace(line, ~r/\s+/u, " "), @earlier_request_chars)
      end)

    earlier_chars = String.length(Enum.join(earlier, "\n")) + 1
    pinned = if earlier_chars <= room / 3, do: earlier, else: []
    body_budget = if pinned != [], do: room - earlier_chars, else: room

    bounded =
      if String.length(Enum.join(recent, "\n")) <= body_budget do
        recent
      else
        per_entry_cap = max(80, div(body_budget - max(0, length(recent) - 1), length(recent)))
        capped = Enum.map(recent, &truncate_line(&1, per_entry_cap))

        {kept, _used} =
          capped
          |> Enum.reverse()
          |> Enum.reduce({[], 0}, fn line, {kept, used} ->
            sep = if kept == [], do: 0, else: 1

            cond do
              used + sep + String.length(line) <= body_budget ->
                {[line | kept], used + sep + String.length(line)}

              kept == [] ->
                {[truncate_line(line, body_budget) | kept], body_budget}

              true ->
                remaining = body_budget - used - sep

                if remaining >= 24 do
                  {[truncate_line(line, remaining) | kept], body_budget}
                else
                  {kept, used}
                end
            end
          end)

        Enum.reverse(kept)
      end

    if bounded == [] do
      prompt
    else
      [
        "<sky_recent_context>",
        if(max_chars > header_overhead, do: header, else: nil),
        pinned,
        bounded,
        "</sky_recent_context>",
        "",
        prompt
      ]
      |> List.flatten()
      |> Enum.reject(&is_nil/1)
      |> Enum.join("\n")
    end
  end

  # ── Field helpers ─────────────────────────────────────────────────────

  defp get_field(map, key, default \\ nil)

  defp get_field(map, key, default) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, v} ->
        if is_nil(v), do: default, else: v

      :error ->
        Map.get(map, Atom.to_string(key), default)
    end
  end

  defp get_field(_, _, default), do: default

  defp num_or_zero(n) when is_number(n), do: n
  defp num_or_zero(_), do: 0
end
