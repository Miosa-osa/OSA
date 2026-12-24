defmodule OptimalSystemAgent.Agent.SkyRollingContext do
  @moduledoc """
  Pure bounded rolling-context compaction and thread-rotation decisions for
  long computer-use sessions — a port of Optimal Sky's
  `packages/runner/src/session/skyRollingContext.ts`.

  Never mutates the transcript or any message in place. Exposes:

    * `decide_thread_rotation/1` — rotate when input tokens ≥ 50K, turns ≥ 40,
      idle > 1 h, journal chars ≥ 32K, accumulated image bytes ≥ 16 MB, any
      compaction observed, or a normal (non-CU) chat turn was recorded.
    * `build_rolling_context/3` — seed a fresh thread with a bounded
      `<sky_recent_context>` block: anti-replay header, at most 16 messages /
      6,000 chars, up to 4 earlier user requests clipped to 200 chars pinned
      only when they fit in a third of the room, base64 / large code blocks /
      raw diffs stripped.
    * `compact_message_text/1` — strips nested `<sky_recent_context>`, base64
      data URIs, fenced code blocks > 320 chars and raw diffs > 320 chars.
    * telemetry helpers (`create_telemetry/0`, `record_image_bytes/2`,
      `record_context_notice/2`, `record_turn_completed/3`).

  ## Integration point (not wired into `react_loop.ex`)

  `react_loop.ex` is owned by another workstream. The session turn builder can
  call `decide_thread_rotation/1` before resuming a computer-use thread; on
  `{:rotate, reason}`, start a fresh thread and prepend
  `build_rolling_context(transcript, user_prompt)` to the first user message
  (the returned string already ends with the prompt).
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

  @type telemetry :: %{
          input_tokens: non_neg_integer(),
          compactions: non_neg_integer(),
          turns: non_neg_integer(),
          last_turn_at: integer() | nil,
          has_normal_chat_turns: boolean(),
          image_bytes: non_neg_integer()
        }

  # ── Constants ────────────────────────────────────────────────────────────

  def rotate_input_tokens, do: @rotate_input_tokens
  def rotate_max_turns, do: @rotate_max_turns
  def rotate_idle_ms, do: @rotate_idle_ms
  def rotate_journal_chars, do: @rotate_journal_chars
  def default_max_image_bytes, do: @default_max_image_bytes
  def default_max_messages, do: @default_max_messages
  def default_max_chars, do: @default_max_chars
  def anti_replay_header, do: @anti_replay_header

  # ── Telemetry ────────────────────────────────────────────────────────────

  @spec create_telemetry() :: telemetry()
  def create_telemetry do
    %{
      input_tokens: 0,
      compactions: 0,
      turns: 0,
      last_turn_at: nil,
      has_normal_chat_turns: false,
      image_bytes: 0
    }
  end

  @spec record_image_bytes(telemetry(), number()) :: telemetry()
  def record_image_bytes(telemetry, bytes) when is_number(bytes) and bytes > 0 do
    Map.update(telemetry, :image_bytes, trunc(bytes), &(&1 + trunc(bytes)))
  end

  def record_image_bytes(telemetry, _bytes), do: telemetry

  @doc """
  Fold a harness context `notice` into telemetry.

  Accepts either an atom-keyed map (`:context_reading` / `:text`) or a
  string-keyed map from a persisted journal. `context_reading` may carry
  `used_tokens`/`input_tokens` and `compactions`.
  """
  @spec record_context_notice(telemetry(), map()) :: telemetry()
  def record_context_notice(telemetry, notice) when is_map(notice) do
    reading = get_field(notice, :context_reading) || %{}
    used = get_field(reading, :used_tokens) || get_field(reading, :input_tokens) || 0
    reading_compactions = get_field(reading, :compactions) || 0
    text = get_field(notice, :text) || ""

    input_tokens = max(telemetry.input_tokens, used)

    compactions =
      if is_number(reading_compactions) and reading_compactions > 0 do
        max(telemetry.compactions, reading_compactions)
      else
        telemetry.compactions
      end

    compactions =
      if Regex.match?(~r/context compacted/i, to_string(text)),
        do: compactions + 1,
        else: compactions

    if input_tokens == telemetry.input_tokens and compactions == telemetry.compactions do
      telemetry
    else
      %{telemetry | input_tokens: input_tokens, compactions: compactions}
    end
  end

  @spec record_turn_completed(telemetry(), integer(), boolean()) :: telemetry()
  def record_turn_completed(telemetry, now, sky_fast_motor) do
    %{
      telemetry
      | turns: telemetry.turns + 1,
        last_turn_at: now,
        has_normal_chat_turns: telemetry.has_normal_chat_turns or not sky_fast_motor
    }
  end

  @doc """
  Estimate total historical character weight of prior journal items, stopping
  early at `limit`.

  Accepts Sky `AgentItem`-shaped maps (`kind: :user_message | :agent_message |
  :reasoning | :tool_call`) and OSA message maps (`role: "user" | "assistant"`,
  binary or block-list content).
  """
  @spec estimate_journal_chars([map()], number()) :: non_neg_integer()
  def estimate_journal_chars(items, limit \\ :infinity) when is_list(items) do
    Enum.reduce_while(items, 0, fn item, total ->
      total = total + item_chars(item)

      if limit != :infinity and total >= limit do
        {:halt, total}
      else
        {:cont, total}
      end
    end)
  end

  defp item_chars(item) when is_map(item) do
    kind = get_field(item, :kind)

    cond do
      kind in [
        :user_message,
        :agent_message,
        :reasoning,
        "user_message",
        "agent_message",
        "reasoning"
      ] ->
        text = get_field(item, :text) || ""
        String.length(to_string(text))

      kind in [:tool_call, "tool_call"] ->
        verb = to_string(get_field(item, :verb) || "")
        target = to_string(get_field(item, :target) || "")
        content = get_field(item, :content) || []

        content_chars =
          Enum.reduce(content, 0, fn block, acc ->
            type = get_field(block, :type)

            cond do
              type in [:text, "text"] ->
                acc + String.length(to_string(get_field(block, :text) || ""))

              type in [:diff, "diff"] ->
                acc + String.length(to_string(get_field(block, :old_text) || "")) +
                  String.length(to_string(get_field(block, :new_text) || ""))

              true ->
                acc
            end
          end)

        String.length(verb) + String.length(target) + content_chars

      true ->
        role = get_field(item, :role)

        if role in ["user", "assistant", :user, :assistant] do
          content_chars(get_field(item, :content))
        else
          0
        end
    end
  end

  defp item_chars(_), do: 0

  defp content_chars(content) when is_binary(content), do: String.length(content)

  defp content_chars(blocks) when is_list(blocks) do
    Enum.reduce(blocks, 0, fn
      %{type: type, text: text}, acc when type in ["text", :text] and is_binary(text) ->
        acc + String.length(text)

      %{"type" => "text", "text" => text}, acc when is_binary(text) ->
        acc + String.length(text)

      text, acc when is_binary(text) ->
        acc + String.length(text)

      _, acc ->
        acc
    end)
  end

  defp content_chars(_), do: 0

  # ── Rotation decision ────────────────────────────────────────────────────

  @doc """
  Decide whether a computer-use thread must rotate to a fresh thread with a
  bounded rolling context seed.

  First matching condition wins (Sky order):
  `:image_bytes` → `:input_tokens` → `:compaction` → `:max_turns` →
  `:idle_timeout` → `:normal_chat_history` → `:journal_bloat`.

  Returns `{:rotate, reason}` or `:no_rotate`.
  """
  @spec decide_thread_rotation(map()) :: {:rotate, atom()} | :no_rotate
  def decide_thread_rotation(input) when is_map(input) do
    telemetry = Map.get(input, :telemetry) || create_telemetry()
    now = Map.get(input, :now) || System.monotonic_time(:millisecond)
    has_native_session = Map.get(input, :has_native_session, false) == true
    prior_items = Map.get(input, :prior_items) || []
    thresholds = Map.get(input, :thresholds) || %{}

    max_input_tokens = threshold(thresholds, :max_input_tokens, @rotate_input_tokens)
    max_turns = threshold(thresholds, :max_turns, @rotate_max_turns)
    max_idle_ms = threshold(thresholds, :max_idle_ms, @rotate_idle_ms)
    max_journal_chars = threshold(thresholds, :max_journal_chars, @rotate_journal_chars)
    max_image_bytes = threshold(thresholds, :max_image_bytes, @default_max_image_bytes)

    image_bytes = max(Map.get(input, :image_bytes) || 0, Map.get(telemetry, :image_bytes) || 0)

    cond do
      image_bytes >= max_image_bytes ->
        {:rotate, :image_bytes}

      Map.get(telemetry, :input_tokens, 0) >= max_input_tokens ->
        {:rotate, :input_tokens}

      Map.get(telemetry, :compactions, 0) > 0 ->
        {:rotate, :compaction}

      Map.get(telemetry, :turns, 0) >= max_turns ->
        {:rotate, :max_turns}

      Map.get(telemetry, :last_turn_at) != nil and
          now - Map.get(telemetry, :last_turn_at) > max_idle_ms ->
        {:rotate, :idle_timeout}

      has_native_session and Map.get(telemetry, :has_normal_chat_turns, false) ->
        {:rotate, :normal_chat_history}

      has_native_session and prior_items != [] and
          estimate_journal_chars(prior_items, max_journal_chars) >= max_journal_chars ->
        {:rotate, :journal_bloat}

      true ->
        :no_rotate
    end
  end

  defp threshold(map, key, default) when is_map(map) do
    Map.get(map, key) || Map.get(map, Atom.to_string(key)) || default
  end

  # ── Text compaction ──────────────────────────────────────────────────────

  @doc """
  Strip nested `<sky_recent_context>` wrappers, base64 data URIs, fenced code
  blocks > 320 chars and raw `diff --git` blocks > 320 chars. Pure.
  """
  @spec compact_message_text(String.t()) :: String.t()
  def compact_message_text(raw_text) when is_binary(raw_text) do
    text = strip_recent_context_loop(raw_text, 0)

    text =
      Regex.replace(
        ~r/data:image\/[a-zA-Z0-9.+-]+;base64,[A-Za-z0-9+\/=]{64,}/,
        text,
        "[image omitted]",
        global: true
      )

    text =
      Regex.replace(~r/```([^\n`]*)\n([\s\S]*?)```/, text, fn full ->
        case Regex.run(~r/^```([^\n`]*)\n([\s\S]*?)```$/, full, capture: :all_but_first) do
          [lang, body] ->
            if String.length(body) <= @large_fenced_block_chars do
              full
            else
              if String.starts_with?(String.downcase(String.trim(lang)), "diff") or
                   Regex.match?(~r/(?:^|\n)(?:diff --git |@@ -\d+)/, body) do
                "[diff omitted]"
              else
                "[code block omitted]"
              end
            end

          _ ->
            full
        end
      end)

    text =
      Regex.replace(
        ~r/(?:^|\n)diff --git [^\n]+[\s\S]*?(?=\n\n[^\s+\-@]|$)/,
        text,
        fn match ->
          if String.length(match) <= @large_raw_diff_chars do
            match
          else
            if String.starts_with?(match, "\n"), do: "\n[diff omitted]", else: "[diff omitted]"
          end
        end,
        global: true
      )

    text
    |> then(&Regex.replace(~r/\n{3,}/, &1, "\n\n", global: true))
    |> String.trim()
  end

  # ── Rolling context seed ─────────────────────────────────────────────────

  @doc """
  Build a bounded `<sky_recent_context>` rolling seed for a fresh thread.

  Options: `:max_messages` (default 16), `:max_chars` (default 6,000),
  `:include_tools` (default false). Pure: never mutates `transcript`.
  """
  @spec build_rolling_context([map()], String.t(), keyword()) :: String.t()
  def build_rolling_context(transcript, prompt, opts \\ []) when is_list(transcript) do
    max_messages = max(0, trunc(Keyword.get(opts, :max_messages, @default_max_messages)))
    max_chars = max(0, trunc(Keyword.get(opts, :max_chars, @default_max_chars)))
    include_tools = Keyword.get(opts, :include_tools, false) == true

    if max_messages == 0 or max_chars == 0 do
      prompt
    else
      lines = transcript_lines(transcript, include_tools)

      if lines == [] do
        prompt
      else
        assemble_rolling(lines, prompt, max_messages, max_chars)
      end
    end
  end

  defp transcript_lines(transcript, include_tools) do
    Enum.flat_map(transcript, fn item ->
      kind = get_field(item, :kind)

      cond do
        kind in [:user_message, "user_message"] ->
          maybe_line("User: ", compact_message_text(to_string(get_field(item, :text) || "")))

        kind in [:agent_message, "agent_message"] ->
          maybe_line(
            "Assistant: ",
            compact_message_text(to_string(get_field(item, :text) || ""))
          )

        include_tools and kind in [:tool_call, "tool_call"] ->
          verb = get_field(item, :verb) || ""
          target = get_field(item, :target) || ""
          status = get_field(item, :status) || ""
          ["(Tool: #{verb} #{target}, #{status})"]

        true ->
          role = get_field(item, :role)

          cond do
            role in ["user", :user] ->
              text = content_text(get_field(item, :content))
              maybe_line("User: ", compact_message_text(text))

            role in ["assistant", :assistant] ->
              text = content_text(get_field(item, :content))
              maybe_line("Assistant: ", compact_message_text(text))

            true ->
              []
          end
      end
    end)
  end

  defp maybe_line(prefix, text) do
    if text == "", do: [], else: [prefix <> text]
  end

  defp content_text(content) when is_binary(content), do: content
  defp content_text(_), do: ""

  defp assemble_rolling(lines, prompt, max_messages, max_chars) do
    header = @anti_replay_header
    header_overhead = String.length(header) + 1
    room = if max_chars > header_overhead, do: max_chars - header_overhead, else: max_chars

    total = length(lines)
    recent = Enum.take(lines, -max_messages)

    earlier_source =
      if total > max_messages do
        Enum.take(lines, total - max_messages)
      else
        []
      end

    earlier =
      earlier_source
      |> Enum.filter(&String.starts_with?(&1, "User: "))
      |> Enum.take(-@earlier_requests)
      |> Enum.map(fn line ->
        compact = Regex.replace(~r/\s+/u, line, " ", global: true)
        "Earlier " <> truncate_line(compact, @earlier_request_chars)
      end)

    earlier_chars = String.length(Enum.join(earlier, "\n")) + 1
    pinned = if earlier_chars <= room / 3, do: earlier, else: []
    body_budget = if pinned != [], do: room - earlier_chars, else: room

    bounded = bound_recent(recent, body_budget)

    if bounded == [] do
      prompt
    else
      header_lines = if max_chars > header_overhead, do: [header], else: []

      ([
         "<sky_recent_context>"
       ] ++
         header_lines ++ pinned ++ bounded ++ ["</sky_recent_context>", "", prompt])
      |> Enum.join("\n")
    end
  end

  defp bound_recent(recent, body_budget) do
    if String.length(Enum.join(recent, "\n")) <= body_budget do
      recent
    else
      n = length(recent)

      per_entry_cap =
        max(80, div(body_budget - max(0, n - 1), max(n, 1)))

      capped = Enum.map(recent, &truncate_line(&1, per_entry_cap))

      fill_recent(Enum.reverse(capped), body_budget, [], 0)
      |> Enum.reverse()
    end
  end

  defp fill_recent([], _budget, kept, _used), do: kept

  defp fill_recent([line | rest], budget, kept, used) do
    sep = if kept == [], do: 0, else: 1
    line_len = String.length(line)

    cond do
      used + sep + line_len <= budget ->
        fill_recent(rest, budget, [line | kept], used + sep + line_len)

      kept == [] ->
        [truncate_line(line, budget)]

      true ->
        remaining = budget - used - sep

        if remaining >= 24 do
          [truncate_line(line, remaining) | kept]
        else
          kept
        end
    end
  end

  defp strip_recent_context_loop(text, depth) when depth >= 4, do: text

  defp strip_recent_context_loop(text, depth) do
    next =
      Regex.replace(
        ~r/<sky_recent_context>(?:(?!<sky_recent_context>)[\s\S])*?<\/sky_recent_context>/,
        text,
        "",
        global: true
      )

    if next == text, do: text, else: strip_recent_context_loop(next, depth + 1)
  end

  defp truncate_line(text, max_len) do
    cond do
      max_len <= 0 ->
        ""

      String.length(text) <= max_len ->
        text

      max_len == 1 ->
        "…"

      true ->
        text
        |> String.slice(0, max_len - 1)
        |> String.trim_trailing()
        |> Kernel.<>("…")
    end
  end

  defp get_field(map, key) when is_map(map) do
    case Map.get(map, key) do
      nil -> Map.get(map, Atom.to_string(key))
      value -> value
    end
  end

  defp get_field(_, _), do: nil
end
