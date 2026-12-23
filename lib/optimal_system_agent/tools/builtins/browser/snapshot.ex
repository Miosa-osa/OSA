defmodule OptimalSystemAgent.Tools.Builtins.Browser.Snapshot do
  @moduledoc """
  DOM → compact accessibility-style snapshot with stable element refs.

  Ported in spirit from browser-use 1.0 (`bu.state()`) and Playwright MCP's
  `browser_snapshot`/`browser_find`:

    * interactive controls get sequential refs `e0`, `e1`, ... (stable while
      the DOM order is stable)
    * lines are compact: `[e3] button "Sign in"`, `[e4] textbox "Email" = you@x`
    * headings are printed as `## Heading`
    * `max_chars` keeps the top 80% and last 20% of lines (the last line is
      usually the dialog's Submit/Done)
    * `depth` drops elements deeper than the limit
    * `boxes: true` includes `box=x,y,w,h` when geometry is available

  Pure functions only — no I/O, no browser. The HTTP fallback and the
  Playwright sidecar both feed this module.
  """

  @void_tags ~w(area base br col embed hr img input link meta param source track wbr)
  @skip_content_tags ~w(script style noscript template svg)
  @heading_tags %{"h1" => 1, "h2" => 2, "h3" => 3, "h4" => 4, "h5" => 5, "h6" => 6}

  @interactive_roles ~w(
    link button textbox searchbox combobox checkbox radio switch toggle
    slider spinbutton menuitem menuitemcheckbox menuitemradio tab option
    treeitem gridcell file
  )

  @default_max_depth 50
  @default_max_chars 3000
  @name_limit 150
  @value_limit 100
  @max_options 5

  @type element :: %{
          ref: String.t(),
          role: String.t(),
          name: String.t(),
          value: String.t() | nil,
          tag: String.t(),
          attrs: map(),
          depth: non_neg_integer(),
          states: [String.t()],
          options: [String.t()],
          box: map() | nil
        }

  @type t :: %{
          title: String.t(),
          url: String.t() | nil,
          items: [map()],
          elements: [element()],
          refs: %{String.t() => element()},
          text: String.t()
        }

  @doc """
  Parse HTML into a compact snapshot map.

  Options:
    * `:url` — URL for the `[state]` header
    * `:depth` / `:max_depth` — maximum DOM depth to include (default 50)
  """
  @spec parse(String.t(), keyword()) :: t()
  def parse(html, opts \\ []) when is_binary(html) do
    max_depth = opts |> Keyword.get(:depth, Keyword.get(opts, :max_depth, @default_max_depth))

    tokens = tokenize(html)
    {items, elements, text} = walk(tokens, max_depth)

    refs = Map.new(elements, fn el -> {el.ref, el} end)

    %{
      title: extract_title(html),
      url: Keyword.get(opts, :url),
      items: items,
      elements: elements,
      refs: refs,
      text: text
    }
  end

  @doc """
  Format a parsed snapshot as browser-use style text.

  Options:
    * `:max_chars` — cap output (default 3000); keeps top 80% + tail 20%
    * `:boxes` — include `box=x,y,w,h` when the element carries geometry
    * `:previous_refs` — MapSet of refs seen last time; new refs are marked `*`
    * `:header` — include the `[state] title | url` header (default true)
  """
  @spec format(t(), keyword()) :: String.t()
  def format(%{items: items} = snapshot, opts \\ []) do
    lines =
      if Keyword.get(opts, :header, true) do
        [header_line(snapshot) | Enum.map(items, &format_item(&1, opts))]
      else
        Enum.map(items, &format_item(&1, opts))
      end

    cap_lines(lines, Keyword.get(opts, :max_chars, @default_max_chars))
  end

  @doc "Parse and format in one call."
  @spec state(String.t(), keyword()) :: {String.t(), t()}
  def state(html, opts \\ []) when is_binary(html) do
    snapshot = parse(html, opts)
    {format(snapshot, opts), snapshot}
  end

  @doc """
  Find elements whose name/value matches `query` (case-insensitive).

  Returns up to `limit` `{score, element}` pairs, best first. Optional
  `:role` filters by role.
  """
  @spec find(t(), String.t(), keyword()) :: [{float(), element()}]
  def find(%{elements: elements}, query, opts \\ []) do
    role_filter = Keyword.get(opts, :role)
    limit = Keyword.get(opts, :limit, 10)
    q = String.downcase(String.trim(to_string(query || "")))

    if q == "" do
      []
    else
      elements
      |> Enum.filter(fn el ->
        is_nil(role_filter) or role_filter == "" or
          String.downcase(to_string(el.role)) == String.downcase(to_string(role_filter))
      end)
      |> Enum.map(fn el -> {score(el, q), el} end)
      |> Enum.filter(fn {score, _} -> score > 0.0 end)
      |> Enum.sort_by(fn {score, el} -> {-score, el.depth, el.ref} end)
      |> Enum.take(limit)
    end
  end

  @doc "Format find results as a compact text block."
  @spec format_find(t(), String.t(), keyword()) :: String.t()
  def format_find(snapshot, query, opts \\ []) do
    matches = find(snapshot, query, opts)

    case matches do
      [] ->
        "No elements match #{inspect(query)}."

      _ ->
        lines = Enum.map(matches, fn {_score, el} -> format_element(el, opts) end)

        cap_lines(
          ["Matches for #{inspect(query)} (#{length(matches)}):" | lines],
          max_chars(opts)
        )
    end
  end

  @doc "Format one element line, e.g. `[e3] button \"Sign in\"`."
  @spec format_element(element(), keyword()) :: String.t()
  def format_element(element, opts \\ []) do
    marker =
      case Keyword.get(opts, :previous_refs) do
        %MapSet{} = prev -> if MapSet.member?(prev, element.ref), do: "", else: "*"
        _ -> ""
      end

    value = if present?(element.value), do: " = #{element.value}", else: ""
    states = if element.states == [], do: "", else: " " <> Enum.join(element.states, ",")

    options =
      case element.options do
        [] -> ""
        opts_list -> " options: " <> summarize_options(opts_list)
      end

    box = format_box(element.box, Keyword.get(opts, :boxes, false))

    "#{marker}[#{element.ref}] #{element.role} \"#{element.name}\"#{value}#{states}#{options}#{box}"
  end

  # ── Tokenizer ────────────────────────────────────────────────────────

  defp tokenize(html) do
    # Drop comments and doctype declarations before tokenizing.
    html
    |> String.replace(~r/<!--[\s\S]*?-->/u, "")
    |> String.replace(~r/<![^>]*>/u, "")
    |> then(&Regex.scan(~r/<[^>]+>|[^<]+/su, &1))
    |> Enum.map(fn [token] -> token end)
    |> Enum.map(&token/1)
    |> Enum.reject(&(&1 == nil))
  end

  defp token("</" <> rest) do
    tag =
      rest
      |> String.trim_leading("/")
      |> String.split(~r/[\s>]/, parts: 2)
      |> hd()
      |> String.downcase()

    if tag == "", do: nil, else: {:close, tag}
  end

  defp token("<" <> rest) do
    if String.starts_with?(rest, "!") or String.starts_with?(rest, "?") do
      nil
    else
      self_closing = String.ends_with?(String.trim_trailing(rest), "/")
      body = String.trim_trailing(rest, ">") |> String.trim_trailing("/") |> String.trim()

      {tag, attr_str} =
        case Regex.run(~r/^([A-Za-z][A-Za-z0-9:-]*)(.*)$/su, body) do
          [_, t, rest_attrs] -> {String.downcase(t), rest_attrs}
          _ -> {nil, ""}
        end

      if is_nil(tag) do
        nil
      else
        {:open, tag, parse_attrs(attr_str), self_closing}
      end
    end
  end

  defp token(text), do: {:text, decode_entities(text)}

  defp parse_attrs(str) do
    Regex.scan(
      ~r/([A-Za-z_:][A-Za-z0-9_.:-]*)(?:\s*=\s*("[^"]*"|'[^']*'|[^\s"'>]+))?/u,
      str
    )
    |> Enum.reduce(%{}, fn
      [_all, name], acc ->
        Map.put(acc, String.downcase(name), true)

      [_all, name, raw], acc ->
        value = raw |> String.trim() |> strip_quotes() |> decode_entities()
        Map.put(acc, String.downcase(name), value)
    end)
  end

  defp strip_quotes("\"" <> rest), do: String.trim_trailing(rest, "\"")
  defp strip_quotes("'" <> rest), do: String.trim_trailing(rest, "'")
  defp strip_quotes(v), do: v

  defp decode_entities(text) do
    text
    |> String.replace("&nbsp;", " ")
    |> String.replace("&amp;", "&")
    |> String.replace("&lt;", "<")
    |> String.replace("&gt;", ">")
    |> String.replace("&quot;", "\"")
    |> String.replace("&#39;", "'")
    |> String.replace("&apos;", "'")
  end

  # ── Walker ───────────────────────────────────────────────────────────

  # Stack frames are maps: %{tag, attrs, depth, text: [binary], options: [binary]}
  # `items` keeps headings and elements in document order.
  defp walk(tokens, max_depth) do
    initial = %{stack: [], skip_depth: nil, items: [], elements: [], text: []}
    state = Enum.reduce(tokens, initial, &consume(&1, &2, max_depth))

    # Close any unclosed capture frames so malformed HTML still yields controls.
    state = finish_stack(state, max_depth)

    text =
      state.text
      |> Enum.reverse()
      |> Enum.join(" ")
      |> String.replace(~r/\s+/u, " ")
      |> String.trim()

    {Enum.reverse(state.items), Enum.reverse(state.elements), text}
  end

  defp consume({:close, tag}, %{skip_depth: d} = state, _max_depth)
       when is_integer(d) and tag in @skip_content_tags do
    %{state | skip_depth: nil}
  end

  defp consume(_token, %{skip_depth: d} = state, _max_depth) when is_integer(d) do
    # Inside <script>/<style>: skip content until the matching close tag.
    state
  end

  defp consume({:open, tag, _attrs, _self}, state, _max_depth) when tag in @skip_content_tags do
    %{state | skip_depth: length(state.stack)}
  end

  defp consume({:close, tag}, state, _max_depth) when tag in @skip_content_tags do
    %{state | skip_depth: nil}
  end

  defp consume({:text, text}, state, _max_depth) do
    state =
      case state.stack do
        [%{capture: true} = frame | rest] ->
          %{state | stack: [%{frame | text: [text | frame.text]} | rest]}

        _ ->
          state
      end

    %{state | text: [text | state.text]}
  end

  defp consume({:open, tag, attrs, self_closing}, state, max_depth) do
    depth = length(state.stack)
    void? = self_closing or tag in @void_tags

    cond do
      void? ->
        state = maybe_emit_void(state, tag, attrs, depth, max_depth)
        state

      heading?(tag) ->
        frame = new_frame(tag, attrs, depth, :heading)
        %{state | stack: [frame | state.stack]}

      option?(tag) ->
        frame = new_frame(tag, attrs, depth, :option)
        %{state | stack: [frame | state.stack]}

      interactive?(tag, attrs) ->
        frame = new_frame(tag, attrs, depth, :element)
        %{state | stack: [frame | state.stack]}

      true ->
        frame = new_frame(tag, attrs, depth, :container)
        %{state | stack: [frame | state.stack]}
    end
  end

  defp consume({:close, tag}, state, max_depth) do
    case pop_until(state.stack, tag) do
      {nil, _rest} ->
        state

      {frame, rest} ->
        state = %{state | stack: rest}

        case frame.kind do
          :heading ->
            text = frame_text(frame)

            if text != "",
              do: %{
                state
                | items: [%{type: :heading, level: frame.level, text: text} | state.items]
              },
              else: state

          :option ->
            text = frame_text(frame)
            state = add_select_option(state, text)
            state

          :element ->
            emit_element(state, frame, max_depth)

          :container ->
            state
        end
    end
  end

  defp finish_stack(state, max_depth) do
    Enum.reduce(state.stack, state, fn frame, acc ->
      case frame.kind do
        :element -> emit_element(acc, frame, max_depth)
        _ -> acc
      end
    end)
  end

  defp pop_until([], _tag), do: {nil, []}

  defp pop_until([%{tag: tag} = frame | rest], tag), do: {frame, rest}

  defp pop_until([other | rest], tag) do
    case pop_until(rest, tag) do
      {nil, _} -> {nil, [other | rest]}
      {frame, remaining} -> {frame, [other | remaining]}
    end
  end

  defp new_frame(tag, attrs, depth, kind) do
    %{
      tag: tag,
      attrs: attrs,
      depth: depth,
      kind: kind,
      capture: kind in [:heading, :element, :option],
      text: [],
      level: Map.get(@heading_tags, tag),
      options: []
    }
  end

  defp frame_text(%{text: parts}) do
    parts
    |> Enum.reverse()
    |> Enum.join(" ")
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
  end

  defp maybe_emit_void(state, "input", attrs, depth, max_depth) do
    type = String.downcase(to_string(Map.get(attrs, "type", "text")))

    if type == "hidden" do
      state
    else
      role = input_role(type)

      frame = %{
        tag: "input",
        attrs: attrs,
        depth: depth,
        kind: :element,
        capture: false,
        text: [],
        level: nil,
        options: [],
        role_override: role
      }

      emit_element(state, frame, max_depth)
    end
  end

  defp maybe_emit_void(state, tag, attrs, depth, max_depth) do
    if interactive?(tag, attrs) do
      frame = new_frame(tag, attrs, depth, :element)
      emit_element(state, frame, max_depth)
    else
      state
    end
  end

  defp add_select_option(state, text) do
    if text == "" do
      state
    else
      case Enum.find_index(state.stack, &(&1.tag == "select")) do
        nil ->
          state

        idx ->
          stack =
            List.update_at(state.stack, idx, fn frame ->
              %{frame | options: frame.options ++ [text]}
            end)

          %{state | stack: stack}
      end
    end
  end

  defp emit_element(state, frame, max_depth) do
    cond do
      frame.depth > max_depth ->
        state

      true ->
        role = frame_role(frame)
        name = frame_name(frame, role)

        if role in @interactive_roles and
             (name != "" or role in ~w(checkbox radio button textbox searchbox combobox)) do
          ref = "e#{length(state.elements)}"
          value = frame_value(frame, role)
          states = frame_states(frame)
          options = frame.options
          box = frame_box(frame.attrs)

          element = %{
            ref: ref,
            role: role,
            name: name,
            value: value,
            tag: frame.tag,
            attrs: frame.attrs,
            depth: frame.depth,
            states: states,
            options: options,
            box: box
          }

          %{
            state
            | items: [%{type: :element, element: element} | state.items],
              elements: [element | state.elements]
          }
        else
          state
        end
    end
  end

  # ── Element field derivation ─────────────────────────────────────────

  defp heading?(tag), do: Map.has_key?(@heading_tags, tag)
  defp option?("option"), do: true
  defp option?(_), do: false

  defp interactive?(tag, attrs) do
    cond do
      Map.has_key?(attrs, "role") -> true
      tag in ["a", "button", "textarea", "select"] -> true
      tag == "input" -> true
      true -> false
    end
  end

  defp frame_role(%{role_override: role}) when is_binary(role), do: role

  defp frame_role(%{tag: tag, attrs: attrs}) do
    case attrs |> Map.get("role") |> to_string() |> String.downcase() do
      "" -> tag_role(tag, attrs)
      role -> normalize_role(role)
    end
  end

  defp tag_role("a", _attrs), do: "link"
  defp tag_role("button", _attrs), do: "button"
  defp tag_role("textarea", _attrs), do: "textbox"
  defp tag_role("select", _attrs), do: "combobox"

  defp tag_role("input", attrs) do
    attrs |> Map.get("type", "text") |> to_string() |> String.downcase() |> input_role()
  end

  defp tag_role(tag, _attrs), do: tag

  defp input_role(type) do
    case type do
      t when t in ["submit", "button", "reset", "image"] -> "button"
      "checkbox" -> "checkbox"
      "radio" -> "radio"
      "search" -> "searchbox"
      "file" -> "file"
      "range" -> "slider"
      "number" -> "spinbutton"
      _ -> "textbox"
    end
  end

  defp normalize_role(role) do
    case role do
      "textbox" -> "textbox"
      "searchbox" -> "searchbox"
      "checkbox" -> "checkbox"
      "radio" -> "radio"
      "button" -> "button"
      "link" -> "link"
      "combobox" -> "combobox"
      "listbox" -> "combobox"
      "menuitem" -> "menuitem"
      "tab" -> "tab"
      "switch" -> "switch"
      "slider" -> "slider"
      other -> other
    end
  end

  defp frame_name(%{attrs: attrs, tag: tag} = frame, role) do
    inner = frame_text(frame)
    type = attrs |> Map.get("type", "") |> to_string() |> String.downcase()

    raw =
      cond do
        present?(attrs["aria-label"]) -> attrs["aria-label"]
        tag in ["a", "button"] and inner != "" -> inner
        present?(attrs["placeholder"]) -> attrs["placeholder"]
        present?(attrs["title"]) -> attrs["title"]
        present?(attrs["alt"]) -> attrs["alt"]
        present?(attrs["name"]) -> attrs["name"]
        present?(attrs["id"]) -> attrs["id"]
        type in ["submit", "button", "reset"] and present?(attrs["value"]) -> attrs["value"]
        role in ["checkbox", "radio"] and inner != "" -> inner
        true -> ""
      end

    raw |> String.replace(~r/\s+/u, " ") |> String.trim() |> truncate(@name_limit)
  end

  defp frame_value(frame, role) do
    attrs = frame.attrs
    type = attrs |> Map.get("type", "") |> to_string() |> String.downcase()

    cond do
      role == "combobox" ->
        nil

      frame.tag == "textarea" ->
        nilify(truncate(frame_text(frame), @value_limit))

      frame.tag == "input" and type in ["password", "hidden"] ->
        nil

      frame.tag == "input" and type in ["checkbox", "radio"] ->
        nil

      frame.tag == "input" ->
        nilify(truncate(to_string(attrs["value"] || ""), @value_limit))

      role == "option" ->
        nilify(truncate(frame_text(frame), @value_limit))

      true ->
        nil
    end
  end

  defp frame_states(%{attrs: attrs}) do
    [
      if(truthy_attr?(attrs, "disabled"), do: "disabled"),
      if(truthy_attr?(attrs, "checked"), do: "checked"),
      if(truthy_attr?(attrs, "selected"), do: "selected"),
      if(truthy_attr?(attrs, "readonly"), do: "readonly"),
      if(attrs["aria-expanded"] == "true", do: "expanded")
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp truthy_attr?(attrs, key) do
    case Map.get(attrs, key) do
      nil -> false
      true -> true
      "false" -> false
      "" -> true
      _ -> true
    end
  end

  defp frame_box(attrs) do
    with x when is_binary(x) <- attrs["data-box"] do
      case String.split(x, ",", trim: true) do
        [bx, by, bw, bh] ->
          %{x: int(bx), y: int(by), width: int(bw), height: int(bh)}

        _ ->
          nil
      end
    else
      _ -> nil
    end
  end

  defp int(v) do
    case Integer.parse(to_string(v)) do
      {n, _} -> n
      :error -> 0
    end
  end

  # ── Formatting helpers ───────────────────────────────────────────────

  defp header_line(snapshot) do
    title = if present?(snapshot.title), do: snapshot.title, else: "(no title)"
    url = if present?(snapshot.url), do: " | #{snapshot.url}", else: ""
    "[state] #{title}#{url}"
  end

  defp format_item(%{type: :heading, level: level, text: text}, _opts) do
    String.duplicate("#", level + 1) <> " " <> text
  end

  defp format_item(%{type: :element, element: element}, opts) do
    format_element(element, opts)
  end

  defp format_box(nil, _), do: ""
  defp format_box(_box, false), do: ""

  defp format_box(%{x: x, y: y, width: w, height: h}, true),
    do: " box=#{x},#{y},#{w},#{h}"

  defp format_box(_box, true), do: ""

  defp summarize_options(options) do
    shown = Enum.take(options, @max_options)
    rest = length(options) - length(shown)

    base = Enum.join(shown, " | ")
    if rest > 0, do: base <> " | … #{rest} more", else: base
  end

  defp cap_lines(lines, max_chars) when is_integer(max_chars) and max_chars > 0 do
    text = Enum.join(lines, "\n")

    if byte_size(text) <= max_chars do
      text
    else
      total = length(lines)
      budget = max(max_chars - 40, 0)
      head_budget = div(budget * 8, 10)
      tail_budget = budget - head_budget
      {head, head_used} = take_lines(lines, head_budget, [], 0)
      {tail_rev, _} = take_lines(Enum.reverse(lines), tail_budget, [], 0)
      tail = Enum.reverse(tail_rev)
      kept = length(head) + length(tail)

      if kept >= total or kept == 0 do
        # Nothing fits cleanly; hard-slice the first line(s).
        text |> String.slice(0, max_chars) |> Kernel.<>("…")
      else
        omitted = total - kept

        Enum.join(
          head ++ ["… (#{omitted} lines omitted; head #{head_used} chars kept) …"] ++ tail,
          "\n"
        )
      end
    end
  end

  defp cap_lines(lines, _), do: Enum.join(lines, "\n")

  defp take_lines([], _budget, acc, used), do: {Enum.reverse(acc), used}

  defp take_lines([line | rest], budget, acc, used) do
    size = byte_size(line) + 1

    if used + size > budget do
      {Enum.reverse(acc), used}
    else
      take_lines(rest, budget, [line | acc], used + size)
    end
  end

  defp max_chars(opts), do: Keyword.get(opts, :max_chars, @default_max_chars)

  # ── Find scoring ─────────────────────────────────────────────────────

  defp score(element, q) do
    name = String.downcase(to_string(element.name || ""))
    value = String.downcase(to_string(element.value || ""))
    qlen = max(String.length(q), 1)

    cond do
      name == q ->
        1.0

      value == q and value != "" ->
        0.98

      name != "" and String.starts_with?(name, q) ->
        0.88 + 0.08 * (String.length(q) / max(String.length(name), 1))

      name != "" and String.contains?(name, q) ->
        0.76 + 0.08 * (qlen / max(String.length(name), 1))

      value != "" and String.contains?(value, q) ->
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

  # ── Misc ─────────────────────────────────────────────────────────────

  defp extract_title(html) do
    case Regex.run(~r/<title[^>]*>(.*?)<\/title>/is, html) do
      [_, title] -> title |> decode_entities() |> String.replace(~r/\s+/u, " ") |> String.trim()
      _ -> "(no title)"
    end
  end

  defp present?(v) when is_binary(v), do: String.trim(v) != ""
  defp present?(_), do: false

  defp nilify(""), do: nil
  defp nilify(v), do: v

  defp truncate(value, max) when is_binary(value), do: String.slice(value, 0, max)
  defp truncate(value, _max), do: to_string(value || "")
end
