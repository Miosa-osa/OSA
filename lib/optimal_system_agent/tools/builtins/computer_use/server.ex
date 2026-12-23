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
    # Guard rails: recent {action, args_hash, result_hash} tuples for doom-loop
    # detection, and a flag set when a mutating action ended with an uncertain
    # error (timeout/unavailable) that forces an observation before the next
    # mutation.
    action_history: [],
    needs_observe: false
  ]

  @read_only_actions ~w(screenshot get_tree snapshot list_apps list_windows
                        list_surfaces list_tabs cursor cursor_position
                        clipboard_get wait wait_for settle find)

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
      case policy_gate(action, params, state) do
        :ok ->
          {result, state} = dispatch(action, params, state)
          {result, state} = post_action_guards(action, params, result, state)
          {:reply, result, state}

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
    case state.adapter.screenshot(params) do
      {:ok, path} ->
        {path, media_type, coord_scale} = normalize_screenshot(state, path, params)
        state = %{state | coord_scale: coord_scale}

        case File.read(path) do
          {:ok, data} ->
            b64 = Base.encode64(data)
            {{:ok, {:image, %{media_type: media_type, data: b64, path: path}}}, bump_step(state)}

          {:error, _} ->
            {{:ok, "Screenshot saved to #{path} but could not read file"}, bump_step(state)}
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
    alias OptimalSystemAgent.Tools.Builtins.ComputerUse.Accessibility

    limit = clamp_int(params["limit"], 5, 1, 20)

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
        now = System.monotonic_time(:millisecond)

        state = %{
          state
          | last_tree: tree_text,
            tree_fetched_at: now,
            element_refs: refs,
            tree_scope: tree_scope(params)
        }

        matches = Accessibility.find_elements(parsed, query, role: params["role"], limit: limit)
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
  defp scale_point(x, y, %{coord_scale: %{x: sx, y: sy}})
       when is_number(x) and is_number(y) do
    if sx == 1.0 and sy == 1.0, do: {round(x), round(y)}, else: {round(x * sx), round(y * sy)}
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

    case Policy.review(to_string(action), params,
           target_name: name,
           target_role: role,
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
    {path, "image/png", %{x: 1.0, y: 1.0}}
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
            {out, "image/jpeg", %{x: lw / ow, y: lh / oh}}
          else
            {path, "image/png", %{x: 1.0, y: 1.0}}
          end

        _ ->
          {path, "image/png", %{x: 1.0, y: 1.0}}
      end
    else
      _ -> {path, "image/png", %{x: 1.0, y: 1.0}}
    end
  rescue
    _ -> {path, "image/png", %{x: 1.0, y: 1.0}}
  end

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
