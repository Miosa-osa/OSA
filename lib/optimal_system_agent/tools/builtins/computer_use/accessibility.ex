defmodule OptimalSystemAgent.Tools.Builtins.ComputerUse.Accessibility do
  @moduledoc """
  Accessibility tree parsing, ref assignment, formatting, and diffing.

  Implements ExeVRM-inspired token efficiency:
  - STP (Spatial Token Pruning): only interactive elements get refs
  - TTP (Temporal Token Pruning): diff_trees sends only changes
  """

  @interactive_roles ~w(
    button link textfield textarea checkbox radio menuitem
    menubaritem tab slider combobox popupbutton switch toggle searchfield
    incrementor decrementor disclosure
  )
  @interactive_actions ~w(AXPress AXConfirm AXIncrement AXDecrement AXShowMenu)

  # ── Parse ───────────────────────────────────────────────────────────

  @doc "Normalize raw accessibility data (string or atom keys) into consistent element maps."
  def parse_tree(raw_elements) when is_list(raw_elements) do
    Enum.map(raw_elements, &normalize_element/1)
  end

  defp normalize_element(elem) when is_map(elem) do
    x = get_field(elem, :x, 0)
    y = get_field(elem, :y, 0)
    width = get_field(elem, :width, 0)
    height = get_field(elem, :height, 0)
    cx = get_field(elem, :cx, nil)
    cy = get_field(elem, :cy, nil)

    %{
      role: get_field(elem, :role, "unknown"),
      ax_role: get_field(elem, :ax_role, ""),
      subrole: get_field(elem, :subrole, ""),
      title: get_field(elem, :title, ""),
      description: get_field(elem, :description, ""),
      name: get_field(elem, :name, ""),
      value: get_field(elem, :value, ""),
      x: x,
      y: y,
      width: width,
      height: height,
      cx: if(is_number(cx), do: cx, else: x + width / 2),
      cy: if(is_number(cy), do: cy, else: y + height / 2),
      source: get_field(elem, :source, "app"),
      depth: get_field(elem, :depth, 0),
      pid: get_field(elem, :pid, nil),
      path: get_field(elem, :path, []),
      identifier: get_field(elem, :identifier, ""),
      actions: get_field(elem, :actions, []),
      enabled: get_field(elem, :enabled, nil),
      focused: get_field(elem, :focused, nil),
      selected: get_field(elem, :selected, nil)
    }
  end

  defp get_field(map, key, default) do
    Map.get(map, key) || Map.get(map, to_string(key)) || default
  end

  # ── Assign Refs ─────────────────────────────────────────────────────

  @doc """
  Assign sequential refs (e0, e1, ...) to interactive elements.
  Returns {formatted_text, ref_map} where ref_map is %{"e0" => %{x, y, width, height, role, name}, ...}.

  Options:
    * `:interactive_only` — omit non-interactive elements from the text
      (refs are still assigned to every interactive element)
    * `:max_chars` — cap the rendered text at roughly this many characters,
      keeping whole lines and reporting how many were dropped
  """
  def assign_refs(parsed_elements, opts \\ []) do
    interactive_only = Keyword.get(opts, :interactive_only, false)
    max_chars = Keyword.get(opts, :max_chars)

    {lines, refs, _counter} =
      Enum.reduce(parsed_elements, {[], %{}, 0}, fn elem, {lines, refs, counter} ->
        cond do
          interactive?(elem) ->
            ref = "e#{counter}"
            line = format_element(ref, elem)

            # Keep the native locator metadata behind the short ref.  Models see
            # `e12`; adapters receive enough identity to re-resolve the element
            # and reject a stale path instead of clicking whatever moved there.
            ref_data = elem

            {[line | lines], Map.put(refs, ref, ref_data), counter + 1}

          interactive_only ->
            {lines, refs, counter}

          true ->
            line = format_element(nil, elem)
            {[line | lines], refs, counter}
        end
      end)

    text =
      lines
      |> Enum.reverse()
      |> Enum.join("\n")
      |> truncate_lines(max_chars)

    {text, refs}
  end

  defp truncate_lines(text, nil), do: text

  defp truncate_lines(text, max_chars) when is_integer(max_chars) and max_chars > 0 do
    if byte_size(text) <= max_chars do
      text
    else
      kept =
        text
        |> String.split("\n")
        |> Enum.reduce_while({[], 0}, fn line, {acc, size} ->
          next = size + byte_size(line) + 1

          if next > max_chars do
            {:halt, {acc, size}}
          else
            {:cont, {[line | acc], next}}
          end
        end)
        |> elem(0)
        |> Enum.reverse()

      dropped = length(String.split(text, "\n")) - length(kept)
      Enum.join(kept, "\n") <> "\n... (#{dropped} more lines truncated)"
    end
  end

  @doc "Short stable hash of a formatted tree, for change detection."
  def tree_hash(text) when is_binary(text) do
    :crypto.hash(:sha256, text) |> Base.encode16(case: :lower) |> binary_part(0, 12)
  end

  @doc """
  Find elements whose name/value matches `query` (case-insensitive).
  Returns up to `limit` elements as `[{score, element}]`, best first.

  Scoring: exact name (1.0) > exact value (0.98) > name prefix (0.88..0.96)
  > name contains (0.76..0.84) > value contains (0.70) > token overlap.
  Ties prefer interactive elements, then smaller area, then top-left.
  """
  def find_elements(parsed_elements, query, opts \\ []) do
    role_filter = Keyword.get(opts, :role)
    limit = Keyword.get(opts, :limit, 5)
    q = String.downcase(String.trim(to_string(query || "")))

    if q == "" do
      []
    else
      parsed_elements
      |> Enum.filter(fn elem ->
        is_nil(role_filter) or role_filter == "" or
          String.downcase(to_string(elem.role)) == String.downcase(to_string(role_filter))
      end)
      |> Enum.map(fn elem -> {score_element(elem, q), elem} end)
      |> Enum.filter(fn {score, _} -> score > 0.0 end)
      |> Enum.sort_by(fn {score, elem} ->
        {-score, if(interactive?(elem), do: 0, else: 1), elem_area(elem), elem.y, elem.x}
      end)
      |> Enum.take(limit)
    end
  end

  defp score_element(elem, q) do
    name = String.downcase(to_string(elem.name || ""))
    value = String.downcase(to_string(elem.value || ""))
    qlen = max(String.length(q), 1)

    cond do
      name == q ->
        1.0

      value == q ->
        0.98

      String.starts_with?(name, q) ->
        0.88 + 0.08 * (String.length(q) / max(String.length(name), 1))

      String.contains?(name, q) ->
        0.76 + 0.08 * (qlen / max(String.length(name), 1))

      String.contains?(value, q) ->
        0.70

      true ->
        token_overlap(name, q)
    end
  end

  defp token_overlap(name, q) do
    name_tokens = MapSet.new(String.split(name, ~r/[^a-z0-9]+/u, trim: true))
    query_tokens = MapSet.new(String.split(q, ~r/[^a-z0-9]+/u, trim: true))
    qsize = MapSet.size(query_tokens)

    if qsize == 0 do
      0.0
    else
      0.8 * MapSet.size(MapSet.intersection(name_tokens, query_tokens)) / qsize
    end
  end

  defp elem_area(elem) do
    w = if is_number(elem.width), do: elem.width, else: 0
    h = if is_number(elem.height), do: elem.height, else: 0
    w * h
  end

  defp interactive?(elem) do
    elem.role in @interactive_roles or Enum.any?(elem.actions, &(&1 in @interactive_actions))
  end

  defp format_element(ref, elem) do
    prefix = if ref, do: "[#{ref}]", else: "  "
    value = if elem.value in [nil, ""], do: "", else: " value=\"#{truncate(elem.value, 80)}\""

    state =
      [
        if(elem.enabled == false, do: "disabled"),
        if(elem.focused == true, do: "focused"),
        if(elem.selected == true, do: "selected")
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(",")

    state = if state == "", do: "", else: " #{state}"

    "#{prefix} #{elem.role} \"#{truncate(elem.name, 120)}\"#{value}#{state} (#{elem.x},#{elem.y}) size=#{elem.width}x#{elem.height}"
  end

  defp truncate(value, max) when is_binary(value), do: String.slice(value, 0, max)
  defp truncate(value, _max), do: to_string(value || "")

  # ── Diff Trees (Temporal Token Pruning) ─────────────────────────────

  @doc """
  Compare two ref maps and produce a compact diff string.
  Only changes are included — unchanged elements are omitted.

  Format:
    + [e5] button "New" (300,200)       # appeared
    - [e2] link "Old" (100,50)          # disappeared
    ~ [e1] textfield "Email" moved (200,150) → (200,180)  # changed
  """
  def diff_trees(old_refs, new_refs) when is_map(old_refs) and is_map(new_refs) do
    all_keys =
      MapSet.union(
        MapSet.new(Map.keys(old_refs)),
        MapSet.new(Map.keys(new_refs))
      )

    all_keys
    |> Enum.sort()
    |> Enum.flat_map(fn ref ->
      old = Map.get(old_refs, ref)
      new = Map.get(new_refs, ref)

      cond do
        old == nil and new != nil ->
          ["+ [#{ref}] #{new.role} \"#{new.name}\" (#{new.x},#{new.y})"]

        old != nil and new == nil ->
          ["- [#{ref}] #{old.role} \"#{old.name}\" (#{old.x},#{old.y})"]

        old.x != new.x or old.y != new.y ->
          [
            "~ [#{ref}] #{new.role} \"#{new.name}\" moved (#{old.x},#{old.y}) → (#{new.x},#{new.y})"
          ]

        old.role != new.role or old.name != new.name ->
          [
            "~ [#{ref}] #{old.role} \"#{old.name}\" → #{new.role} \"#{new.name}\" (#{new.x},#{new.y})"
          ]

        true ->
          # unchanged
          []
      end
    end)
    |> Enum.join("\n")
  end
end
