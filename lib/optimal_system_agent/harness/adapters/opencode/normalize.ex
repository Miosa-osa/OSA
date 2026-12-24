defmodule OptimalSystemAgent.Harness.Adapters.OpenCode.Normalize do
  @moduledoc """
  OpenCode `/event` events -> protocol items, ported from Miosa Desktop's
  `adapters/opencode/normalize.ts`.

  OpenCode part ids are unique, so they are used as item ids. Parts of the
  person's own messages are skipped (the manager records the prompt itself).
  Tool calls to todo tools become the to-do list.
  """

  alias OptimalSystemAgent.Harness.Protocol

  @max_output 64 * 1024

  @permission_verb %{
    "bash" => "Run",
    "edit" => "Edit",
    "webfetch" => "Fetch",
    "external_directory" => "Use files outside the worktree:"
  }

  @todo_tools ~w(todowrite todo_write task_write plan_write update_plan)

  defmodule State do
    @moduledoc false
    defstruct turn_id: "", roles: %{}, streamed: MapSet.new()
  end

  def new, do: %State{}

  def begin_turn(%State{} = state, turn_id), do: %{state | turn_id: turn_id}

  @doc "The session id an event belongs to, wherever OpenCode put it."
  def event_session_id(event) do
    p = event["properties"] || %{}

    cond do
      is_binary(p["sessionID"]) -> p["sessionID"]
      is_binary(get_in(p, ["part", "sessionID"])) -> get_in(p, ["part", "sessionID"])
      is_binary(get_in(p, ["info", "sessionID"])) -> get_in(p, ["info", "sessionID"])
      true -> nil
    end
  end

  @doc "Process one OpenCode SSE event."
  def event(%State{} = state, event) when is_map(event) do
    props = event["properties"] || %{}

    case event["type"] do
      "message.updated" ->
        info = props["info"] || %{}

        if is_binary(info["id"]) and is_binary(info["role"]) do
          {[], %{state | roles: Map.put(state.roles, info["id"], info["role"])}}
        else
          {[], state}
        end

      "message.part.updated" ->
        part = props["part"] || %{}
        delta = props["delta"]

        if Map.get(state.roles, part["messageID"]) == "user" do
          {[], state}
        else
          part(state, part, delta)
        end

      "todo.updated" ->
        todos = if is_list(props["todos"]), do: props["todos"], else: []

        entries =
          todos
          |> Enum.map(fn t ->
            %{
              "id" => t["id"] || "",
              "title" => t["content"] || "",
              "status" => todo_status(t["status"])
            }
          end)

        {[emit(Protocol.todo_list("#{state.turn_id}/todo", entries))], state}

      "session.error" ->
        error = props["error"]

        if is_nil(error) or error["name"] == "MessageAbortedError" do
          {[], state}
        else
          {[emit(Protocol.error("#{state.turn_id}/error", error_text(error)))], state}
        end

      _ ->
        {[], state}
    end
  end

  def event(state, _), do: {[], state}

  @doc "What the approval card shows for a permission request."
  def approval_request(request) do
    permission = request["permission"] || "unknown"
    verb = Map.get(@permission_verb, permission, "Allow")
    patterns = if is_list(request["patterns"]), do: request["patterns"], else: []
    what = patterns |> Enum.reject(&(&1 == "*")) |> Enum.join(", ")

    %{
      tool_name: permission,
      summary: if(what != "", do: "#{verb} #{what}", else: "#{verb} (#{permission})"),
      input_preview: if(patterns != [], do: Enum.join(patterns, "\n"), else: nil)
    }
  end

  # ── Parts ─────────────────────────────────────────────────────────────

  defp part(state, %{"type" => "step-finish"} = part, _delta) do
    tokens = part["tokens"] || %{}
    input = tokens(tokens["input"])
    read = tokens(get_in(tokens, ["cache", "read"]))
    write = tokens(get_in(tokens, ["cache", "write"]))

    input_tokens =
      if Enum.all?([input, read, write], &is_nil/1) do
        nil
      else
        (input || 0) + (read || 0) + (write || 0)
      end

    output_tokens = tokens(tokens["output"])
    cost = part["cost"]
    cost_usd = if is_number(cost) and cost >= 0, do: cost * 1.0, else: nil

    if Enum.all?([input_tokens, output_tokens, cost_usd], &is_nil/1) do
      {[], state}
    else
      item =
        Protocol.notice("#{state.turn_id}/context", "Context usage", %{
          "usedTokens" => nil,
          "windowTokens" => nil,
          "inputTokens" => input_tokens,
          "outputTokens" => output_tokens,
          "costUsd" => cost_usd,
          "compactions" => nil
        })

      {[emit(item)], state}
    end
  end

  defp part(state, %{"type" => type} = part, delta) when type in ["text", "reasoning"] do
    if part["synthetic"] == true or part["ignored"] == true do
      {[], state}
    else
      done = get_in(part, ["time", "end"]) != nil
      id = part["id"]

      cond do
        MapSet.member?(state.streamed, id) and delta != nil and not done ->
          {[%{type: :delta, item_id: id, text: delta}], state}

        true ->
          state = %{state | streamed: MapSet.put(state.streamed, id)}
          text = part["text"] || ""

          item =
            if type == "text",
              do: Protocol.agent_message(id, text, not done),
              else: Protocol.reasoning(id, text)

          {[emit(item)], state}
      end
    end
  end

  defp part(state, %{"type" => "tool"} = part, _delta) do
    tool = part["tool"] || "tool"
    tool_state = part["state"]
    tool_lower = String.downcase(tool)

    cond do
      is_nil(tool_state) or tool == "todoread" ->
        {[], state}

      tool_lower in @todo_tools ->
        input = tool_state["input"] || %{}

        raw_list =
          cond do
            is_list(input["todos"]) -> input["todos"]
            is_list(input["tasks"]) -> input["tasks"]
            is_list(input["plan"]) -> input["plan"]
            true -> nil
          end

        if is_nil(raw_list) do
          {[], state}
        else
          entries =
            raw_list
            |> Enum.filter(&is_map/1)
            |> Enum.with_index()
            |> Enum.map(fn {t, i} ->
              %{
                "id" =>
                  if(is_binary(t["id"]) and t["id"] != "", do: t["id"], else: to_string(i + 1)),
                "title" => t["content"] || t["title"] || t["step"] || "",
                "status" => todo_status(t["status"] || "pending")
              }
              |> maybe_put("quotedAsk", t["quotedAsk"])
              |> maybe_put("doneWhen", t["doneWhen"])
            end)

          if entries != [] do
            {[emit(Protocol.todo_list("#{state.turn_id}/todo", entries))], state}
          else
            {[], state}
          end
        end

      true ->
        {[emit(tool_call(part["id"], tool, tool_state))], state}
    end
  end

  defp part(state, _part, _delta), do: {[], state}

  defp tool_call(id, tool, state) do
    input = state["input"] || %{}
    str = fn key -> if is_binary(input[key]), do: input[key], else: "" end

    status =
      case state["status"] do
        "completed" ->
          "done"

        "error" ->
          if Regex.match?(~r/abort/iu, state["error"] || ""), do: "stopped", else: "failed"

        _ ->
          "running"
      end

    duration_ms =
      case {get_in(state, ["time", "start"]), get_in(state, ["time", "end"])} do
        {s, e} when is_integer(s) and is_integer(e) -> e - s
        _ -> nil
      end

    output = state["output"] || state["error"] || ""

    text_content =
      if output != "", do: [Protocol.tool_content_text(tail(output, @max_output))], else: []

    call = fn verb, target, content ->
      Protocol.tool_call(id, verb, target, status, duration_ms, content)
    end

    case tool do
      "bash" ->
        command = str.("command")
        exit = get_in(state, ["metadata", "exit"])

        run =
          call.("Run", command, [
            Protocol.tool_content_terminal(
              command,
              tail(output, @max_output),
              if(is_number(exit), do: exit, else: nil),
              String.length(output) > @max_output
            )
          ])

        if is_number(exit) and exit != 0 and run["status"] == "done" do
          %{run | "status" => "failed"}
        else
          run
        end

      "edit" ->
        call.("Edit", str.("filePath"), [
          Protocol.tool_content_diff(str.("filePath"), str.("oldString"), str.("newString"))
        ])

      "write" ->
        call.("Write", str.("filePath"), [
          Protocol.tool_content_diff(str.("filePath"), "", str.("content"))
        ])

      "read" ->
        call.("Read", str.("filePath"), [])

      t when t in ["glob", "grep", "list"] ->
        target = if str.("pattern") != "", do: str.("pattern"), else: str.("path")
        call.("Search", target, text_content)

      "webfetch" ->
        call.("Fetch", str.("url"), [])

      "task" ->
        call.("Delegate", str.("description"), text_content)

      _ ->
        call.(tool, state["title"] || "", text_content)
    end
  end

  defp todo_status(status) do
    case status do
      "in_progress" -> "in-progress"
      "completed" -> "completed"
      "cancelled" -> "cancelled"
      _ -> "pending"
    end
  end

  defp error_text(error) do
    (is_map(error) && get_in(error, ["data", "message"])) || (is_map(error) && error["name"]) ||
      "OpenCode reported an error"
  end

  defp tokens(v) when is_integer(v) and v >= 0, do: v
  defp tokens(_), do: nil

  defp maybe_put(map, _key, value) when not is_binary(value), do: map
  defp maybe_put(map, key, value), do: if(value != "", do: Map.put(map, key, value), else: map)

  defp tail(value, max) do
    if String.length(value) > max, do: String.slice(value, -max, max), else: value
  end

  defp emit(item), do: %{type: :item, item: item}
end
