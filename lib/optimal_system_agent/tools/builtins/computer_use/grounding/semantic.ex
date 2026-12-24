defmodule OptimalSystemAgent.Tools.Builtins.ComputerUse.Grounding.Semantic do
  @moduledoc """
  Semantic AX grounding ported from Optimal Sky
  (`apps/desktop/src/sky/axSemanticGrounding.ts`).

  Runs after `Grounding.AX.ground_label/3` misses. Matches queries to target
  labels through concept synonym groups and glyph aliases, with DeixisBench
  deictic refusal, smallest-enclosing-interactive-leaf suppression, and a
  top-1 score + margin gate (`minScore = 0.78`, `minMargin = 0.14`).
  """

  alias OptimalSystemAgent.Tools.Builtins.ComputerUse.Grounding.AX

  @default_min_score 0.78
  @default_min_margin 0.14

  @primary_roles ~w(button menuitem dockitem tab link popupbutton checkbox switch searchfield textfield)
  @secondary_roles ~w(menubaritem menubutton radiobutton combobox segmentedcontrol disclosuretriangle)

  @core_deictics ~w(this that these those it them there here one ones thing things stuff other another same something anything someone)

  @visual_modifiers ~w(
    blue red green yellow orange purple pink black white gray grey dark light bright
    big large small little tiny huge wide narrow tall short round square left right
    top bottom upper lower middle center first second third fourth fifth last next
    previous prev above below under near beside nearby corner side
  )

  @strip_visual_prefix ~w(
    blue red green yellow orange purple pink black white gray grey dark light bright
    big large small little tiny huge wide narrow tall short round square circular
    top bottom upper lower
  )

  @generic_roles ~w(button btn icon link tab item box control element field input menu option checkbox switch toggle card row cell tile bar panel widget area spot place part section)

  @filler_words ~w(the a an over right just some any on in at of to by)

  @leading_verb_re ~r/^(?:(?:please|can you|could you|just|go ahead and)\s+)*(?:(?:click on|click|tap on|tap|press|hit|push|select|pick|choose|activate|open|show|view|go to|toggle|use|focus)\s+)+/iu
  @location_suffix_re ~r/\s+(?:in|on|at)\s+(?:the\s+)?(?:top|bottom|left|right|upper|lower|toolbar|header|sidebar|menubar|menu bar|corner|nav|navbar)(?:\s+(?:left|right|top|bottom|corner|bar|toolbar|header|sidebar))*$/iu
  @trailing_role_re ~r/\s+(?:button|btn|icon|symbol|glyph|tab|item|menu|dialog|modal|window|panel|bar|field|box)$/iu

  @glyph_pairs [
    {"+", "plus"},
    {"× ✕ ✖", "close x"},
    {"← ‹ ❮", "back arrow"},
    {"→ › ❯", "forward"},
    {"↻ ⟳ ↺", "reload"},
    {"⚙ ⚙️", "gear"},
    {"🔍 🔎", "magnifying glass"},
    {"🗑 🗑️", "trash"},
    {"⋯ ⋮ ...", "three dots"},
    {"✈ ➤", "paper plane"},
    {"↓ ⬇", "download"},
    {"★ ☆", "star"},
    {"🔔", "bell"}
  ]

  @glyph_aliases (for {glyphs, alias_name} <- @glyph_pairs,
                      g <- String.split(glyphs, " ", trim: true),
                      into: %{} do
                    {g, alias_name}
                  end)

  @raw_concepts [
    {"send-reply",
     "send|send it|submit|submit it|reply|reply to it|deliver|dispatch|send message|send reply|send email|paper plane|paper airplane|airplane",
     "send|submit|reply|deliver|send now|send message|send email|submit form|paper plane|paper airplane"},
    {"publish-post", "publish|publish it|post|post it|post reply|post comment|go live|ship it",
     "publish|post|go live|publish now|post comment|post reply"},
    {"notifications",
     "alerts|my alerts|alert|bell|notifications|my notifications|notifs|inbox alerts|updates|activity|pings|mentions",
     "notifications|notification|alerts|activity|bell|inbox|updates|mentions"},
    {"settings",
     "gear|cog|cogwheel|wrench|prefs|pref|preferences|settings|system settings|system preferences|config|configure|configuration|options|setup|control panel",
     "settings|preferences|options|configuration|configure|account settings|app settings|general settings|gear|cog|prefs"},
    {"search", "find|look up|lookup|search|magnifying glass|magnifier|loupe|query|filter|locate",
     "search|find|filter|lookup|search bar|search field|quick find|find in page|magnifying glass|magnifier"},
    {"close-dismiss",
     "dismiss|dismiss it|shut|shut it|close|close it|close x|x|cross|exit|cancel|cancel it|abort|nevermind|never mind|back out|close window|close dialog|close modal|get rid of",
     "close|cancel|dismiss|exit|no thanks|not now|hide|close window|close dialog|close tab|close x|x|cross"},
    {"create-add",
     "add new|plus|plus sign|new|create|create new|add|compose|make new|start new|write new|draft",
     "new|create|add|compose|plus|new item|new file|new note|new message|new chat|new tab|new document|new project|new folder|create new|add item"},
    {"share",
     "copy link|copy url|share|share it|share link|invite|send link|export link|collaborate|upload arrow",
     "share|copy link|copy url|invite|share link|collaborate"},
    {"delete-trash",
     "trash|trash it|trash can|trashcan|bin|recycle bin|garbage|delete|delete it|remove|remove it|erase|discard|throw away|toss|wipe",
     "delete|remove|trash|bin|move to trash|discard|erase|delete item|delete account|delete project|empty trash"},
    {"save", "save|save it|save changes|keep|keep changes|floppy|apply|confirm",
     "save|save changes|apply|keep|save as|confirm|ok"},
    {"edit", "edit|edit it|pencil|modify|rename", "edit|rename|modify|pencil"},
    {"refresh",
     "refresh|refresh it|reload|reload page|reload this page|sync|sync now|retry|try again|circular arrow",
     "refresh|reload|sync|retry|try again|reload page|reload this page"},
    {"back",
     "go back|back|back arrow|left arrow|chevron left|previous arrow|previous|prev|return|step back|navigate back",
     "back|previous|go back|return|back arrow|navigate back"},
    {"next-continue",
     "next|continue|proceed|go forward|forward|forward arrow|right arrow|advance|keep going|skip",
     "next|continue|forward|proceed|skip|go forward"},
    {"profile-account", "profile|my profile|account|my account|avatar|user",
     "profile|account|my account|user profile|manage account"},
    {"help", "help|support|question mark|docs|documentation|guide|about|faq",
     "help|support|documentation|about|faq|help center"},
    {"download",
     "download|download it|download arrow|down arrow|get file|export|export it|export file|save file|save to disk",
     "download|export|save file|download file|export file"},
    {"upload", "upload|attach|paperclip|attach file|add file|import|browse files",
     "upload|attach|attach file|import|choose file|add attachment"},
    {"play", "play|resume|start playing|unpause", "play|resume"},
    {"pause", "pause|stop playing|hold", "pause|stop"},
    {"mute", "mute|silence|turn off sound|mic off|unmute", "mute|unmute|audio|microphone"},
    {"bookmark", "star|star it|favorite|bookmark|save bookmark|heart|like",
     "bookmark|favorite|star|like"},
    {"copy", "copy|copy it|copy text|duplicate|clone", "copy|duplicate|clone|copy to clipboard"},
    {"home", "home|go home|house|dashboard|main page|overview", "home|dashboard|overview"},
    {"auth", "sign on|log me in|sign me in|authenticate|login|signin|unlock",
     "sign in|log in|login|signin|enter password|unlock|authenticate"},
    {"more", "three dots|ellipsis|overflow|hamburger|more options|more actions|kebab",
     "more|more options|more actions|menu|show more"},
    {"calendar", "calendar|schedule|my schedule|events|agenda",
     "calendar|schedule|events|agenda"},
    {"messages", "messages|my messages|chats|dms|mail|email|my email|envelope",
     "messages|chat|inbox|mail|email|direct messages"},
    {"print", "print|print it|printer|print page", "print|print page"},
    {"theme", "dark mode|night mode|light mode|moon|sun|theme|appearance",
     "appearance|theme|dark mode|light mode|toggle theme"}
  ]

  @concepts (for {id, queries, targets} <- @raw_concepts do
               %{
                 id: id,
                 queries: String.split(queries, "|", trim: true),
                 targets: String.split(targets, "|", trim: true)
               }
             end)

  def concepts, do: @concepts
  def glyph_aliases, do: @glyph_aliases

  # ── Public API ──────────────────────────────────────────────────────

  @doc """
  Ground `query` against AX elements (raw or indexed) using concept groups.

  Returns `%{element, ref, name, score}` or `nil`.
  """
  def ground(query, elements, opts \\ []) when is_list(elements) do
    indexed =
      case elements do
        [%{ref: _} | _] -> elements
        _ -> AX.format_elements(elements, 150).indexed
      end

    ground_indexed(query, indexed, opts)
  end

  def ground_indexed(query, indexed, opts \\ []) when is_list(indexed) do
    trimmed = String.trim(to_string(query || ""))

    cond do
      trimmed == "" or Regex.match?(~r/^#\d+$/, trimmed) ->
        nil

      true ->
        query_norm = AX.normalize_match(trimmed)

        query_plain =
          case AX.strip_punct(query_norm) do
            "" -> Map.get(@glyph_aliases, trimmed, "")
            plain -> plain
          end

        if query_plain == "" or deictic_or_ambiguous?(query_plain) do
          nil
        else
          list = Enum.take(indexed, 150)

          if list == [] do
            nil
          else
            do_ground(trimmed, query_plain, list, opts)
          end
        end
    end
  end

  # ── Core algorithm ──────────────────────────────────────────────────

  defp do_ground(_trimmed, query_plain, list, opts) do
    min_score = clamp_opt(Keyword.get(opts, :min_score), @default_min_score)
    min_margin = clamp_opt(Keyword.get(opts, :min_margin), @default_min_margin)

    {_intent, core_plain, visual_core} = extract_core(query_plain)

    matched_concepts = match_concepts([core_plain])

    {matched_concepts, resolved_core} =
      if matched_concepts == [] and visual_core != "" and visual_core != core_plain do
        case match_concepts([visual_core]) do
          [] -> {[], core_plain}
          found -> {found, visual_core}
        end
      else
        {matched_concepts, core_plain}
      end

    has_foreground = Enum.any?(list, fn item -> source_of(item) != "dock" end)
    mentions_system_or_dock = Regex.match?(~r/\b(?:system|dock|macos)\b/i, query_plain)

    det_scores =
      Enum.map(list, fn item ->
        score_deterministic(
          resolved_core,
          matched_concepts,
          item,
          has_foreground,
          mentions_system_or_dock
        )
      end)

    final_scores = det_scores

    suppressed = suppress_scores(list, final_scores, min_score) |> MapSet.new()

    {top_idx, top_score, second_score} = top_two(final_scores, suppressed)

    cond do
      top_idx < 0 ->
        nil

      top_score < min_score ->
        nil

      top_score - second_score < min_margin ->
        nil

      true ->
        winner = Enum.at(list, top_idx)

        %{
          element: winner,
          ref: winner[:ref],
          name: winner[:name] || AX.display_name(winner),
          score: round3(top_score)
        }
    end
  end

  defp clamp_opt(v, _default) when is_number(v), do: max(0.0, min(1.0, v * 1.0))
  defp clamp_opt(_v, default), do: default

  defp source_of(item), do: to_string(Map.get(item, :source) || "app")

  defp match_concepts(forms) do
    for concept <- @concepts, Enum.any?(concept.queries, &(&1 in forms)) do
      {concept, 1.0}
    end
  end

  # ── Query normalization / deictic refusal ───────────────────────────

  defp strip_lead_verbs(plain) do
    @leading_verb_re
    |> Regex.replace(plain, "")
    |> String.trim()
  end

  def deictic_or_ambiguous?(query_plain) do
    if query_plain == "" do
      true
    else
      remainder = strip_lead_verbs(query_plain)

      if remainder == "" do
        true
      else
        tokens = String.split(remainder, " ", trim: true)

        if tokens == [] do
          true
        else
          {has_core, has_visual, has_role, all_special} =
            Enum.reduce(tokens, {false, false, false, true}, fn token,
                                                                {core, visual, role, special} ->
              is_core = token in @core_deictics
              is_visual = token in @visual_modifiers
              is_role = token in @generic_roles
              is_filler = token in @filler_words

              {
                core or is_core,
                visual or is_visual,
                role or is_role,
                special and (is_core or is_visual or is_role or is_filler)
              }
            end)

          all_special and (has_core or has_role or (has_visual and length(tokens) > 1))
        end
      end
    end
  end

  defp strip_leading_visual_words(phrase) do
    tokens = String.split(phrase, " ", trim: true)
    count = length(tokens)

    tokens
    |> Enum.with_index()
    |> Enum.drop_while(fn {token, idx} ->
      idx < count - 1 and token in @strip_visual_prefix
    end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.join(" ")
  end

  defp extract_core(query_plain) do
    intent_plain =
      query_plain
      |> strip_lead_verbs()
      |> then(&Regex.replace(@location_suffix_re, &1, ""))
      |> String.trim()

    core_plain =
      intent_plain
      |> then(&Regex.replace(~r/^(?:my|the|a|an)\s+/iu, &1, ""))
      |> then(&Regex.replace(~r/\s+(?:it|this|that|now|please)$/iu, &1, ""))
      |> then(&Regex.replace(@trailing_role_re, &1, ""))
      |> String.trim()

    resolved_core = if core_plain == "", do: intent_plain, else: core_plain
    visual_core = strip_leading_visual_words(resolved_core)
    {intent_plain, resolved_core, visual_core}
  end

  defp has_whole_word_phrase(haystack, needle) do
    haystack != "" and needle != "" and
      (haystack == needle or String.contains?(" " <> haystack <> " ", " " <> needle <> " "))
  end

  defp score_concept_candidate_field(cand_plain, concept) do
    if cand_plain == "" do
      0.0
    else
      cand_stripped_badge = Regex.replace(~r/\s+\d+$/u, cand_plain, "") |> String.trim()
      cand_words = String.split(cand_plain, " ", trim: true)

      Enum.reduce(concept.targets, 0.0, fn target, best ->
        cond do
          cand_plain == target ->
            1.0

          cand_stripped_badge != "" and cand_stripped_badge == target ->
            max(0.98, best)

          length(cand_words) <= 4 and has_whole_word_phrase(cand_plain, target) ->
            target_words = length(String.split(target, " ", trim: true))

            score =
              0.93 +
                0.05 * min(1.0, target_words / max(1, length(cand_words)))

            max(score, best)

          true ->
            best
        end
      end)
    end
  end

  defp normalize_candidate_field(raw) do
    if is_binary(raw) and raw != "" do
      case AX.strip_punct(AX.normalize_match(raw)) do
        "" -> Map.get(@glyph_aliases, String.trim(raw), "")
        plain -> plain
      end
    else
      ""
    end
  end

  defp score_deterministic(
         core_plain,
         matched_concepts,
         item,
         has_foreground,
         mentions_system_or_dock
       ) do
    fields =
      [
        Map.get(item, :title),
        Map.get(item, :description),
        Map.get(item, :value),
        Map.get(item, :name)
      ]
      |> Enum.map(&normalize_candidate_field/1)
      |> Enum.uniq()
      |> Enum.reject(&(&1 == ""))

    if fields == [] do
      0.0
    else
      best_raw =
        Enum.reduce(fields, 0.0, fn field, best ->
          best =
            if String.length(core_plain) >= 2 do
              field_no_badge = Regex.replace(~r/\s+\d+$/u, field, "") |> String.trim()

              if field == core_plain or field_no_badge == core_plain do
                max(best, 1.0)
              else
                best
              end
            else
              best
            end

          Enum.reduce(matched_concepts, best, fn {concept, q_match}, acc ->
            c_match = score_concept_candidate_field(field, concept)

            if c_match > 0 do
              max(acc, 0.85 * q_match * c_match)
            else
              acc
            end
          end)
        end)

      min(
        1.0,
        best_raw * role_weight(item) *
          source_weight(source_of(item), has_foreground, mentions_system_or_dock)
      )
    end
  end

  defp role_weight(item) do
    role = AX.short_role(AX.role_of(item))

    cond do
      role in @primary_roles -> 1.0
      role in @secondary_roles -> 0.96
      true -> 0.74
    end
  end

  defp source_weight(source, has_foreground, mentions_system_or_dock) do
    if source == "dock" and has_foreground and not mentions_system_or_dock, do: 0.82, else: 1.0
  end

  defp suppress_scores(list, scores, min_score) do
    indexed = Enum.with_index(list)
    score_at = fn i -> Enum.at(scores, i) || 0.0 end

    for {outer, i} <- indexed,
        score_i = score_at.(i),
        score_i > 0,
        outer_leaf = AX.interactive_leaf_role?(AX.role_of(outer)),
        Enum.any?(indexed, fn {inner, j} ->
          score_j = score_at.(j)

          j != i and score_j > 0 and AX.encloses?(outer, inner) and
            ((AX.interactive_leaf_role?(AX.role_of(inner)) and
                score_j >= max(min_score, score_i - if(outer_leaf, do: 0.12, else: 0.22))) or
               (not outer_leaf and
                  not AX.interactive_leaf_role?(AX.role_of(inner)) and
                  score_j >= score_i - 0.04))
        end) do
      i
    end
  end

  defp top_two(scores, suppressed) do
    scores
    |> Enum.with_index()
    |> Enum.reject(fn {_score, i} -> MapSet.member?(suppressed, i) end)
    |> Enum.reduce({-1, 0.0, 0.0}, fn {score, i}, {top_idx, top_score, second_score} ->
      cond do
        score > top_score -> {i, score, top_score}
        score > second_score -> {top_idx, top_score, score}
        true -> {top_idx, top_score, second_score}
      end
    end)
  end

  defp round3(v), do: Float.round(v * 1.0, 3)
end
