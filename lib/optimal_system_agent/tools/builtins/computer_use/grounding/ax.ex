defmodule OptimalSystemAgent.Tools.Builtins.ComputerUse.Grounding.AX do
  @moduledoc """
  Accessibility-tree text grounding ported from Optimal Sky
  (`apps/desktop/src/sky/axTextGrounding.ts`).

  - Compact `#<ref> <short-role> "<name>" @<cx>,<cy>` table (150 items,
    overlays → app → menubar → dock priority).
  - Scored label matching: exact 1.0, plain 0.97, prefix `0.88 + 0.08*ratio`,
    contains `0.83|0.76 + 0.08*ratio`, query-contains-candidate
    `0.72 + 0.08*ratio`, fallback `max(token_overlap*0.82, bigram_dice*0.84)`.
  - Interactive acceptance threshold 0.55, non-interactive 0.85; rank bonuses
    leaf +0.05 / interactive +0.03 / overlay +0.02.
  - Leaf-over-container pruning for nested AX containers (the ScreenSpot-Pro
    trick): an enclosing container is suppressed when an inner leaf scores
    within 0.12 (outer leaf) / 0.18 (outer container), or both non-leaf within
    0.04.
  - Falls back to `Grounding.Semantic` (concept groups + glyph aliases) after a
    text miss.
  """

  alias OptimalSystemAgent.Tools.Builtins.ComputerUse.Grounding.Semantic

  @interactive_leaf_roles ~w(
    button link menuitem tab radiobutton checkbox textfield searchfield
    popupbutton menubaritem dockitem menubutton combobox disclosuretriangle switch
  )
  @interactive_roles @interactive_leaf_roles ++ ["segmentedcontrol"]
  @overlay_roles ~w(menuitem menu popover sheet drawer)

  @enclosing_tolerance 4
  @interactive_threshold 0.55
  @non_interactive_threshold 0.85

  # ── Text normalization ──────────────────────────────────────────────

  @doc "Short lowercase role name (`AXButton` → `button`)."
  def short_role(role) do
    role
    |> to_string()
    |> String.replace_prefix("AX", "")
    |> String.downcase()
    |> String.replace(" ", "")
    |> case do
      "" -> "control"
      other -> other
    end
  end

  @doc "NFKC-normalized, format-char-stripped, single-spaced, trimmed text."
  def clean_text(raw, max_len \\ 80)

  def clean_text(nil, _max_len), do: ""

  def clean_text(raw, max_len) when is_binary(raw) do
    normalized =
      try do
        String.normalize(raw, :nfkc)
      rescue
        _ -> raw
      end

    normalized
    |> String.replace(~r/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u, "")
    |> String.replace(~r/\s+/u, " ")
    |> String.replace("\"", "'")
    |> String.trim()
    |> String.slice(0, max_len)
  end

  def clean_text(other, max_len), do: clean_text(to_string(other), max_len)

  @doc "Display name: cleaned title || description || value || name."
  def display_name(elem) do
    [field(elem, :title), field(elem, :description), field(elem, :value), field(elem, :name)]
    |> Enum.map(&clean_text/1)
    |> Enum.find("", &(&1 != ""))
  end

  defp field(elem, key), do: Map.get(elem, key) || Map.get(elem, to_string(key))

  def interactive_leaf_role?(role), do: short_role(role) in @interactive_leaf_roles
  def interactive_role?(role), do: short_role(role) in @interactive_roles

  @doc "True when the element looks pressable/interactive."
  def interactive?(elem) do
    actions = field(elem, :actions) || []

    interactive_role?(field(elem, :ax_role) || field(elem, :role)) or
      Enum.any?(
        actions,
        &(&1 in ["AXPress", "AXConfirm", "AXIncrement", "AXDecrement", "AXShowMenu"])
      )
  end

  # ── Table formatting ────────────────────────────────────────────────

  @doc """
  Format elements into the compact `#N role "name" @cx,cy` table.

  Returns `%{text: String.t(), indexed: [element_with_ref]}` where each indexed
  entry has `:ref`, `:name`, `:short_role`, `:cx`, `:cy` merged in.
  """
  def format_elements(elements, max_items \\ 150)

  def format_elements(elements, max_items) when is_list(elements) do
    cap = max(1, min(300, max_items))

    prioritized =
      elements
      |> Enum.with_index()
      |> Enum.map(fn {el, idx} ->
        %{el: el, idx: idx, prio: priority(el), name: display_name(el)}
      end)
      |> Enum.filter(fn item ->
        item.name != "" or interactive_role?(role_of(item.el))
      end)
      |> Enum.sort_by(fn item -> {item.prio, item.idx} end)
      |> Enum.take(cap)

    {indexed, lines} =
      prioritized
      |> Enum.with_index(1)
      |> Enum.reduce({[], []}, fn {entry, ref}, {acc_idx, acc_lines} ->
        role = short_role(role_of(entry.el))
        cx = cx_of(entry.el)
        cy = cy_of(entry.el)

        item =
          entry.el
          |> Map.put(:ref, ref)
          |> Map.put(:name, entry.name)
          |> Map.put(:short_role, role)
          |> Map.put(:cx, cx)
          |> Map.put(:cy, cy)

        line = "##{ref} #{role} \"#{entry.name}\" @#{round(cx)},#{round(cy)}"
        {[item | acc_idx], [line | acc_lines]}
      end)

    %{text: lines |> Enum.reverse() |> Enum.join("\n"), indexed: Enum.reverse(indexed)}
  end

  def format_elements(_elements, _max_items), do: %{text: "", indexed: []}

  @doc "Canonical AX role for an element (non-empty ax_role, else role)."
  def role_of(elem) do
    case field(elem, :ax_role) do
      r when is_binary(r) and r != "" ->
        r

      _ ->
        case field(elem, :role) do
          r when is_binary(r) and r != "" -> r
          _ -> "control"
        end
    end
  end

  defp cx_of(elem) do
    case field(elem, :cx) do
      n when is_number(n) -> n
      _ -> (field(elem, :x) || 0) + (field(elem, :width) || 0) / 2
    end
  end

  defp cy_of(elem) do
    case field(elem, :cy) do
      n when is_number(n) -> n
      _ -> (field(elem, :y) || 0) + (field(elem, :height) || 0) / 2
    end
  end

  @doc "Priority: overlay 0, app 1, menubar 2, dock 3, other 4."
  def priority(elem) do
    role = short_role(role_of(elem))
    subrole = to_string(field(elem, :subrole) || "")
    source = to_string(field(elem, :source) || "app")

    cond do
      source == "overlay" or role in @overlay_roles or
          Regex.match?(~r/Popover|Sheet|Dialog|Floating/i, subrole) ->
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

  # ── Geometry ────────────────────────────────────────────────────────

  def element_area(elem) do
    w = field(elem, :width)
    h = field(elem, :height)
    w = if is_number(w) and w > 0, do: w, else: 0
    h = if is_number(h) and h > 0, do: h, else: 0
    w * h
  end

  @doc "True when `outer` geometrically encloses `inner` (4 px tolerance / 0.8 overlap)."
  def encloses?(outer, inner, tolerance \\ @enclosing_tolerance) do
    outer_area = element_area(outer)
    inner_area = element_area(inner)

    if outer_area <= 0 or inner_area <= 0 or inner_area >= outer_area do
      false
    else
      ox = field(outer, :x) || 0
      oy = field(outer, :y) || 0
      ow = field(outer, :width) || 0
      oh = field(outer, :height) || 0
      ix = field(inner, :x) || 0
      iy = field(inner, :y) || 0
      iw = field(inner, :width) || 0
      ih = field(inner, :height) || 0
      ix2 = ix + iw
      iy2 = iy + ih

      contained =
        ix >= ox - tolerance and iy >= oy - tolerance and
          ix2 <= ox + ow + tolerance and iy2 <= oy + oh + tolerance

      if contained do
        true
      else
        inter_w = max(0, min(ox + ow, ix2) - max(ox, ix))
        inter_h = max(0, min(oy + oh, iy2) - max(oy, iy))
        overlap_ratio = inter_w * inter_h / inner_area
        cx = cx_of(inner)
        cy = cy_of(inner)

        cx >= ox and cx <= ox + ow and cy >= oy and cy <= oy + oh and
          overlap_ratio >= 0.8
      end
    end
  end

  # ── Scoring ─────────────────────────────────────────────────────────

  def normalize_match(value) do
    value
    |> to_string()
    |> then(fn v ->
      try do
        String.normalize(v, :nfkc)
      rescue
        _ -> v
      end
    end)
    |> String.replace(~r/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u, "")
    |> String.downcase()
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
  end

  def strip_punct(value) do
    value
    |> to_string()
    |> String.replace(~r/[^\p{L}\p{N}]+/u, " ")
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
  end

  def bigram_dice(a, b) do
    la = String.length(a)
    lb = String.length(b)

    if la < 2 or lb < 2 do
      if a == b, do: 1.0, else: 0.0
    else
      ga = String.graphemes(a)
      gb = String.graphemes(b)

      counts =
        ga
        |> Enum.chunk_every(2, 1, :discard)
        |> Enum.reduce(%{}, fn [x, y], acc ->
          bg = x <> y
          Map.update(acc, bg, 1, &(&1 + 1))
        end)

      {overlap, _counts} =
        gb
        |> Enum.chunk_every(2, 1, :discard)
        |> Enum.reduce({0, counts}, fn [x, y], {ov, acc} ->
          bg = x <> y

          case Map.get(acc, bg, 0) do
            c when c > 0 -> {ov + 1, Map.put(acc, bg, c - 1)}
            _ -> {ov, acc}
          end
        end)

      2 * overlap / (la - 1 + (lb - 1))
    end
  end

  @doc """
  Score `candidate_raw` against a normalized query (ported verbatim from Sky's
  `scoreAxTextMatch`).
  """
  def score_text_match(query_norm, query_plain, candidate_raw) do
    cand_norm = normalize_match(candidate_raw)

    cond do
      cand_norm == "" ->
        0.0

      cand_norm == query_norm ->
        1.0

      true ->
        cand_plain = strip_punct(cand_norm)

        cond do
          cand_plain == "" ->
            0.0

          query_plain != "" and cand_plain == query_plain ->
            0.97

          true ->
            case prefix_score(query_norm, query_plain, cand_norm, cand_plain) do
              nil -> contains_score(query_plain, cand_plain)
              score -> score
            end
        end
    end
  end

  defp starts_with_plain(cand_norm, query_norm, cand_plain, query_plain) do
    String.starts_with?(cand_norm, query_norm) or
      (query_plain != "" and String.starts_with?(cand_plain, query_plain))
  end

  defp prefix_score(query_norm, query_plain, cand_norm, cand_plain) do
    if starts_with_plain(cand_norm, query_norm, cand_plain, query_plain) do
      ratio = min(1.0, String.length(query_plain) / max(1, String.length(cand_plain)))
      next_char = if query_plain != "", do: String.at(cand_plain, String.length(query_plain))

      if is_nil(next_char) or next_char == " " do
        0.88 + 0.08 * ratio
      else
        if not String.contains?(cand_plain, " ") or ratio >= 0.65 do
          0.8 + 0.08 * ratio
        else
          nil
        end
      end
    else
      nil
    end
  end

  defp contains_score(query_plain, cand_plain) do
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

  @doc "Best text score across the element's candidate fields."
  def score_element(query, elem) do
    query_norm = normalize_match(query)
    query_plain = strip_punct(query_norm)

    if query_norm == "" do
      0.0
    else
      elem
      |> candidate_fields()
      |> Enum.reduce(0.0, fn cand, best ->
        max(best, score_text_match(query_norm, query_plain, cand))
      end)
    end
  end

  defp candidate_fields(elem) do
    name = display_name(elem)
    role = short_role(role_of(elem))

    [
      field(elem, :title),
      field(elem, :description),
      field(elem, :value),
      field(elem, :name),
      if(name != "", do: "#{role} #{name}", else: nil)
    ]
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
  end

  # ── Grounding ───────────────────────────────────────────────────────

  @doc """
  Resolve a label (or explicit `#N` ref) against AX elements.

  Options:
    * `:max_items` (default 150)
    * `:semantic` (default true) — fall back to `Grounding.Semantic`
    * `:min_score` / `:min_margin` — forwarded to the semantic pass

  Returns `%{element, ref, name, score}` or `nil`.
  """
  def ground_label(label, elements, opts \\ []) when is_list(elements) do
    trimmed = String.trim(to_string(label || ""))

    if trimmed == "" do
      nil
    else
      %{indexed: list} = format_elements(elements, Keyword.get(opts, :max_items, 150))
      do_ground_label(trimmed, list, opts)
    end
  end

  @doc "Ground against an already-formatted/indexed list (used by Semantic)."
  def ground_indexed(label, list, opts \\ []) do
    trimmed = String.trim(to_string(label || ""))
    if trimmed == "", do: nil, else: do_ground_label(trimmed, list, opts)
  end

  defp do_ground_label(trimmed, list, opts) do
    case Regex.run(~r/^#(\d+)$/, trimmed) do
      [_, num] ->
        ref_num = String.to_integer(num)

        case Enum.find(list, &(&1[:ref] == ref_num)) do
          nil -> nil
          found -> %{element: found, ref: found.ref, name: found.name, score: 1.0}
        end

      _ ->
        text_ground(trimmed, list, opts)
    end
  end

  defp text_ground(trimmed, list, opts) do
    query_norm = normalize_match(trimmed)
    query_plain = strip_punct(query_norm)

    if query_norm == "" do
      nil
    else
      matched =
        list
        |> Enum.map(fn item ->
          role = role_of(item)
          leaf = interactive_leaf_role?(role)
          interactive = leaf or interactive_role?(role)

          best_field_score =
            item
            |> candidate_fields()
            |> Enum.reduce(0.0, fn cand, best ->
              max(best, score_text_match(query_norm, query_plain, cand))
            end)

          threshold =
            if interactive, do: @interactive_threshold, else: @non_interactive_threshold

          if best_field_score < threshold do
            nil
          else
            overlay = priority(item) == 0

            rank_score =
              best_field_score + if(leaf, do: 0.05, else: if(interactive, do: 0.03, else: 0.0)) +
                if overlay, do: 0.02, else: 0.0

            %{
              item: item,
              text_score: best_field_score,
              interactive: interactive,
              leaf: leaf,
              overlay: overlay,
              area: element_area(item),
              rank_score: rank_score
            }
          end
        end)
        |> Enum.reject(&is_nil/1)

      case matched do
        [] ->
          semantic_fallback(trimmed, list, opts)

        matched ->
          active = suppress_enclosing(matched)
          pool = if active != [], do: active, else: matched
          best = pick_best(pool)
          score = min(1.0, best.text_score + bonus(best))

          %{
            element: best.item,
            ref: best.item[:ref],
            name: best.item.name,
            score: round3(score)
          }
      end
    end
  end

  defp semantic_fallback(trimmed, list, opts) do
    if Keyword.get(opts, :semantic, true) do
      Semantic.ground_indexed(trimmed, list, opts)
    else
      nil
    end
  end

  defp suppress_enclosing(matched) do
    matched
    |> Enum.with_index()
    |> Enum.filter(fn {outer, i} ->
      not Enum.any?(Enum.with_index(matched), fn {inner, j} ->
        i != j and encloses?(outer.item, inner.item) and
          ((inner.leaf and
              inner.text_score >=
                outer.text_score - if(outer.leaf, do: 0.12, else: 0.18)) or
             (not outer.leaf and not inner.leaf and inner.text_score >= outer.text_score - 0.04))
      end)
    end)
    |> Enum.map(&elem(&1, 0))
  end

  defp pick_best([first | rest]) do
    Enum.reduce(rest, first, fn cand, best ->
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

        depth_of(cand.item) > depth_of(best.item) ->
          cand

        true ->
          best
      end
    end)
  end

  defp depth_of(item), do: field(item, :depth) || 0

  defp bonus(best) do
    if(best.interactive, do: 0.03, else: 0.0) + if best.overlay, do: 0.02, else: 0.0
  end

  defp round3(v), do: Float.round(v * 1.0, 3)

  @doc """
  Sensitive-action guard for auto re-ground: never retry a failed/stale click
  target when the label mentions payment, deletion, sending, publishing,
  sharing, or session-ending actions.
  """
  def sensitive_auto_reground?(text) when is_binary(text) do
    Regex.match?(
      ~r/(?:[$€£¥₹₩₽]\s*\d|\d[\d.,]*\s*[$€£¥₹₩₽])|\b(?:pay|payment|purchase|buy|subscribe|transfer|check\s*out|place\s+(?:your\s+)?order|order\s+now|confirm\s+order|book\s+now|donate|delete|remove|erase|empty\s+trash|destroy|discard|permanently|uninstall|wipe|format|clear\s+(?:all|history|data)|send|submit|forward|reply|deliver|publish|release|deploy|post|push|merge|invite|share|grant|revoke|permissions?|sign\s*out|log\s*out|quit|shut\s*down|restart|reboot|deactivate|close\s+account|pagar|comprar|eliminar|borrar|enviar|publicar|compartir|supprimer|envoyer|partager|l[oö]schen|senden|teilen|删除|发送|支付|削除|送信|삭제|보내기|удалить|отправить)/iu,
      text
    )
  end

  def sensitive_auto_reground?(_), do: false
end
