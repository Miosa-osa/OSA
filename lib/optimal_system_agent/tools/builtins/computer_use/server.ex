defmodule OptimalSystemAgent.Tools.Builtins.ComputerUse.Server do
  @moduledoc """
  GenServer managing a computer use session.

  Handles platform adapter dispatch, element ref resolution,
  accessibility tree caching, and idle shutdown.
  """

  use GenServer
  require Logger

  # 10 minutes
  @default_idle_timeout_ms 10 * 60 * 1_000
  # 5 seconds
  @tree_ttl_ms 5_000

  defstruct [
    :adapter,
    :platform,
    :session_id,
    :idle_timer,
    :idle_timeout_ms,
    element_refs: %{},
    last_tree: nil,
    tree_fetched_at: 0,
    step_counter: 0,
    tree_scope: nil,
    # Model-space (returned screenshot) pixels -> OS logical points. Set by the
    # screenshot action after normalization; 1.0 when no screenshot was taken
    # or the adapter has no display metadata.
    coord_scale: %{x: 1.0, y: 1.0},
    coord_origin: %{x: 0.0, y: 0.0},
    # Guard rails: recent {action, args_hash, result_hash} tuples for doom-loop
    # detection, and a flag set when a mutating action ended with an uncertain
    # error (timeout/unavailable) that forces an observation before the next
    # mutation.
    action_history: [],
    needs_observe: false,
    # Frame lease id of the last screenshot (retained in ComputerUse.Frame ETS
    # for 30 s; used by zoom and click-miss self-heal).
    last_frame_id: nil,
    # Last missed-click area {x, y, count} in frame-normalized coordinates.
    last_miss: nil,
    # Latest OS context (for checkout / permission-dialog policy decisions).
    last_window_title: nil,
    last_app: nil,
    last_url: nil,
    ground_counter: 0
  ]

  @read_only_actions ~w(screenshot get_tree snapshot list_apps list_windows
                        list_surfaces list_tabs cursor cursor_position
                        clipboard_get wait wait_for settle find zoom)

  @doom_reflect_at 2
  @doom_halt_at 4

  # ── Public API ──────────────────────────────────────────────────────

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @doc "Start a session server without linking it to the short-lived tool execution task."
  def start(opts) do
    GenServer.start(__MODULE__, opts)
  end

  # Must exceed the adapter's own worst-case deadline (BoundedCmd's 120 s
  # default) and the maximum `wait` (30 s). At 30 s a slow screenshot/AX walk
  # timed out the call while the subprocess kept running — and the handler then
  # retried, re-executing side effects.
  @call_timeout_ms 130_000

  @doc "Execute an action through the server. Returns :ok | {:ok, result} | {:error, reason}."
  def execute(pid, action, params) do
    GenServer.call(pid, {:execute, action, params}, @call_timeout_ms)
  end

  # ── GenServer Callbacks ─────────────────────────────────────────────

  @impl true
  def init(opts) do
    adapter = Keyword.fetch!(opts, :adapter)
    platform = Keyword.fetch!(opts, :platform)
    session_id = Keyword.get(opts, :session_id, "unknown")
    idle_timeout_ms = Keyword.get(opts, :idle_timeout_ms, @default_idle_timeout_ms)

    timer = schedule_idle_timeout(idle_timeout_ms)

    state = %__MODULE__{
      adapter: adapter,
      platform: platform,
      session_id: session_id,
      idle_timer: timer,
      idle_timeout_ms: idle_timeout_ms
    }

    Logger.debug(
      "[CU.Server] Started for session #{session_id} (#{platform}/#{inspect(adapter)})"
    )

    {:ok, state}
  end

  @impl true
  def handle_call({:execute, action, params}, _from, state) do
    state = reset_idle_timer(state)
    action = to_string(action)

    if mutating?(action) and state.needs_observe do
      {:reply,
       {:error,
        "UNCERTAIN_ACTION_REQUIRES_OBSERVE: the previous mutating action ended with an " <>
          "uncertain error (timeout/unavailable). Call screenshot, get_tree, or find to " <>
          "observe the screen before acting again."}, state}
    else
      case resolve_target_if_label(action, params, state) do
        {:ok, params, state} ->
          {os_before, state} = maybe_os_state(state, mutating?(action))

          case policy_gate(action, params, state) do
            :ok ->
              t0 = System.monotonic_time(:millisecond)
              {result, state} = dispatch(action, params, state)
              trace_action(action, System.monotonic_time(:millisecond) - t0, result)
              {result, state} = verify_and_self_heal(action, params, result, os_before, state)
              {result, state} = post_action_guards(action, params, result, state)
              {:reply, result, state}

            {:error, reason} ->
              {:reply, {:error, reason}, state}
          end

        {:error, reason} ->
          {:reply, {:error, reason}, state}
      end
    end
  end

  @impl true
  def handle_info(:idle_timeout, state) do
    Logger.info("[CU.Server] Idle shutdown for session #{state.session_id}")
    {:stop, :normal, state}
  end

  @impl true
  def terminate(_reason, state) do
    # Fix (P1): delete our own ETS registry row on shutdown so a stale dead-pid
    # entry never lingers to be handed to a caller. Guard against a newer server
    # having already claimed the same session id.
    try do
      table = OptimalSystemAgent.Tools.Builtins.ComputerUse.Constants.server_table()

      case :ets.lookup(table, state.session_id) do
        [{_id, pid}] when pid == self() -> :ets.delete(table, state.session_id)
        _ -> :ok
      end
    rescue
      _ -> :ok
    catch
      _, _ -> :ok
    end

    :ok
  end

  # ── Dispatch ────────────────────────────────────────────────────────

  defp dispatch("screenshot", params, state) do
    alias OptimalSystemAgent.Tools.Builtins.ComputerUse.{Frame, Grounding}

    case capture_screenshot(params, state) do
      {:ok, cap, state} ->
        {ax_text, state} = capture_ax_table(state)
        ax_suffix = Frame.format_ax_table(ax_text)

        frame =
          Frame.put(%{
            session_id: state.session_id,
            path: cap.path,
            media_type: cap.media_type,
            image_width: cap.width,
            image_height: cap.height,
            logical_x: cap.logical_x,
            logical_y: cap.logical_y,
            logical_width: cap.logical_width,
            logical_height: cap.logical_height,
            scale: cap.scale,
            coord_scale_x: cap.coord_scale_x,
            coord_scale_y: cap.coord_scale_y,
            stamp: cap.stamp,
            tone: cap.tone,
            tone_width: cap.tone_width,
            tone_height: cap.tone_height,
            ax_table: ax_text,
            window_title: state.last_window_title
          })

        state = %{
          state
          | coord_scale: %{x: cap.coord_scale_x, y: cap.coord_scale_y},
            coord_origin: %{x: cap.logical_x || 0.0, y: cap.logical_y || 0.0},
            last_frame_id: frame.id
        }

        state = bump_step(state)

        case File.read(cap.path) do
          {:ok, data} ->
            b64 = Base.encode64(data)
            caption = Frame.header(frame) <> ax_suffix

            {{:ok,
              {:image,
               %{
                 media_type: cap.media_type,
                 data: b64,
                 path: cap.path,
                 caption: caption,
                 frame_id: frame.id,
                 coordinate_space: "full",
                 width: cap.width,
                 height: cap.height,
                 logical_width: cap.logical_width,
                 logical_height: cap.logical_height
               }}}, state}

          {:error, _} ->
            {{:ok, "Screenshot saved to #{cap.path} but could not read file"}, state}
        end

      {:error, _} = err ->
        {err, state}
    end
  end

  defp dispatch("click", %{"target" => ref}, state) when is_binary(ref) and ref != "" do
    click_resolved_ref(ref, state)
  end

  defp dispatch("click", %{"x" => x, "y" => y}, state) do
    {x, y} = scale_point(x, y, state)
    result = state.adapter.click(x, y)
    {format_result(result, "Click at (#{x}, #{y})"), bump_step(state)}
  end

  defp dispatch("double_click", %{"x" => x, "y" => y}, state) do
    {x, y} = scale_point(x, y, state)
    result = state.adapter.double_click(x, y)
    {format_result(result, "Double click at (#{x}, #{y})"), bump_step(state)}
  end

  defp dispatch("type", %{"text" => text}, state) do
    result = state.adapter.type_text(text)
    {format_result(result, "Typed #{byte_size(text)} bytes"), bump_step(state)}
  end

  defp dispatch("key", %{"text" => combo}, state) do
    result = state.adapter.key_press(combo)
    {format_result(result, "Key press: #{combo}"), bump_step(state)}
  end

  defp dispatch("scroll", params, state) do
    direction = params["direction"]
    amount = params["amount"] || 3
    result = state.adapter.scroll(direction, amount)
    {format_result(result, "Scroll #{direction}"), bump_step(state)}
  end

  defp dispatch("move_mouse", %{"x" => x, "y" => y}, state) do
    {x, y} = scale_point(x, y, state)
    result = state.adapter.move_mouse(x, y)
    {format_result(result, "Mouse moved to (#{x}, #{y})"), bump_step(state)}
  end

  defp dispatch("drag", %{"x" => x, "y" => y, "region" => %{"x" => tx, "y" => ty}}, state) do
    {x, y} = scale_point(x, y, state)
    {tx, ty} = scale_point(tx, ty, state)
    result = state.adapter.drag(x, y, tx, ty)
    {format_result(result, "Dragged from (#{x},#{y}) to (#{tx},#{ty})"), bump_step(state)}
  end

  defp dispatch("drag", %{"x" => x, "y" => y, "target_x" => tx, "target_y" => ty}, state) do
    {x, y} = scale_point(x, y, state)
    {tx, ty} = scale_point(tx, ty, state)
    result = state.adapter.drag(x, y, tx, ty)
    {format_result(result, "Dragged from (#{x},#{y}) to (#{tx},#{ty})"), bump_step(state)}
  end

  defp dispatch("drag", %{"x" => _, "y" => _}, state) do
    {{:error, "drag requires target coordinates: either region.x/region.y or target_x/target_y"},
     state}
  end

  defp dispatch("zoom", params, state) do
    alias OptimalSystemAgent.Tools.Builtins.ComputerUse.{Frame, Grounding}

    region = params["region"]

    with {:ok, x, y, w, h} <- zoom_region(region),
         frame when not is_nil(frame) <- zoom_frame(params, state),
         {:ok, crop} <- zoom_crop(frame, x, y, w, h, state) do
      state = bump_step(state)

      caption =
        "Zoom crop of frame #{frame.id}: region (#{x},#{y},#{w},#{h}) in full-frame logical " <>
          "coordinates. Coordinates in this zoom image map to the full frame: " <>
          "frame_x = #{x} + zoom_x * #{w}/#{crop.width}, " <>
          "frame_y = #{y} + zoom_y * #{h}/#{crop.height}. " <>
          "Act on parent frame #{frame.id} (zoom is non-evidence)."

      zoom_frame =
        Frame.put(%{
          session_id: state.session_id,
          parent_frame_id: frame.id,
          is_zoom: true,
          path: crop.path,
          media_type: crop.media_type,
          image_width: crop.width,
          image_height: crop.height,
          logical_x: x,
          logical_y: y,
          logical_width: w,
          logical_height: h,
          coord_scale_x: w / max(crop.width, 1),
          coord_scale_y: h / max(crop.height, 1),
          stamp: nil,
          tone: nil
        })

      mapping = %{
        origin_x: x,
        origin_y: y,
        width: w,
        height: h,
        parent_frame_id: frame.id,
        zoom_width: crop.width,
        zoom_height: crop.height
      }

      {{:ok,
        {:image,
         %{
           media_type: crop.media_type,
           data: crop.data,
           path: crop.path,
           caption: caption,
           frame_id: zoom_frame.id,
           parent_frame_id: frame.id,
           coordinate_space: "full",
           region: %{x: x, y: y, width: w, height: h},
           mapping: mapping,
           is_zoom: true
         }}}, state}
    else
      nil ->
        {{:error, "The window changed or the frame expired. Observe it again before acting."},
         state}

      {:error, _} = err ->
        {err, state}

      _ ->
        {{:error, "zoom requires region {x, y, width, height} in logical coordinates"}, state}
    end
  end

  defp dispatch("get_tree", params, state) do
    alias OptimalSystemAgent.Tools.Builtins.ComputerUse.Accessibility

    force = params["force_refresh"] == true
    now = System.monotonic_time(:millisecond)

    if not force and state.last_tree != nil and now - state.tree_fetched_at < @tree_ttl_ms do
      {{:ok, state.last_tree}, state}
    else
      tree_result =
        if targeted_snapshot?(params) and exports?(state.adapter, :snapshot, 1) do
          state.adapter.snapshot(params)
        else
          state.adapter.get_tree()
        end

      case tree_result do
        {:ok, raw_elements} ->
          parsed = Accessibility.parse_tree(raw_elements)
          {tree_text, refs} = Accessibility.assign_refs(parsed, tree_opts(params))
          hash = Accessibility.tree_hash(tree_text)
          scope = tree_scope(params)
          prev_refs = state.element_refs
          prev_scope = state.tree_scope

          can_diff =
            map_size(prev_refs) > 0 and (prev_scope == nil or prev_scope == scope)

          reply =
            if can_diff and not force and params["full"] != true and params["diff"] != false do
              case Accessibility.diff_trees(prev_refs, refs) do
                "" ->
                  "No changes since the last snapshot (hash #{hash}). Refs are unchanged."

                diff ->
                  "Changes since the last snapshot (hash #{hash}; unchanged elements omitted):\n#{diff}"
              end
            else
              tree_text
            end

          state = %{
            state
            | last_tree: reply,
              tree_fetched_at: now,
              element_refs: refs,
              tree_scope: scope
          }

          {{:ok, reply}, state}

        {:error, _} = err ->
          {err, state}
      end
    end
  end

  defp dispatch("wait", params, state) do
    if exports?(state.adapter, :wait, 1) do
      result = state.adapter.wait(Map.get(params, "seconds", 1))
      {format_result(result, "Waited"), bump_step(state)}
    else
      {{:error, "wait is not supported by #{inspect(state.adapter)}"}, state}
    end
  end

  defp dispatch("list_windows", _params, state) do
    if exports?(state.adapter, :list_windows, 0) do
      {state.adapter.list_windows(), bump_step(state)}
    else
      {{:error, "list_windows is not supported by #{inspect(state.adapter)}"}, state}
    end
  end

  defp dispatch("focus_window", %{"window_id" => window_id}, state) do
    if exports?(state.adapter, :focus_window, 1) do
      result = state.adapter.focus_window(window_id)
      {format_result(result, "Focused window #{window_id}"), bump_step(state)}
    else
      {{:error, "focus_window is not supported by #{inspect(state.adapter)}"}, state}
    end
  end

  defp dispatch("close_window", %{"window_id" => window_id}, state) do
    if exports?(state.adapter, :close_window, 1) do
      result = state.adapter.close_window(window_id)
      {format_result(result, "Closed window #{window_id}"), bump_step(state)}
    else
      {{:error, "close_window is not supported by #{inspect(state.adapter)}"}, state}
    end
  end

  defp dispatch("list_tabs", params, state) do
    adapter_result(state, :list_tabs, [params])
  end

  defp dispatch("close_tabs", params, state) do
    adapter_result(state, :close_tabs, [params])
  end

  defp dispatch("launch", %{"app" => app}, state) do
    if exports?(state.adapter, :launch, 1) do
      result = state.adapter.launch(app)
      {format_result(result, "Launched #{app}"), bump_step(state)}
    else
      {{:error, "launch is not supported by #{inspect(state.adapter)}"}, state}
    end
  end

  defp dispatch("cursor", _params, state) do
    if exports?(state.adapter, :cursor, 0) do
      {state.adapter.cursor(), bump_step(state)}
    else
      {{:error, "cursor is not supported by #{inspect(state.adapter)}"}, state}
    end
  end

  defp dispatch("snapshot", params, state) do
    if exports?(state.adapter, :snapshot, 1) do
      case state.adapter.snapshot(params) do
        {:ok, elements} when is_list(elements) -> store_accessibility_tree(elements, state)
        other -> {other, state}
      end
    else
      {{:error, "snapshot is not supported by #{inspect(state.adapter)}"}, state}
    end
  end

  defp dispatch("right_click", %{"x" => x, "y" => y} = params, state) do
    {x, y} = scale_point(x, y, state)

    adapter_ok(
      state,
      :right_click,
      [Map.merge(params, %{"x" => x, "y" => y})],
      "Right click at (#{x}, #{y})"
    )
  end

  defp dispatch("right_click", params, state) do
    with_target(params, state, fn resolved ->
      adapter_ok(state, :right_click, [resolved], "Right click")
    end)
  end

  defp dispatch("triple_click", %{"x" => x, "y" => y} = params, state) do
    {x, y} = scale_point(x, y, state)

    adapter_ok(
      state,
      :triple_click,
      [Map.merge(params, %{"x" => x, "y" => y})],
      "Triple click at (#{x}, #{y})"
    )
  end

  defp dispatch("triple_click", params, state) do
    with_target(params, state, fn resolved ->
      adapter_ok(state, :triple_click, [resolved], "Triple click")
    end)
  end

  defp dispatch("set_value", params, state) do
    case params do
      %{"target" => ref, "text" => text} ->
        case resolve_ref(ref, state) do
          {:ok, element} ->
            adapter_ok(state, :set_value, [%{"element" => element, "text" => text}], "Set value")

          {:error, _} = error ->
            {error, state}
        end

      _ ->
        adapter_ok(state, :set_value, [params], "Set value")
    end
  end

  defp dispatch("clipboard_get", _params, state) do
    adapter_result(state, :clipboard_get, [])
  end

  defp dispatch("clipboard_set", %{"text" => text}, state) do
    adapter_ok(state, :clipboard_set, [text], "Clipboard set")
  end

  defp dispatch("clipboard_clear", _params, state) do
    adapter_ok(state, :clipboard_clear, [], "Clipboard cleared")
  end

  defp dispatch("list_apps", _params, state) do
    adapter_result(state, :list_apps, [])
  end

  defp dispatch("list_surfaces", params, state) do
    adapter_result(state, :list_surfaces, [params])
  end

  defp dispatch("resize_window", params, state) do
    adapter_ok(state, :resize_window, [params], "Window resized")
  end

  defp dispatch("move_window", params, state) do
    adapter_ok(state, :move_window, [params], "Window moved")
  end

  defp dispatch("scroll_to", params, state) do
    with_target(params, state, fn resolved ->
      adapter_ok(state, :scroll_to, [resolved], "Scrolled to target")
    end)
  end

  # ── Standard Anthropic contract aliases + new primitives ────────────

  defp dispatch("left_click", params, state), do: dispatch("click", params, state)
  defp dispatch("mouse_move", params, state), do: dispatch("move_mouse", params, state)
  defp dispatch("left_click_drag", params, state), do: dispatch("drag", params, state)
  defp dispatch("cursor_position", params, state), do: dispatch("cursor", params, state)

  defp dispatch("middle_click", %{"x" => x, "y" => y}, state) do
    {x, y} = scale_point(x, y, state)
    adapter_ok(state, :middle_click, [x, y], "Middle click at (#{x}, #{y})")
  end

  defp dispatch("left_mouse_down", %{"x" => x, "y" => y}, state) do
    {x, y} = scale_point(x, y, state)
    adapter_ok(state, :left_mouse_down, [x, y], "Mouse down at (#{x}, #{y})")
  end

  defp dispatch("left_mouse_up", %{"x" => x, "y" => y}, state) do
    {x, y} = scale_point(x, y, state)
    adapter_ok(state, :left_mouse_up, [x, y], "Mouse up at (#{x}, #{y})")
  end

  defp dispatch("hold_key", %{"text" => combo} = params, state) do
    duration = Map.get(params, "duration", 1)
    adapter_ok(state, :hold_key, [combo, duration], "Held key #{combo}")
  end

  # ── Batched execution & condition waits ──────────────────────────────

  defp dispatch("act", %{"steps" => steps} = params, state)
       when is_list(steps) and steps != [] do
    stop_on_error = Map.get(params, "stop_on_error", true) != false
    total = length(steps)

    {lines, state, status} =
      steps
      |> Enum.with_index(1)
      |> Enum.reduce_while({[], state, :ok}, fn {step, idx}, {acc, st, _} ->
        action = to_string(step["action"] || "")
        step_params = Map.delete(step, "action")

        {result, st} =
          case policy_gate(action, step_params, st) do
            :ok -> dispatch(action, step_params, st)
            {:error, reason} -> {{:error, reason}, st}
          end

        line = "#{idx}. #{action}: #{describe_result(result)}"

        case result do
          {:error, _reason} ->
            if stop_on_error do
              remaining = total - idx

              tail =
                if remaining > 0 do
                  ["Not executed: #{remaining} remaining step(s) after step #{idx} failed."]
                else
                  []
                end

              {:halt, {acc ++ [line | tail], st, :error}}
            else
              {:cont, {acc ++ [line], st, :ok}}
            end

          _ ->
            {:cont, {acc ++ [line], st, :ok}}
        end
      end)

    text =
      Enum.join(["Act (#{length(lines)} line(s), stop_on_error=#{stop_on_error})" | lines], "\n")

    case status do
      :error -> {{:error, text}, state}
      :ok -> {{:ok, text}, state}
    end
  end

  defp dispatch("act", _params, state) do
    {{:error, "act requires a non-empty steps list"}, state}
  end

  defp dispatch("wait_for", params, state) do
    timeout = clamp_int(params["timeout_ms"], 5_000, 100, 30_000)
    poll = clamp_int(params["poll_ms"], 200, 50, 2_000)
    started = System.monotonic_time(:millisecond)
    do_wait_for(params, state, started, started + timeout, poll)
  end

  defp dispatch("settle", params, state) do
    timeout = clamp_int(params["timeout_ms"], 3_000, 100, 30_000)
    quiet = clamp_int(params["quiet_ms"], 250, 50, 5_000)
    poll = clamp_int(params["poll_ms"], 100, 25, 1_000)
    started = System.monotonic_time(:millisecond)
    do_settle(params, state, started, started + timeout, quiet, poll, nil, started)
  end

  defp dispatch("find", %{"text" => query} = params, state)
       when is_binary(query) and query != "" do
    alias OptimalSystemAgent.Tools.Builtins.ComputerUse.{Accessibility, Grounding}

    limit = clamp_int(params["limit"], 5, 1, 20)

    case fetch_scan_for_grounding(params, state) do
      {:ok, raw_elements, meta, state} ->
        state = maybe_update_title(state, meta["title"])
        parsed = Accessibility.parse_tree(raw_elements)
        {tree_text, refs} = Accessibility.assign_refs(parsed, tree_opts(params))
        now = System.monotonic_time(:millisecond)

        state = %{
          state
          | last_tree: tree_text,
            tree_fetched_at: now,
            element_refs: Map.merge(state.element_refs, refs),
            tree_scope: tree_scope(params)
        }

        role_filter = params["role"]

        filtered =
          Enum.filter(parsed, fn elem ->
            is_nil(role_filter) or role_filter == "" or
              String.downcase(to_string(elem.role)) == String.downcase(to_string(role_filter))
          end)

        scored =
          filtered
          |> Enum.map(fn elem ->
            score = Grounding.AX.score_element(query, elem)

            threshold =
              if Grounding.AX.interactive?(elem),
                do: 0.55,
                else: 0.85

            if score >= threshold, do: {score, elem}, else: nil
          end)
          |> Enum.reject(&is_nil/1)

        scored =
          case Grounding.AX.ground_label(query, parsed, max_items: 150) do
            %{element: winner, score: score} ->
              original =
                Enum.find(parsed, fn e ->
                  e.role == winner.role and e.name == winner.name and e.x == winner.x and
                    e.y == winner.y and e.width == winner.width and e.height == winner.height
                end) || winner

              if role_filter in [nil, ""] or
                   String.downcase(to_string(original.role)) ==
                     String.downcase(to_string(role_filter)) do
                if Enum.any?(scored, fn {_s, e} -> e == original end) do
                  scored
                else
                  [{score, original} | scored]
                end
              else
                scored
              end

            _ ->
              scored
          end

        matches =
          scored
          |> Enum.sort_by(fn {score, elem} ->
            {-score, if(Grounding.AX.interactive?(elem), do: 0, else: 1),
             Grounding.AX.element_area(elem), elem.y, elem.x}
          end)
          |> Enum.take(limit)

        hash = Accessibility.tree_hash(tree_text)

        if matches == [] do
          {{:ok, "No elements matched #{inspect(query)} (tree hash #{hash})."}, state}
        else
          lines =
            Enum.map(matches, fn {score, elem} ->
              ref = Enum.find_value(refs, fn {r, e} -> if e == elem, do: r end)
              tag = if ref, do: "[#{ref}]", else: "  "

              "#{tag} #{elem.role} \"#{elem.name}\" (#{elem.x},#{elem.y}) " <>
                "size=#{elem.width}x#{elem.height} score=#{Float.round(score * 1.0, 2)}"
            end)

          {{:ok,
            "Matches for #{inspect(query)} (tree hash #{hash}):\n" <> Enum.join(lines, "\n")},
           state}
        end

      {:error, _} = err ->
        {err, state}
    end
  end

  defp dispatch("find", _params, state) do
    {{:error, "find requires a non-empty text query"}, state}
  end

  defp dispatch(action, _params, state) do
    {{:error, "Unknown action: #{action}"}, state}
  end

  # Does `adapter` export `function/arity`?
  #
  # NOT `function_exported?/3` on its own, and that distinction is the whole
  # point of this function. `function_exported?/3` answers false for a module
  # that has not been LOADED, and it does not load one — so asking it about a
  # module nobody has touched yet says "this adapter cannot do that" about an
  # adapter that can.
  #
  # That is not hypothetical here. `Adapter.adapter_for/1` selects an adapter by
  # MODULE ATOM (`{:ok, Adapters.MacOS}`) and never calls it, so on a fresh
  # release VM - where modules load lazily - the adapter is unloaded at the
  # moment these checks run. The FIRST `computer_use` call for any guarded
  # action therefore failed with a false "is not supported by
  # ...Adapters.MacOS", while the very same action succeeded on a later call in
  # the same session, once some other path had loaded the module. Reported live
  # on 2026-09-10 as `computer_use(snapshot)` and, in an earlier session, as
  # `computer_use(list_windows)` - the same defect, twice, with MacOS
  # implementing both (`list_windows/0` at macos.ex:270, `snapshot/1` at :471).
  #
  # `Code.ensure_loaded?/1` loads the module from the code path and reports
  # whether it can be loaded at all, so a genuinely unsupported action still
  # gets its honest "not supported" — but only after actually asking the
  # adapter's code rather than the loader's cache.
  defp exports?(adapter, function, arity) do
    Code.ensure_loaded?(adapter) and function_exported?(adapter, function, arity)
  end

  defp format_result(:ok, msg), do: {:ok, msg}
  defp format_result({:error, _} = err, _msg), do: err

  defp adapter_result(state, function, args) do
    if exports?(state.adapter, function, length(args)) do
      {apply(state.adapter, function, args), bump_step(state)}
    else
      {{:error, "#{function} is not supported by #{inspect(state.adapter)}"}, state}
    end
  end

  defp adapter_ok(state, function, args, message) do
    if exports?(state.adapter, function, length(args)) do
      result = apply(state.adapter, function, args)
      {format_result(result, message), bump_step(state)}
    else
      {{:error, "#{function} is not supported by #{inspect(state.adapter)}"}, state}
    end
  end

  # ── Element Refs ────────────────────────────────────────────────────

  defp resolve_ref(ref, state) do
    case Map.get(state.element_refs, ref) do
      nil -> {:error, "Unknown element ref: #{ref}"}
      element -> {:ok, element}
    end
  end

  defp click_resolved_ref(ref, state) do
    case resolve_ref(ref, state) do
      {:ok, %{pid: pid, actions: actions} = element}
      when is_integer(pid) and is_list(actions) ->
        if "AXPress" in actions and exports?(state.adapter, :perform_element, 3) do
          result = state.adapter.perform_element(element, :press, nil)
          {format_result(result, "Pressed semantic element #{ref}"), bump_step(state)}
        else
          click_element_center(ref, element, state)
        end

      {:ok, %{x: x, y: y, width: w, height: h}}
      when is_integer(w) and is_integer(h) and w > 0 and h > 0 ->
        click_element_center(ref, %{x: x, y: y, width: w, height: h}, state)

      {:ok, %{x: x, y: y}} ->
        result = state.adapter.click(x, y)
        {format_result(result, "Click on #{ref} at (#{x}, #{y})"), bump_step(state)}

      {:error, _} = err ->
        {err, state}
    end
  end

  defp click_element_center(ref, %{x: x, y: y, width: w, height: h}, state) do
    cx = x + div(w, 2)
    cy = y + div(h, 2)
    result = state.adapter.click(cx, cy)
    {format_result(result, "Click on #{ref} at (#{cx}, #{cy})"), bump_step(state)}
  end

  defp with_target(%{"target" => ref} = params, state, fun)
       when is_binary(ref) and ref != "" do
    case resolve_ref(ref, state) do
      {:ok, %{x: x, y: y, width: w, height: h}} ->
        fun.(
          params
          |> Map.delete("target")
          |> Map.put("x", x + div(w, 2))
          |> Map.put("y", y + div(h, 2))
        )

      {:ok, %{x: x, y: y}} ->
        fun.(params |> Map.delete("target") |> Map.put("x", x) |> Map.put("y", y))

      {:error, _} = error ->
        {error, state}
    end
  end

  defp with_target(params, _state, fun), do: fun.(params)

  defp store_accessibility_tree(raw_elements, state) do
    alias OptimalSystemAgent.Tools.Builtins.ComputerUse.Accessibility

    parsed = Accessibility.parse_tree(raw_elements)
    {tree_text, refs} = Accessibility.assign_refs(parsed)
    now = System.monotonic_time(:millisecond)
    state = %{state | last_tree: tree_text, tree_fetched_at: now, element_refs: refs}
    {{:ok, tree_text}, state}
  end

  defp targeted_snapshot?(params) do
    Enum.any?([params["window_id"], params["app"]], &(is_binary(&1) and &1 != ""))
  end

  # ── Native grounding, frame leases, verification ────────────────────

  @miss_hint "Click produced no OS state change; inspect this zoomed crop around your click and adjust target coordinates."
  @reflection_hint "Consecutive clicks at this area produced no OS state change; do not blindly repeat the same click—run observe for a fresh screenshot or click by AX #N ref/label instead."
  @same_area_miss_radius 0.06

  defp click_like?(action),
    do: action in ~w(click double_click right_click triple_click middle_click left_click)

  defp resolve_target_if_label(action, %{"target" => target} = params, state)
       when action in ~w(click double_click right_click triple_click set_value scroll_to) and
              is_binary(target) and target != "" do
    cond do
      Map.has_key?(state.element_refs, target) ->
        {:ok, params, state}

      # Unknown internal refs stay unresolved so dispatch returns "Unknown element ref".
      Regex.match?(~r/^(?:e|g)\d+$/, target) ->
        {:ok, params, state}

      true ->
        do_resolve_label(target, params, state, 0)
    end
  end

  defp resolve_target_if_label(_action, params, state), do: {:ok, params, state}

  defp do_resolve_label(target, params, state, attempt) do
    alias OptimalSystemAgent.Tools.Builtins.ComputerUse.{Accessibility, Grounding}

    case fetch_scan_for_grounding(params, state) do
      {:ok, raw_elements, meta, state} ->
        state = maybe_update_title(state, meta["title"])
        parsed = Accessibility.parse_tree(raw_elements)

        case Grounding.AX.ground_label(target, parsed) do
          %{element: element} ->
            ref = "g#{state.ground_counter + 1}"

            state = %{
              state
              | element_refs: Map.put(state.element_refs, ref, element),
                ground_counter: state.ground_counter + 1
            }

            {:ok, Map.put(params, "target", ref), state}

          nil ->
            {:error,
             "Could not ground target #{inspect(target)} in the current accessibility tree. " <>
               "Run get_tree or screenshot, or pass coordinates."}
        end

      {:error, reason} ->
        retry? =
          attempt == 0 and
            not Grounding.AX.sensitive_auto_reground?(target) and
            Regex.match?(
              ~r/expired|stale|changed|unavailable|timed? ?out|not found/i,
              to_string(reason)
            )

        if retry? do
          # Stale-frame auto re-ground: one fresh observation, skipped for sensitive targets.
          do_resolve_label(target, params, state, 1)
        else
          {:error, "Could not ground target #{inspect(target)}: #{reason}"}
        end
    end
  end

  defp fetch_scan_for_grounding(params, state) do
    try do
      if exports?(state.adapter, :scan, 1) do
        case state.adapter.scan(params) do
          {:ok, %{"elements" => elements} = meta} when is_list(elements) ->
            {:ok, elements, meta, state}

          {:ok, list} when is_list(list) ->
            {:ok, list, %{}, state}

          {:error, _} = err ->
            err

          other ->
            {:error, "Accessibility scan returned an unexpected result: #{inspect(other)}"}
        end
      else
        tree_result =
          if targeted_snapshot?(params) and exports?(state.adapter, :snapshot, 1) do
            state.adapter.snapshot(params)
          else
            state.adapter.get_tree()
          end

        case tree_result do
          {:ok, elements} when is_list(elements) ->
            {:ok, elements, %{}, state}

          {:error, _} = err ->
            err

          other ->
            {:error, "Accessibility snapshot returned an unexpected result: #{inspect(other)}"}
        end
      end
    rescue
      e -> {:error, "Accessibility scan failed: #{Exception.message(e)}"}
    catch
      _, reason -> {:error, "Accessibility scan failed: #{inspect(reason)}"}
    end
  end

  defp maybe_update_title(state, title) when is_binary(title) and title != "",
    do: %{state | last_window_title: title}

  defp maybe_update_title(state, _title), do: state

  defp maybe_os_state(state, true) do
    if exports?(state.adapter, :os_state, 0) do
      try do
        case state.adapter.os_state() do
          {:ok, map} when is_map(map) ->
            title = map[:window_title] || map["window_title"]
            app = map[:focused_app] || map["focused_app"] || map[:app] || map["app"]

            state = %{
              state
              | last_window_title:
                  if(is_binary(title) and title != "", do: title, else: state.last_window_title),
                last_app: if(is_binary(app) and app != "", do: app, else: state.last_app)
            }

            {map, state}

          _ ->
            {nil, state}
        end
      rescue
        _ -> {nil, state}
      catch
        _, _ -> {nil, state}
      end
    else
      {nil, state}
    end
  end

  defp maybe_os_state(state, _), do: {nil, state}

  defp verify_and_self_heal(action, params, result, before, state) do
    alias OptimalSystemAgent.Tools.Builtins.ComputerUse.Verification

    if is_nil(before) or not mutating?(action) do
      {result, state}
    else
      {after_os, state} = maybe_os_state(state, true)

      case after_os do
        nil ->
          {result, state}

        after_os ->
          verification = Verification.verify_outcome(before, after_os)

          if verification.changed do
            state = if click_like?(action), do: %{state | last_miss: nil}, else: state
            {append_verified(result, verification.reasons), state}
          else
            if click_like?(action) do
              handle_click_miss(action, params, result, state)
            else
              {result, state}
            end
          end
      end
    end
  end

  defp append_verified({:ok, msg}, reasons) when is_binary(msg) do
    {:ok, msg <> ". Verified via OS state (#{Enum.join(reasons, ", ")})."}
  end

  defp append_verified(result, _reasons), do: result

  defp handle_click_miss(action, params, result, state) do
    alias OptimalSystemAgent.Tools.Builtins.ComputerUse.Frame

    with {:ok, msg} when is_binary(msg) <- result,
         %{} = frame <- state.last_frame_id && Frame.get(state.last_frame_id),
         {px, py} when is_number(px) and is_number(py) <- click_point(action, params, state) do
      lx = frame[:logical_x] || 0
      ly = frame[:logical_y] || 0
      lw = frame[:logical_width] || frame[:image_width] || 1
      lh = frame[:logical_height] || frame[:image_height] || 1
      nx = clamp_float((px - lx) / max(lw, 1), 0.0, 1.0)
      ny = clamp_float((py - ly) / max(lh, 1), 0.0, 1.0)

      {state, count} = update_miss(state, nx, ny)
      hint = if count >= 2, do: @reflection_hint, else: @miss_hint

      case build_miss_crop(frame, nx, ny, hint, state) do
        {:ok, image_map} ->
          {{:ok, {:image, image_map}}, state}

        :error ->
          if count >= 2 do
            {{:ok, msg <> " " <> hint}, state}
          else
            {result, state}
          end
      end
    else
      _ -> {result, state}
    end
  end

  defp click_point(_action, %{"target" => ref}, state) when is_binary(ref) do
    case Map.get(state.element_refs, ref) do
      %{x: x, y: y, width: w, height: h} when is_number(w) and is_number(h) and w > 0 and h > 0 ->
        {x + w / 2, y + h / 2}

      %{x: x, y: y} when is_number(x) and is_number(y) ->
        {x, y}

      _ ->
        nil
    end
  end

  defp click_point(_action, %{"x" => x, "y" => y}, state)
       when is_number(x) and is_number(y) do
    scale_point(x, y, state)
  end

  defp click_point(_action, _params, _state), do: nil

  defp update_miss(state, nx, ny) do
    count =
      case state.last_miss do
        %{x: lx, y: ly, count: count} ->
          dist = :math.sqrt(:math.pow(nx - lx, 2) + :math.pow(ny - ly, 2))
          if dist <= @same_area_miss_radius, do: count + 1, else: 1

        _ ->
          1
      end

    {%{state | last_miss: %{x: nx, y: ny, count: count}}, count}
  end

  defp build_miss_crop(frame, nx, ny, hint, state) do
    alias OptimalSystemAgent.Tools.Builtins.ComputerUse.Frame

    path = frame[:path]
    iw = frame[:image_width]
    ih = frame[:image_height]

    if is_binary(path) and File.regular?(path) and is_integer(iw) and is_integer(ih) and
         iw > 0 and ih > 0 and exports?(state.adapter, :crop, 3) do
      ref_size = %{
        width: frame[:logical_width] || iw,
        height: frame[:logical_height] || ih
      }

      rect = Frame.compute_centered_crop_rect(%{x: nx, y: ny}, ref_size)

      crop_rect = %{
        x: rect.x * iw,
        y: rect.y * ih,
        width: rect.width * iw,
        height: rect.height * ih
      }

      try do
        case state.adapter.crop(path, crop_rect, fit_edge: 320, quality: 0.85) do
          {:ok, crop} ->
            data = crop_data(crop)

            if is_binary(data) do
              caption =
                hint <>
                  " Coordinate mapping: origin=(#{Float.round(rect.x, 3)}, #{Float.round(rect.y, 3)}), " <>
                  "size=(#{Float.round(rect.width, 3)}, #{Float.round(rect.height, 3)}) " <>
                  "in parent frame #{frame.id}; parent_frame_id=#{frame.id}."

              {:ok,
               %{
                 media_type: crop[:media_type] || "image/jpeg",
                 data: data,
                 path: crop[:path] || path,
                 caption: caption,
                 hint: hint,
                 auto_zoom_retry: true,
                 parent_frame_id: frame.id,
                 coordinate_space: "full",
                 coordinate_mapping: %{
                   origin_x: rect.x,
                   origin_y: rect.y,
                   width: rect.width,
                   height: rect.height,
                   parent_frame_id: frame.id
                 }
               }}
            else
              :error
            end

          _ ->
            :error
        end
      rescue
        _ -> :error
      catch
        _, _ -> :error
      end
    else
      :error
    end
  end

  defp crop_data(%{data: data}) when is_binary(data), do: data

  defp crop_data(%{path: path}) when is_binary(path) do
    case File.read(path) do
      {:ok, bin} -> Base.encode64(bin)
      _ -> nil
    end
  end

  defp crop_data(_), do: nil

  defp zoom_region(%{"x" => x, "y" => y, "width" => w, "height" => h})
       when is_number(x) and is_number(y) and is_number(w) and is_number(h) and w > 0 and h > 0 do
    {:ok, x * 1.0, y * 1.0, w * 1.0, h * 1.0}
  end

  defp zoom_region(_),
    do: {:error, "zoom requires region {x, y, width, height} with positive width and height"}

  defp zoom_frame(params, state) do
    alias OptimalSystemAgent.Tools.Builtins.ComputerUse.Frame

    frame =
      case params["frame"] do
        id when is_binary(id) and id != "" ->
          Frame.get(id)

        _ ->
          if(state.last_frame_id,
            do: Frame.get(state.last_frame_id),
            else: Frame.latest(state.session_id)
          )
      end

    if frame && Map.get(frame, :is_zoom, false), do: nil, else: frame
  end

  defp zoom_crop(frame, x, y, w, h, state) do
    path = frame[:path]
    iw = frame[:image_width]
    ih = frame[:image_height]
    lw = frame[:logical_width] || iw
    lh = frame[:logical_height] || ih
    lx = frame[:logical_x] || 0
    ly = frame[:logical_y] || 0

    cond do
      not (is_binary(path) and File.regular?(path)) ->
        {:error, "The window changed or the frame expired. Observe it again before acting."}

      not exports?(state.adapter, :crop, 3) ->
        {:error,
         "zoom is not supported by #{inspect(state.adapter)} (image cropping unavailable)"}

      not (is_integer(iw) and is_integer(ih) and iw > 0 and ih > 0) ->
        {:error, "Frame has no image geometry; take a fresh screenshot."}

      true ->
        sx = iw / max(lw, 1)
        sy = ih / max(lh, 1)
        px1 = clamp_float((x - lx) * sx, 0.0, iw * 1.0)
        py1 = clamp_float((y - ly) * sy, 0.0, ih * 1.0)
        px2 = clamp_float((x + w - lx) * sx, 0.0, iw * 1.0)
        py2 = clamp_float((y + h - ly) * sy, 0.0, ih * 1.0)
        cw = px2 - px1
        ch = py2 - py1

        if cw < 1 or ch < 1 do
          {:error, "zoom region is outside the frame"}
        else
          case state.adapter.crop(path, %{x: px1, y: py1, width: cw, height: ch},
                 fit_edge: 1568,
                 quality: 0.85
               ) do
            {:ok, crop} ->
              data = crop_data(crop)

              if is_binary(data) do
                {:ok,
                 %{
                   path: crop[:path] || path,
                   media_type: crop[:media_type] || "image/jpeg",
                   width: crop[:width] || round(cw),
                   height: crop[:height] || round(ch),
                   data: data
                 }}
              else
                {:error, "zoom crop could not be read"}
              end

            {:error, _} = err ->
              err
          end
        end
    end
  end

  defp capture_screenshot(params, state) do
    if exports?(state.adapter, :capture, 1) do
      case state.adapter.capture(params) do
        {:ok, cap} ->
          {:ok, normalize_cap(cap), state}

        {:error, _} ->
          legacy_screenshot(params, state)
      end
    else
      legacy_screenshot(params, state)
    end
  end

  defp legacy_screenshot(params, state) do
    case state.adapter.screenshot(params) do
      {:ok, path} ->
        {path, media_type, coord_scale, dims} = normalize_screenshot(state, path, params)

        cap = %{
          path: path,
          media_type: media_type,
          width: dims.image_width,
          height: dims.image_height,
          logical_x: dims.logical_x,
          logical_y: dims.logical_y,
          logical_width: dims.logical_width,
          logical_height: dims.logical_height,
          scale: dims.scale || 1.0,
          coord_scale_x: coord_scale.x,
          coord_scale_y: coord_scale.y,
          stamp: dims.stamp,
          tone: dims.tone,
          tone_width: dims.tone_width || 128,
          tone_height: dims.tone_height || 128
        }

        {:ok, cap, state}

      {:error, _} = err ->
        err
    end
  end

  defp normalize_cap(cap) do
    iw = cap[:width] || 0
    ih = cap[:height] || 0
    lw = cap[:logical_width] || iw
    lh = cap[:logical_height] || ih

    %{
      path: cap[:path],
      media_type: cap[:media_type] || "image/jpeg",
      width: iw,
      height: ih,
      logical_x: cap[:logical_x] || 0,
      logical_y: cap[:logical_y] || 0,
      logical_width: lw,
      logical_height: lh,
      scale: cap[:scale] || 1.0,
      coord_scale_x: cap[:coord_scale_x] || if(iw > 0, do: lw / iw, else: 1.0),
      coord_scale_y: cap[:coord_scale_y] || if(ih > 0, do: lh / ih, else: 1.0),
      stamp: cap[:stamp],
      tone: cap[:tone],
      tone_width: cap[:tone_width] || 128,
      tone_height: cap[:tone_height] || 128
    }
  end

  defp capture_ax_table(state) do
    alias OptimalSystemAgent.Tools.Builtins.ComputerUse.{Accessibility, Grounding}

    try do
      if exports?(state.adapter, :scan, 1) do
        case state.adapter.scan(%{}) do
          {:ok, %{"elements" => elements} = meta} when is_list(elements) ->
            parsed = Accessibility.parse_tree(elements)
            text = Grounding.AX.format_elements(parsed, 150).text
            {text, maybe_update_title(state, meta["title"])}

          _ ->
            {"", state}
        end
      else
        {"", state}
      end
    rescue
      _ -> {"", state}
    catch
      _, _ -> {"", state}
    end
  end

  defp clamp_float(v, lo, hi), do: min(hi, max(lo, v * 1.0))

  # ── Helpers ─────────────────────────────────────────────────────────

  # Any mutating action invalidates the cached rendering. Keep refs so a plan
  # can execute more than one referenced action, but force the next perception
  # call to observe the actual post-action state.
  defp bump_step(state),
    do: %{state | step_counter: state.step_counter + 1, last_tree: nil, tree_fetched_at: 0}

  defp reset_idle_timer(state) do
    if state.idle_timer, do: Process.cancel_timer(state.idle_timer)
    timer = schedule_idle_timeout(state.idle_timeout_ms)
    %{state | idle_timer: timer}
  end

  defp schedule_idle_timeout(ms) do
    Process.send_after(self(), :idle_timeout, ms)
  end

  # ── Coordinate mapping ──────────────────────────────────────────────

  # Model coordinates are read from the screenshot it was shown. That image
  # is normalized to logical-point dimensions (capped), so multiply by the
  # stored factor to get OS points. AX-derived targets bypass this (they are
  # already logical points).
  defp scale_point(x, y, %{coord_scale: %{x: sx, y: sy}} = state)
       when is_number(x) and is_number(y) do
    origin = Map.get(state, :coord_origin) || %{x: 0.0, y: 0.0}

    if sx == 1.0 and sy == 1.0 and origin.x == 0.0 and origin.y == 0.0 do
      {round(x), round(y)}
    else
      {round(x * sx + origin.x), round(y * sy + origin.y)}
    end
  end

  defp scale_point(x, y, _state), do: {x, y}

  # ── Tree helpers ────────────────────────────────────────────────────

  defp tree_opts(params) do
    compact = params["compact"] == true
    interactive_only = params["interactive_only"] == true or compact

    []
    |> then(fn o -> if interactive_only, do: [{:interactive_only, true} | o], else: o end)
    |> then(fn o -> if compact, do: [{:max_chars, 4000} | o], else: o end)
  end

  defp tree_scope(params), do: {params["app"], params["window_id"]}

  defp describe_result({:ok, msg}) when is_binary(msg), do: msg
  defp describe_result({:ok, {:image, _}}), do: "screenshot captured"
  defp describe_result({:ok, other}), do: inspect(other)
  defp describe_result(:ok), do: "ok"
  defp describe_result({:error, reason}), do: "ERROR: #{reason}"
  defp describe_result(other), do: inspect(other)

  defp clamp_int(v, _default, min_v, max_v) when is_number(v),
    do: v |> round() |> max(min_v) |> min(max_v)

  defp clamp_int(_v, default, _min_v, _max_v), do: default

  # Fetch a fresh tree, parse + assign refs, update the cache state.
  defp refresh_tree(params, state) do
    alias OptimalSystemAgent.Tools.Builtins.ComputerUse.Accessibility

    tree_result =
      if targeted_snapshot?(params) and exports?(state.adapter, :snapshot, 1) do
        state.adapter.snapshot(params)
      else
        state.adapter.get_tree()
      end

    case tree_result do
      {:ok, raw_elements} ->
        parsed = Accessibility.parse_tree(raw_elements)
        {text, refs} = Accessibility.assign_refs(parsed, tree_opts(params))
        now = System.monotonic_time(:millisecond)

        state = %{
          state
          | last_tree: text,
            tree_fetched_at: now,
            element_refs: refs,
            tree_scope: tree_scope(params)
        }

        {{:ok, text, refs}, state}

      {:error, _} = err ->
        {err, state}
    end
  end

  # ── wait_for / settle ───────────────────────────────────────────────

  defp do_wait_for(params, state, started, deadline, poll) do
    alias OptimalSystemAgent.Tools.Builtins.ComputerUse.Accessibility

    case refresh_tree(params, state) do
      {{:ok, text, refs}, state} ->
        if condition_met?(params, text, refs) do
          elapsed = System.monotonic_time(:millisecond) - started

          {{:ok, "Condition met after #{elapsed}ms (hash #{Accessibility.tree_hash(text)})"},
           state}
        else
          now = System.monotonic_time(:millisecond)

          if now >= deadline do
            {{:error,
              "wait_for timed out after #{now - started}ms; condition not met " <>
                "(hash #{Accessibility.tree_hash(text)})"}, state}
          else
            Process.sleep(min(poll, max(deadline - now, 1)))
            do_wait_for(params, state, started, deadline, poll)
          end
        end

      {{:error, reason}, state} ->
        {{:error, "wait_for failed: #{reason}"}, state}
    end
  end

  defp condition_met?(params, text, refs) do
    gone = params["gone"] == true
    down = String.downcase(text)

    checks =
      [
        if(is_binary(params["text"]) and params["text"] != "",
          do: String.contains?(down, String.downcase(params["text"]))
        ),
        if(is_binary(params["window_title"]) and params["window_title"] != "",
          do: String.contains?(down, String.downcase(params["window_title"]))
        ),
        if(is_binary(params["target"]) and params["target"] != "",
          do: Map.has_key?(refs, params["target"])
        )
      ]
      |> Enum.reject(&is_nil/1)

    present = checks != [] and Enum.any?(checks)
    if gone, do: not present, else: present
  end

  defp do_settle(params, state, started, deadline, quiet, poll, last_hash, quiet_since) do
    alias OptimalSystemAgent.Tools.Builtins.ComputerUse.Accessibility

    case refresh_tree(params, state) do
      {{:ok, text, _refs}, state} ->
        hash = Accessibility.tree_hash(text)
        now = System.monotonic_time(:millisecond)

        {last_hash, quiet_since} =
          if hash == last_hash, do: {last_hash, quiet_since}, else: {hash, now}

        if now - quiet_since >= quiet do
          {{:ok, "Settled after #{now - started}ms (hash #{hash})"}, state}
        else
          if now >= deadline do
            {{:error,
              "settle timed out after #{now - started}ms; UI still changing (hash #{hash})"},
             state}
          else
            Process.sleep(min(poll, max(deadline - now, 1)))
            do_settle(params, state, started, deadline, quiet, poll, last_hash, quiet_since)
          end
        end

      {{:error, reason}, state} ->
        {{:error, "settle failed: #{reason}"}, state}
    end
  end

  # ── Guard rails ─────────────────────────────────────────────────────

  defp trace_action(action, ms, result) do
    ok = not match?({:error, _}, result)

    OptimalSystemAgent.Telemetry.ComputerUseTrace.log("computer_use", "action", %{
      action: action,
      duration_ms: ms,
      ok: ok
    })

    OptimalSystemAgent.Telemetry.ComputerUseTrace.record_latency(:action, ms, %{action: action})
    :ok
  rescue
    _ -> :ok
  end

  defp mutating?(action), do: action not in @read_only_actions

  # Track repeated identical calls (doom loop) and uncertain failures.
  defp post_action_guards(action, params, result, state) do
    if mutating?(action) do
      args_hash = :erlang.phash2(Map.drop(params, ["confirmed"]))
      result_hash = :erlang.phash2(result_class(result))
      entry = {action, args_hash, result_hash}
      history = Enum.take([entry | state.action_history], @doom_halt_at)
      repeat_count = Enum.take_while(history, &(&1 == entry)) |> length()
      needs_observe = state.needs_observe or uncertain_result?(result)

      cond do
        repeat_count >= @doom_halt_at ->
          {{:error,
            "DOOM_LOOP_HALTED: #{action} repeated #{repeat_count} times with the same arguments " <>
              "and the same result. Stop and observe the screen or try a different approach."},
           %{state | action_history: [], needs_observe: true}}

        repeat_count >= @doom_reflect_at and match?({:ok, _}, result) ->
          {prepend_reflection(result),
           %{state | action_history: history, needs_observe: needs_observe}}

        true ->
          {result, %{state | action_history: history, needs_observe: needs_observe}}
      end
    else
      # A perception action clears the uncertain-action flag and the loop history.
      {result, %{state | needs_observe: false, action_history: []}}
    end
  end

  defp result_class({:ok, {:image, _}}), do: :image
  defp result_class({:ok, msg}) when is_binary(msg), do: {:ok, msg}
  defp result_class(other), do: other

  defp uncertain_result?({:error, reason}) when is_binary(reason) do
    Regex.match?(~r/timeout|timed out|timed_out|unavailable|no response/i, reason)
  end

  defp uncertain_result?(_), do: false

  defp prepend_reflection({:ok, msg}) when is_binary(msg) do
    {:ok,
     "<system-reminder>Trajectory reflection: the last action was repeated with the same " <>
       "result. Look at the current screen before repeating; try a different target or " <>
       "approach.</system-reminder>\n" <> msg}
  end

  defp prepend_reflection(result), do: result

  # ── Policy gate ─────────────────────────────────────────────────────

  defp policy_gate(action, params, state) do
    alias OptimalSystemAgent.Tools.Builtins.ComputerUse.Policy

    {name, role} = target_identity(params, state)
    name = name || params["label"]

    case Policy.review(to_string(action), params,
           target_name: name,
           target_role: role,
           window_title: state.last_window_title,
           url: state.last_url,
           app: state.last_app,
           confirmed: params["confirmed"] == true
         ) do
      :allow -> :ok
      {:deny, reason} -> {:error, "Blocked: #{reason}"}
      {:ask, reason} -> {:error, "Approval required: #{reason}"}
    end
  end

  defp target_identity(%{"target" => ref}, state) when is_binary(ref) do
    case Map.get(state.element_refs, ref) do
      %{name: name, role: role} -> {name, role}
      _ -> {nil, nil}
    end
  end

  defp target_identity(_params, _state), do: {nil, nil}

  # ── Screenshot normalization ────────────────────────────────────────

  # Resize the capture to logical-point dimensions (capped to the model's
  # image budget: 1568 px longest edge, 1.15 MP) and encode as JPEG. Returns
  # {path, media_type, coordinate_scale}. Falls back to the raw PNG whenever
  # display metadata or the conversion is unavailable.
  defp normalize_screenshot(_state, path, %{"raw" => true}) do
    {iw, ih} =
      case png_dimensions(path) do
        {:ok, w, h} -> {w, h}
        _ -> {0, 0}
      end

    dims = %{
      image_width: iw,
      image_height: ih,
      logical_x: 0,
      logical_y: 0,
      logical_width: iw,
      logical_height: ih,
      scale: 1.0,
      stamp: nil,
      tone: nil,
      tone_width: 128,
      tone_height: 128
    }

    {path, "image/png", %{x: 1.0, y: 1.0}, dims}
  end

  defp normalize_screenshot(state, path, params) do
    with true <- exports?(state.adapter, :screen_info, 0),
         {:ok, %{width: lw, height: lh}} <- state.adapter.screen_info(),
         {:ok, _pw, _ph} <- png_dimensions(path) do
      {lw, lh} = logical_dims(params, lw, lh)
      cap = min(1.0, min(1568 / max(lw, lh), :math.sqrt(1_150_000 / (lw * lh))))
      ow = max(1, round(lw * cap))
      oh = max(1, round(lh * cap))
      out = Path.rootname(path) <> ".jpg"

      args = [
        "-z",
        to_string(oh),
        to_string(ow),
        "-s",
        "format",
        "jpeg",
        "-s",
        "formatOptions",
        "80",
        "--out",
        out,
        path
      ]

      case OptimalSystemAgent.Tools.BoundedCmd.run("sips", args,
             label: "sips",
             target: "screenshot"
           ) do
        {:ok, _, 0} ->
          if File.regular?(out) do
            _ = File.rm(path)

            dims = %{
              image_width: ow,
              image_height: oh,
              logical_x: region_origin(params, :x),
              logical_y: region_origin(params, :y),
              logical_width: lw,
              logical_height: lh,
              scale: 1.0,
              stamp: nil,
              tone: nil,
              tone_width: 128,
              tone_height: 128
            }

            {out, "image/jpeg", %{x: lw / ow, y: lh / oh}, dims}
          else
            fallback_png_dims(path)
          end

        _ ->
          fallback_png_dims(path)
      end
    else
      _ -> fallback_png_dims(path)
    end
  rescue
    _ -> fallback_png_dims(path)
  end

  defp fallback_png_dims(path) do
    {iw, ih} =
      case png_dimensions(path) do
        {:ok, w, h} -> {w, h}
        _ -> {0, 0}
      end

    dims = %{
      image_width: iw,
      image_height: ih,
      logical_x: 0,
      logical_y: 0,
      logical_width: iw,
      logical_height: ih,
      scale: 1.0,
      stamp: nil,
      tone: nil,
      tone_width: 128,
      tone_height: 128
    }

    {path, "image/png", %{x: 1.0, y: 1.0}, dims}
  end

  defp region_origin(%{"region" => %{"x" => x}}, :x) when is_number(x), do: x
  defp region_origin(%{"region" => %{"y" => y}}, :y) when is_number(y), do: y
  defp region_origin(_params, _key), do: 0

  defp logical_dims(%{"region" => %{"width" => w, "height" => h}}, _lw, _lh)
       when is_integer(w) and is_integer(h) and w > 0 and h > 0,
       do: {w, h}

  defp logical_dims(_params, lw, lh), do: {lw, lh}

  defp png_dimensions(path) do
    with {:ok, f} <- File.open(path, [:read, :binary]) do
      try do
        case IO.binread(f, 24) do
          <<0x89, "PNG\r\n", 0x1A, 0x0A, _len::32, "IHDR", w::32, h::32, _::binary>> ->
            {:ok, w, h}

          _ ->
            :error
        end
      after
        File.close(f)
      end
    end
  end
end
