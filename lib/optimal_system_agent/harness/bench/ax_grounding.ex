defmodule OptimalSystemAgent.Harness.Bench.AxGrounding do
  @moduledoc """
  Accessibility-tree text and semantic grounding, ported verbatim from Optimal
  Sky's `axTextGrounding.ts` and `axSemanticGrounding.ts`.

  Pure Elixir: formats a compact 150-item `#N role "name" @x,y` table, scores
  label matches (exact > prefix > contains > token/Dice), prunes enclosing
  containers in favour of the smallest interactive leaf, and fuses 28 concept
  groups plus glyph aliases for icon-to-label requests. Used by the SkyBench
  Retina grounding port and usable by OSA's `find` / click-by-label paths.
  """

  @interactive_leaf_roles MapSet.new(~w(
    AXButton AXLink AXMenuItem AXTab AXRadioButton AXCheckBox AXTextField
    AXSearchField AXPopUpButton AXMenuBarItem AXMenuItem AXMenuBarItem
    AXDockItem AXMenuButton AXComboBox AXDisclosureTriangle AXSwitch
  ))

  @interactive_roles MapSet.put(@interactive_leaf_roles, "AXSegmentedControl")

  @overlay_roles MapSet.new(~w(AXMenuItem AXMenu AXPopover AXSheet AXDrawer))

  @semantic_min_score 0.78
  @semantic_min_margin 0.14

  @primary_roles MapSet.new(
                   String.split(
                     "AXButton AXMenuItem AXDockItem AXTab AXLink AXPopUpButton AXCheckBox AXSwitch AXSearchField AXTextField",
                     " "
                   )
                 )

  @secondary_roles MapSet.new(
                     String.split(
                       "AXMenuBarItem AXMenuButton AXRadioButton AXComboBox AXSegmentedControl AXDisclosureTriangle",
                       " "
                     )
                   )

  @core_deictics MapSet.new(
                   String.split(
                     "this that these those it them there here one ones thing things stuff other another same something anything someone",
                     " "
                   )
                 )

  @visual_modifiers MapSet.new(
                      String.split(
                        "blue red green yellow orange purple pink black white gray grey dark light bright big large small little tiny huge wide narrow tall short round square left right top bottom upper lower middle center first second third fourth fifth last next previous prev above below under near beside nearby corner side",
                        " "
                      )
                    )

  @strip_visual_prefix MapSet.new(
                         String.split(
                           "blue red green yellow orange purple pink black white gray grey dark light bright big large small little tiny huge wide narrow tall short round square circular top bottom upper lower",
                           " "
                         )
                       )

  @generic_roles MapSet.new(
                   String.split(
                     "button btn icon link tab item box control element field input menu option checkbox switch toggle card row cell tile bar panel widget area spot place part section",
                     " "
                   )
                 )

  @filler_words MapSet.new(
                  String.split("the a an over right just some any on in at of to by", " ")
                )

  @leading_verb_re Regex.compile!(
                     "^(?:(?:please|can you|could you|just|go ahead and)\\s+)*(?:(?:click on|click|tap on|tap|press|hit|push|select|pick|choose|activate|open|show|view|go to|toggle|use|focus)\\s+)+",
                     "iu"
                   )

  @location_suffix_re Regex.compile!(
                        "\\s+(?:in|on|at)\\s+(?:the\\s+)?(?:top|bottom|left|right|upper|lower|toolbar|header|sidebar|menubar|menu bar|corner|nav|navbar)(?:\\s+(?:left|right|top|bottom|corner|bar|toolbar|header|sidebar))*$",
                        "iu"
                      )

  @trailing_role_re Regex.compile!(
                      "\\s+(?:button|btn|icon|symbol|glyph|tab|item|menu|dialog|modal|window|panel|bar|field|box)$",
                      "iu"
                    )

  @glyph_aliases Map.new([
                   {"+", "plus"},
                   {"×", "close x"},
                   {"✕", "close x"},
                   {"✖", "close x"},
                   {"←", "back arrow"},
                   {"‹", "back arrow"},
                   {"❮", "back arrow"},
                   {"→", "forward"},
                   {"›", "forward"},
                   {"❯", "forward"},
                   {"↻", "reload"},
                   {"⟳", "reload"},
                   {"↺", "reload"},
                   {"⚙", "gear"},
                   {"⚙️", "gear"},
                   {"🔍", "magnifying glass"},
                   {"🔎", "magnifying glass"},
                   {"🗑", "trash"},
                   {"🗑️", "trash"},
                   {"⋯", "three dots"},
                   {"⋮", "three dots"},
                   {"...", "three dots"},
                   {"✈", "paper plane"},
                   {"➤", "paper plane"},
                   {"↓", "download"},
                   {"⬇", "download"},
                   {"★", "star"},
                   {"☆", "star"},
                   {"🔔", "bell"}
                 ])

  @concepts [
              {"send-reply",
               "send|send it|submit|submit it|reply|reply to it|deliver|dispatch|send message|send reply|send email|paper plane|paper airplane|airplane",
               "send|submit|reply|deliver|send now|send message|send email|submit form|paper plane|paper airplane"},
              {"publish-post",
               "publish|publish it|post|post it|post reply|post comment|go live|ship it",
               "publish|post|go live|publish now|post comment|post reply"},
              {"notifications",
               "alerts|my alerts|alert|bell|notifications|my notifications|notifs|inbox alerts|updates|activity|pings|mentions",
               "notifications|notification|alerts|activity|bell|inbox|updates|mentions"},
              {"settings",
               "gear|cog|cogwheel|wrench|prefs|pref|preferences|settings|system settings|system preferences|config|configure|configuration|options|setup|control panel",
               "settings|preferences|options|configuration|configure|account settings|app settings|general settings|gear|cog|prefs"},
              {"search",
               "find|look up|lookup|search|magnifying glass|magnifier|loupe|query|filter|locate",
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
              {"mute", "mute|silence|turn off sound|mic off|unmute",
               "mute|unmute|audio|microphone"},
              {"bookmark", "star|star it|favorite|bookmark|save bookmark|heart|like",
               "bookmark|favorite|star|like"},
              {"copy", "copy|copy it|copy text|duplicate|clone",
               "copy|duplicate|clone|copy to clipboard"},
              {"home", "home|go home|house|dashboard|main page|overview",
               "home|dashboard|overview"},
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
            |> Enum.map(fn {id, queries, targets} ->
              %{
                id: id,
                queries: String.split(queries, "|"),
                targets: String.split(targets, "|")
              }
            end)

  # ── Field access (atom or string keys) ────────────────────────────────

  defp field(el, key, default \\ nil) do
    case Map.fetch(el, key) do
      {:ok, v} -> if is_nil(v), do: default, else: v
      :error -> Map.get(el, Atom.to_string(key), default)
    end
  end

  # ── Public: formatting and grounding ──────────────────────────────────

  @doc "Formats elements into the compact 150-item `#N role \"name\" @x,y` listing."
  def format_ax_elements(elements, max_items \\ 150) do
    cap = max(1, min(300, max_items))

    prioritized =
      elements
      |> Enum.with_index()
      |> Enum.map(fn {el, idx} ->
        %{el: el, idx: idx, prio: ax_priority(el), name: ax_display_name(el)}
      end)
      |> Enum.filter(fn item ->
        item.name != "" or
          MapSet.member?(@interactive_roles, to_string(field(item.el, :role, "")))
      end)
      |> Enum.sort_by(fn item -> {item.prio, item.idx} end)
      |> Enum.take(cap)

    {indexed_rev, lines_rev, _} =
      Enum.reduce(prioritized, {[], [], 1}, fn entry, {indexed, lines, ref} ->
        role = ax_short_role(to_string(field(entry.el, :role, "")))
        x = js_round(field(entry.el, :cx, 0))
        y = js_round(field(entry.el, :cy, 0))

        item =
          entry.el
          |> Map.put(:ref, ref)
          |> Map.put(:name, entry.name)

        line = "##{ref} #{role} \"#{entry.name}\" @#{x},#{y}"
        {[item | indexed], [line | lines], ref + 1}
      end)

    {lines_rev |> Enum.reverse() |> Enum.join("\n"), Enum.reverse(indexed_rev)}
  end

  @doc "Resolve a `#N` ref or fuzzy label against AX elements."
  def ground_ax_label(label, elements, indexed \\ nil) do
    trimmed = String.trim(to_string(label))

    if trimmed == "" do
      nil
    else
      list = indexed || elem(format_ax_elements(elements), 1)

      case Regex.run(~r/^#(\d+)$/u, trimmed) do
        [_, num] ->
          ref_num = String.to_integer(num)

          case Enum.find(list, fn item -> field(item, :ref) == ref_num end) do
            nil ->
              nil

            found ->
              %{
                element: found,
                ref: field(found, :ref),
                name: field(found, :name, ""),
                score: 1.0
              }
          end

        _ ->
          ground_label_fuzzy(trimmed, list)
      end
    end
  end

  defp ground_label_fuzzy(trimmed, list) do
    query_norm = ax_normalize_match(trimmed)
    query_plain = ax_strip_punct(query_norm)

    if query_norm == "" do
      nil
    else
      matched =
        list
        |> Enum.map(fn item ->
          role = to_string(field(item, :role, ""))
          role_short = ax_short_role(role)
          name = to_string(field(item, :name, ""))

          candidates =
            [
              to_string(field(item, :title, "")),
              to_string(field(item, :description, "")),
              to_string(field(item, :value, "")),
              if(name != "", do: "#{role_short} #{name}", else: "")
            ]
            |> Enum.reject(&(&1 == ""))

          best_field_score =
            Enum.reduce(candidates, 0.0, fn cand, best ->
              s = score_ax_text_match(query_norm, query_plain, cand)
              if s > best, do: s, else: best
            end)

          leaf = MapSet.member?(@interactive_leaf_roles, role)
          interactive = leaf or MapSet.member?(@interactive_roles, role)
          threshold = if interactive, do: 0.55, else: 0.85

          if best_field_score >= threshold do
            overlay = ax_priority(item) == 0

            rank_score =
              best_field_score + if(leaf, do: 0.05, else: if(interactive, do: 0.03, else: 0.0)) +
                if(overlay, do: 0.02, else: 0.0)

            %{
              item: item,
              text_score: best_field_score,
              interactive: interactive,
              leaf: leaf,
              overlay: overlay,
              area: ax_element_area(item),
              rank_score: rank_score
            }
          end
        end)
        |> Enum.reject(&is_nil/1)

      if matched == [] do
        nil
      else
        active =
          matched
          |> Enum.with_index()
          |> Enum.reject(fn {outer, i} ->
            Enum.any?(Enum.with_index(matched), fn {inner, j} ->
              i != j and ax_encloses(outer.item, inner.item) and
                ((inner.leaf and
                    inner.text_score >= outer.text_score - if(outer.leaf, do: 0.12, else: 0.18)) or
                   (not outer.leaf and not inner.leaf and
                      inner.text_score >= outer.text_score - 0.04))
            end)
          end)
          |> Enum.map(fn {c, _} -> c end)

        pool = if active != [], do: active, else: matched
        best = pick_best_label(pool)

        display_score =
          min(
            1.0,
            best.text_score + if(best.interactive, do: 0.03, else: 0.0) +
              if(best.overlay, do: 0.02, else: 0.0)
          )

        %{
          element: best.item,
          ref: field(best.item, :ref),
          name: non_empty(field(best.item, :name, ""), fn -> ax_display_name(best.item) end),
          score: Float.round(display_score * 1.0, 3)
        }
      end
    end
  end

  defp pick_best_label([best | rest]) do
    Enum.reduce(rest, best, fn cand, best ->
      cond do
        abs(cand.rank_score - best.rank_score) > 0.001 ->
          if cand.rank_score > best.rank_score, do: cand, else: best

        cand.leaf != best.leaf ->
          if cand.leaf, do: cand, else: best

        cand.overlay != best.overlay ->
          if cand.overlay, do: cand, else: best

        cand.area > 0 and best.area > 0 and cand.area != best.area ->
          if cand.area < best.area, do: cand, else: best

        cand.area > 0 and best.area == 0 ->
          cand

        field(cand.item, :depth, 0) > field(best.item, :depth, 0) ->
          cand

        true ->
          best
      end
    end)
  end

  @doc "Semantic grounding with 28 concept groups, glyph aliases and DeixisBench refusal."
  def ground_ax_semantic(query, elements, indexed \\ nil, opts \\ []) do
    trimmed = String.trim(to_string(query))

    if trimmed == "" or Regex.match?(~r/^#\d+$/u, trimmed) do
      nil
    else
      query_norm = ax_normalize_match(trimmed)
      query_plain_raw = ax_strip_punct(query_norm)

      query_plain =
        if query_plain_raw == "", do: Map.get(@glyph_aliases, trimmed, ""), else: query_plain_raw

      if query_plain == "" or deictic_or_ambiguous?(query_plain) do
        nil
      else
        list = (indexed || elem(format_ax_elements(elements, 150), 1)) |> Enum.take(150)

        if list == [] do
          nil
        else
          min_score = Keyword.get(opts, :min_score, @semantic_min_score)
          min_margin = Keyword.get(opts, :min_margin, @semantic_min_margin)

          {intent_plain, core_plain, visual_core} = extract_semantic_core(query_plain)

          matched_concepts = match_concepts([intent_plain, core_plain])

          {matched_concepts, resolved_core} =
            if matched_concepts == [] and visual_core != "" and visual_core != core_plain do
              found = match_concepts([visual_core])
              if found != [], do: {found, visual_core}, else: {matched_concepts, core_plain}
            else
              {matched_concepts, core_plain}
            end

          has_foreground =
            Enum.any?(list, fn item -> to_string(field(item, :source, "")) != "dock" end)

          mentions_system_or_dock = Regex.match?(~r/\b(?:system|dock|macos)\b/iu, query_plain)

          det_scores =
            Enum.map(list, fn item ->
              score_deterministic_semantic(
                resolved_core,
                matched_concepts,
                item,
                has_foreground,
                mentions_system_or_dock
              )
            end)

          ranker_map = run_semantic_ranker(opts[:semantic_ranker], trimmed, list)

          final_scores =
            list
            |> Enum.with_index()
            |> Enum.map(fn {item, i} ->
              det = Enum.at(det_scores, i, 0.0)
              role_weight = semantic_role_weight(to_string(field(item, :role, "")))

              case ranker_map do
                nil ->
                  det

                map ->
                  case Map.get(map, i) do
                    nil ->
                      det * 0.65

                    raw_rank ->
                      rank_role = raw_rank * role_weight
                      if det > 0, do: min(1.0, 0.75 * rank_role + 0.25 * det), else: rank_role
                  end
              end
            end)

          suppressed = suppress_semantic(list, final_scores, min_score)

          {top_idx, top_score, second_score} =
            Enum.reduce(Enum.with_index(final_scores), {-1, 0.0, 0.0}, fn {score, i},
                                                                          {ti, ts, ss} ->
              cond do
                Enum.at(suppressed, i) ->
                  {ti, ts, ss}

                score > ts ->
                  {i, score, ts}

                score > ss ->
                  {ti, ts, score}

                true ->
                  {ti, ts, ss}
              end
            end)

          if top_idx < 0 or top_score < min_score or top_score - second_score < min_margin do
            nil
          else
            winner = Enum.at(list, top_idx)
            winner_name = to_string(field(winner, :name, ""))

            %{
              element: winner,
              ref: field(winner, :ref),
              name: non_empty(winner_name, fn -> ax_display_name(winner) end),
              score: Float.round(top_score * 1.0, 3)
            }
          end
        end
      end
    end
  end

  # ── Formatting helpers ────────────────────────────────────────────────

  def is_ax_interactive_leaf_role(role), do: MapSet.member?(@interactive_leaf_roles, role)

  def ax_element_area(el) do
    w = num_field(el, :w)
    h = num_field(el, :h)
    w = if w > 0, do: w, else: 0
    h = if h > 0, do: h, else: 0
    w * h
  end

  def ax_encloses(outer, inner, tolerance_px \\ 4) do
    outer_area = ax_element_area(outer)
    inner_area = ax_element_area(inner)

    if outer_area <= 0 or inner_area <= 0 or inner_area >= outer_area do
      false
    else
      ox = num_field(outer, :x)
      oy = num_field(outer, :y)
      ow = num_field(outer, :w)
      oh = num_field(outer, :h)
      ix1 = num_field(inner, :x)
      iy1 = num_field(inner, :y)
      iw = num_field(inner, :w)
      ih = num_field(inner, :h)
      ix2 = ix1 + iw
      iy2 = iy1 + ih

      if ix1 >= ox - tolerance_px and iy1 >= oy - tolerance_px and
           ix2 <= ox + ow + tolerance_px and iy2 <= oy + oh + tolerance_px do
        true
      else
        inter_w = max(0, min(ox + ow, ix2) - max(ox, ix1))
        inter_h = max(0, min(oy + oh, iy2) - max(oy, iy1))
        overlap_ratio = inter_w * inter_h / inner_area
        icx = num_field(inner, :cx)
        icy = num_field(inner, :cy)
        center_inside = icx >= ox and icx <= ox + ow and icy >= oy and icy <= oy + oh
        center_inside and overlap_ratio >= 0.8
      end
    end
  end

  def ax_short_role(role) do
    clean = if String.starts_with?(role, "AX"), do: String.slice(role, 2..-1//1), else: role
    lower = String.downcase(clean)
    if lower == "", do: "control", else: lower
  end

  def ax_clean_text(raw, max_len \\ 80)

  def ax_clean_text(raw, max_len) when is_binary(raw) do
    cleaned =
      raw
      |> normalize_nfkc()
      |> strip_unsafe_format_chars()
      |> String.replace(~r/\s+/u, " ")
      |> String.replace("\"", "'")
      |> String.trim()

    String.slice(cleaned, 0, max_len)
  end

  def ax_clean_text(_, _max_len), do: ""

  def ax_display_name(el) do
    title = ax_clean_text(field(el, :title, ""))

    if title != "",
      do: title,
      else:
        ax_clean_text(field(el, :description, ""))
        |> then(fn d -> if d != "", do: d, else: ax_clean_text(field(el, :value, "")) end)
  end

  defp ax_priority(el) do
    source = to_string(field(el, :source, ""))
    role = to_string(field(el, :role, ""))
    subrole = to_string(field(el, :subrole, ""))

    cond do
      source == "overlay" or MapSet.member?(@overlay_roles, role) or
          Regex.match?(~r/Popover|Sheet|Dialog|Floating/iu, subrole) ->
        0

      source == "app" ->
        1

      source == "menubar" ->
        2

      source == "dock" ->
        3

      true ->
        4
    end
  end

  def ax_normalize_match(value) do
    value
    |> normalize_nfkc()
    |> strip_unsafe_format_chars()
    |> String.downcase()
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
  end

  def ax_strip_punct(value) do
    value
    |> String.replace(~r/[^\p{L}\p{N}]+/u, " ")
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
  end

  def score_ax_text_match(query_norm, query_plain, candidate_raw) do
    cand_norm = ax_normalize_match(candidate_raw)

    cond do
      cand_norm == "" ->
        0.0

      cand_norm == query_norm ->
        1.0

      true ->
        cand_plain = ax_strip_punct(cand_norm)

        cond do
          cand_plain == "" ->
            0.0

          query_plain != "" and cand_plain == query_plain ->
            0.97

          String.starts_with?(cand_norm, query_norm) or
              (query_plain != "" and String.starts_with?(cand_plain, query_plain)) ->
            ratio = min(1.0, String.length(query_plain) / max(1, String.length(cand_plain)))
            next_char = String.at(cand_plain, String.length(query_plain))

            cond do
              next_char == nil or next_char == " " ->
                0.88 + 0.08 * ratio

              not String.contains?(cand_plain, " ") or ratio >= 0.65 ->
                0.8 + 0.08 * ratio

              true ->
                continue_score(query_plain, cand_plain)
            end

          true ->
            continue_score(query_plain, cand_plain)
        end
    end
  end

  defp continue_score(query_plain, cand_plain) do
    cond do
      query_plain != "" and String.contains?(cand_plain, query_plain) ->
        tokens = String.split(cand_plain, " ", trim: true)
        exact_word = query_plain in tokens
        ratio = min(1.0, String.length(query_plain) / max(1, String.length(cand_plain)))

        if exact_word or ratio >= 0.6 do
          if(exact_word, do: 0.83, else: 0.76) + 0.08 * ratio
        else
          fallback_score(query_plain, cand_plain)
        end

      query_plain != "" and String.contains?(query_plain, cand_plain) and
          String.length(cand_plain) >= 3 ->
        0.72 + 0.08 * min(1.0, String.length(cand_plain) / max(1, String.length(query_plain)))

      true ->
        fallback_score(query_plain, cand_plain)
    end
  end

  defp fallback_score(query_plain, cand_plain) do
    q_tokens = String.split(query_plain, " ", trim: true)
    c_tokens = String.split(cand_plain, " ", trim: true)

    if q_tokens != [] and c_tokens != [] do
      c_set = MapSet.new(c_tokens)
      shared = Enum.count(q_tokens, &MapSet.member?(c_set, &1))
      token_score = shared / max(length(q_tokens), length(c_tokens))
      dice = bigram_dice(query_plain, cand_plain)
      max(token_score * 0.82, dice * 0.84)
    else
      bigram_dice(query_plain, cand_plain) * 0.84
    end
  end

  defp bigram_dice(a, b) do
    ag = String.graphemes(a)
    bg = String.graphemes(b)

    if length(ag) < 2 or length(bg) < 2 do
      if a == b, do: 1.0, else: 0.0
    else
      a_bigrams = bigrams(ag)

      counts =
        Enum.reduce(a_bigrams, %{}, fn gram, acc -> Map.update(acc, gram, 1, &(&1 + 1)) end)

      {overlap, _} =
        bg
        |> bigrams()
        |> Enum.reduce({0, counts}, fn gram, {overlap, counts} ->
          case Map.get(counts, gram, 0) do
            c when c > 0 -> {overlap + 1, Map.put(counts, gram, c - 1)}
            _ -> {overlap, counts}
          end
        end)

      2.0 * overlap / (length(ag) - 1 + (length(bg) - 1))
    end
  end

  defp bigrams(graphemes) do
    graphemes
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.map(&Enum.join/1)
  end

  # ── Semantic grounding helpers ────────────────────────────────────────

  defp semantic_role_weight(role) do
    cond do
      MapSet.member?(@primary_roles, role) -> 1.0
      MapSet.member?(@secondary_roles, role) -> 0.96
      true -> 0.74
    end
  end

  defp semantic_source_weight(source, has_foreground, mentions_system_or_dock) do
    if source == "dock" and has_foreground and not mentions_system_or_dock, do: 0.82, else: 1.0
  end

  defp strip_semantic_lead_verbs(plain) do
    Regex.replace(@leading_verb_re, plain, "") |> String.trim()
  end

  defp deictic_or_ambiguous?(query_plain) do
    if query_plain == "" do
      true
    else
      remainder = strip_semantic_lead_verbs(query_plain)

      if remainder == "" do
        true
      else
        tokens = String.split(remainder, " ", trim: true)

        if tokens == [] do
          true
        else
          Enum.reduce_while(tokens, {false, false, false}, fn token,
                                                              {has_core, has_visual, has_role} ->
            is_core = MapSet.member?(@core_deictics, token)
            is_visual = MapSet.member?(@visual_modifiers, token)
            is_role = MapSet.member?(@generic_roles, token)
            is_filler = MapSet.member?(@filler_words, token)

            if not is_core and not is_visual and not is_role and not is_filler do
              {:halt, {:literal, has_core, has_visual, has_role}}
            else
              {:cont, {has_core or is_core, has_visual or is_visual, has_role or is_role}}
            end
          end)
          |> case do
            {:literal, _, _, _} ->
              false

            {has_core, has_visual, has_role} ->
              has_core or has_role or (has_visual and length(tokens) > 1)
          end
        end
      end
    end
  end

  defp strip_leading_visual_words(phrase) do
    tokens = String.split(phrase, " ", trim: true)

    start =
      Enum.reduce_while(Enum.with_index(tokens), 0, fn {tok, i}, idx ->
        if i < length(tokens) - 1 and MapSet.member?(@strip_visual_prefix, tok) do
          {:cont, idx + 1}
        else
          {:halt, idx}
        end
      end)

    tokens |> Enum.drop(start) |> Enum.join(" ")
  end

  defp extract_semantic_core(query_plain) do
    intent_plain =
      query_plain
      |> strip_semantic_lead_verbs()
      |> then(&Regex.replace(@location_suffix_re, &1, ""))
      |> String.trim()

    core_plain =
      intent_plain
      |> String.replace(~r/^(?:my|the|a|an)\s+/iu, "")
      |> String.replace(~r/\s+(?:it|this|that|now|please)$/iu, "")
      |> then(&Regex.replace(@trailing_role_re, &1, ""))
      |> String.trim()

    resolved_core = if core_plain == "", do: intent_plain, else: core_plain
    visual_core = strip_leading_visual_words(resolved_core)
    {intent_plain, resolved_core, visual_core}
  end

  defp match_concepts(forms) do
    Enum.flat_map(@concepts, fn concept ->
      if Enum.any?(concept.queries, &(&1 in forms)) do
        [%{concept: concept, q_match: 1.0}]
      else
        []
      end
    end)
  end

  defp has_whole_word_phrase(haystack, needle) do
    haystack != "" and needle != "" and
      (haystack == needle or String.contains?(" " <> haystack <> " ", " " <> needle <> " "))
  end

  defp score_concept_candidate_field(cand_plain, concept) do
    if cand_plain == "" do
      0.0
    else
      cand_stripped_badge = String.replace(cand_plain, ~r/\s+\d+$/u, "") |> String.trim()
      cand_words = String.split(cand_plain, " ", trim: true)

      Enum.reduce(concept.targets, 0.0, fn target, best ->
        cond do
          cand_plain == target ->
            1.0

          cand_stripped_badge != "" and cand_stripped_badge == target ->
            max(0.98, best)

          length(cand_words) <= 4 and has_whole_word_phrase(cand_plain, target) ->
            target_words = length(String.split(target, " ", trim: true))
            score = 0.93 + 0.05 * min(1.0, target_words / max(1, length(cand_words)))
            max(score, best)

          true ->
            best
        end
      end)
    end
  end

  defp normalize_candidate_field(raw) when is_binary(raw) and raw != "" do
    plain = ax_strip_punct(ax_normalize_match(raw))
    if plain != "", do: plain, else: Map.get(@glyph_aliases, String.trim(raw), "")
  end

  defp normalize_candidate_field(_), do: ""

  defp score_deterministic_semantic(
         core_plain,
         matched_concepts,
         item,
         has_foreground,
         mentions_system_or_dock
       ) do
    fields =
      [field(item, :title, ""), field(item, :description, ""), field(item, :value, "")]
      |> Enum.map(&normalize_candidate_field/1)
      |> Enum.reject(&(&1 == ""))

    if fields == [] do
      0.0
    else
      best_raw =
        Enum.reduce(fields, 0.0, fn field, best ->
          best =
            if String.length(core_plain) >= 2 do
              field_no_badge = String.replace(field, ~r/\s+\d+$/u, "") |> String.trim()

              if field == core_plain or field_no_badge == core_plain,
                do: max(best, 1.0),
                else: best
            else
              best
            end

          Enum.reduce(matched_concepts, best, fn %{concept: c, q_match: q_match}, acc ->
            c_match = score_concept_candidate_field(field, c)
            if c_match > 0, do: max(acc, 0.85 * q_match * c_match), else: acc
          end)
        end)

      min(
        1.0,
        best_raw * semantic_role_weight(to_string(field(item, :role, ""))) *
          semantic_source_weight(
            to_string(field(item, :source, "")),
            has_foreground,
            mentions_system_or_dock
          )
      )
    end
  end

  defp run_semantic_ranker(nil, _query, _list), do: nil

  defp run_semantic_ranker(ranker, query, list) when is_function(ranker, 2) do
    candidates =
      Enum.map(list, fn item ->
        %{
          ref: "##{field(item, :ref)}",
          role: to_string(field(item, :role, "")),
          name: non_empty(field(item, :name, ""), fn -> ax_display_name(item) end),
          source: field(item, :source)
        }
      end)

    case ranker.(query, candidates) do
      out when is_list(out) ->
        Enum.reduce(out, %{}, fn
          %{index: idx, score: score}, acc
          when is_integer(idx) and idx >= 0 and idx < length(list) and is_number(score) ->
            clamped = max(0.0, min(1.0, score * 1.0))
            if clamped > Map.get(acc, idx, -1.0), do: Map.put(acc, idx, clamped), else: acc

          _, acc ->
            acc
        end)

      _ ->
        nil
    end
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  defp suppress_semantic(list, final_scores, min_score) do
    indexed = Enum.with_index(list)

    Enum.map(indexed, fn {outer, i} ->
      score_i = Enum.at(final_scores, i, 0.0)

      if score_i <= 0 do
        false
      else
        outer_leaf = is_ax_interactive_leaf_role(to_string(field(outer, :role, "")))

        Enum.any?(indexed, fn {inner, j} ->
          if i == j do
            false
          else
            score_j = Enum.at(final_scores, j, 0.0)

            if score_j <= 0 or not ax_encloses(outer, inner) do
              false
            else
              inner_leaf = is_ax_interactive_leaf_role(to_string(field(inner, :role, "")))

              (inner_leaf and
                 score_j >= max(min_score, score_i - if(outer_leaf, do: 0.12, else: 0.22))) or
                (not outer_leaf and not inner_leaf and score_j >= score_i - 0.04)
            end
          end
        end)
      end
    end)
  end

  # ── Small helpers ─────────────────────────────────────────────────────

  defp non_empty(value, _fallback) when is_binary(value) and value != "", do: value
  defp non_empty(_, fallback), do: fallback.()

  defp num_field(el, key) do
    case field(el, key, 0) do
      n when is_number(n) -> n * 1.0
      _ -> 0.0
    end
  end

  defp js_round(v) when is_number(v), do: round(v)
  defp js_round(_), do: 0

  defp normalize_nfkc(s) do
    if function_exported?(:unicode, :characters_to_nfkc_binary, 1) do
      case :unicode.characters_to_nfkc_binary(s) do
        bin when is_binary(bin) -> bin
        _ -> s
      end
    else
      s
    end
  end

  defp strip_unsafe_format_chars(s) do
    String.replace(
      s,
      ~r/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f\x{200e}\x{200f}\x{202a}-\x{202e}\x{2066}-\x{2069}]/u,
      ""
    )
  end
end
