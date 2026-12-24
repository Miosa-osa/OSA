defmodule OptimalSystemAgent.Harness.Adapters.Claude.Normalize do
  @moduledoc """
  Claude Agent SDK / Claude Code `stream-json` messages -> protocol items,
  ported from Miosa Desktop's `adapters/claude/normalize.ts`.

  Text and thinking stream as items plus deltas (from `stream_event`s) and are
  re-sent whole when the block ends; tool calls become `tool_call` items
  updated by their results; `TodoWrite`/`task_write` becomes a `todo_list` and
  `ExitPlanMode` a `plan`; `result` yields a context-usage notice.
  """

  alias OptimalSystemAgent.Harness.Protocol

  @max_output 16 * 1024

  defmodule State do
    @moduledoc false
    defstruct message: nil,
              streamed: MapSet.new(),
              blocks: %{},
              tools: %{},
              agent_tasks: %{},
              task_by_tool: %{},
              held: nil,
              now: nil
  end

  def new(opts \\ []) do
    now = Keyword.get(opts, :now, fn -> System.system_time(:millisecond) end)
    %State{now: now}
  end

  @doc "How a tool call reads in the transcript and on an approval card."
  def describe_tool(name, input) when is_binary(name) and is_map(input) do
    field = fn key -> str(input[key]) end

    case name do
      "Bash" ->
        {"Ran", field.("command")}

      "Read" ->
        {"Read", field.("file_path")}

      "Write" ->
        {"Wrote", field.("file_path")}

      "Edit" ->
        {"Edited", field.("file_path")}

      "MultiEdit" ->
        {"Edited", field.("file_path")}

      "NotebookEdit" ->
        {"Edited", field.("notebook_path")}

      "Glob" ->
        {"Listed", field.("pattern")}

      "Grep" ->
        {"Searched", field.("pattern")}

      "WebFetch" ->
        {"Fetched", field.("url")}

      "WebSearch" ->
        {"Searched the web", field.("query")}

      "Skill" ->
        {"Used skill", field.("skill")}

      "Task" ->
        {"Delegated", field.("description")}

      "Agent" ->
        {"Delegated", field.("description")}

      _ ->
        case Regex.run(~r/^mcp__(.+?)__(.+)$/u, name) do
          [_, server, tool] -> {tool, server}
          _ -> {name, ""}
        end
    end
  end

  def describe_tool(name, _input), do: {to_string(name), ""}

  @doc "Process one decoded Claude stream-json message."
  def handle(%State{} = state, message) when is_map(message) do
    if truthy(message["parent_tool_use_id"]) do
      {[], state}
    else
      case message["type"] do
        "system" -> system(state, message)
        "stream_event" -> stream(state, message["event"])
        "assistant" -> assistant(state, message)
        "user" -> user(state, message["message"])
        "result" -> usage(state, message)
        _ -> {[], state}
      end
    end
  end

  def handle(state, _), do: {[], state}

  defp system(state, %{"subtype" => "init", "session_id" => sid}) when is_binary(sid) do
    {[%{type: :native_session, native_session_id: sid}], state}
  end

  defp system(state, message), do: agent_task(state, message)

  defp agent_task(state, message) do
    id = str(message["task_id"])
    run_id = str(message["run_id"])

    cond do
      id == "" or message["ambient"] == true or message["skip_transcript"] == true ->
        {[], state}

      message["subtype"] == "task_started" ->
        if message["task_type"] not in ["local_agent", nil] or truthy(message["subagent_type"]) do
          held = Map.get(state.agent_tasks, id)

          if held && run_id != "" && held.run_id == run_id do
            {[], state}
          else
            tool_id = str(message["tool_use_id"])
            call = Map.get(state.tools, tool_id)

            item =
              Protocol.tool_call(
                (held && held.item["id"]) ||
                  if(tool_id != "", do: tool_id, else: "delegate:claude:#{id}"),
                "Delegated",
                if(str(message["description"]) != "",
                  do: str(message["description"]),
                  else: (call && call.item["target"]) || "Delegated task"
                ),
                "running",
                nil,
                []
              )

            task = %{
              item: item,
              background: message["is_backgrounded"] == true,
              run_id: run_id,
              started_at: state.now.()
            }

            state = %{
              state
              | agent_tasks: Map.put(state.agent_tasks, id, task),
                task_by_tool:
                  if(tool_id != "",
                    do: Map.put(state.task_by_tool, tool_id, id),
                    else: state.task_by_tool
                  )
            }

            {[%{type: :item, item: item}], state}
          end
        else
          {[], state}
        end

      true ->
        held = Map.get(state.agent_tasks, id)

        cond do
          is_nil(held) or (held.run_id != "" and run_id != "" and held.run_id != run_id) ->
            {[], state}

          message["subtype"] == "task_updated" ->
            patch = message["patch"]

            state =
              if is_map(patch) and patch["is_backgrounded"] == true do
                %{
                  state
                  | agent_tasks:
                      Map.update!(state.agent_tasks, id, fn task ->
                        %{task | background: true}
                      end)
                }
              else
                state
              end

            {[], state}

          true ->
            summary = str(message["summary"])

            status =
              cond do
                message["subtype"] == "task_progress" and held.item["status"] == "running" and
                    summary != "" ->
                  "running"

                message["subtype"] == "task_notification" ->
                  case str(message["status"]) do
                    "completed" -> "done"
                    "failed" -> "failed"
                    "stopped" -> "stopped"
                    _ -> nil
                  end

                true ->
                  nil
              end

            if is_nil(status) do
              {[], state}
            else
              item = %{
                held.item
                | "status" => status,
                  "durationMs" =>
                    if(status == "running", do: nil, else: state.now.() - held.started_at),
                  "content" =>
                    if(summary != "",
                      do: [Protocol.tool_content_text(clip(summary))],
                      else: held.item["content"]
                    )
              }

              state = %{
                state
                | agent_tasks:
                    Map.update!(state.agent_tasks, id, fn task -> %{task | item: item} end)
              }

              {[%{type: :item, item: item}], state}
            end
        end
    end
  end

  defp usage(state, result) do
    usage = if is_map(result["usage"]), do: result["usage"], else: %{}
    uncached = tokens(usage["input_tokens"])
    cached = tokens(usage["cache_read_input_tokens"])
    cached_write = tokens(usage["cache_creation_input_tokens"])

    input_tokens =
      if Enum.all?([uncached, cached, cached_write], &is_nil/1) do
        nil
      else
        (uncached || 0) + (cached || 0) + (cached_write || 0)
      end

    output_tokens = tokens(usage["output_tokens"])

    window_tokens =
      case result["modelUsage"] do
        models when is_map(models) and map_size(models) == 1 ->
          [_] = Map.values(models)
          model = Map.values(models) |> hd()
          if is_map(model), do: tokens(model["contextWindow"]), else: nil

        _ ->
          nil
      end

    cost = result["total_cost_usd"]

    cost_usd =
      if is_number(cost) and cost >= 0, do: cost * 1.0, else: nil

    if Enum.all?([input_tokens, output_tokens, window_tokens, cost_usd], &is_nil/1) do
      {[], state}
    else
      item =
        Protocol.notice(
          "claude-context/#{if str(result["uuid"]) != "", do: str(result["uuid"]), else: state.now.()}",
          "Context usage",
          %{
            "usedTokens" => state.held,
            "windowTokens" => window_tokens,
            "inputTokens" => input_tokens,
            "outputTokens" => output_tokens,
            "costUsd" => cost_usd,
            "compactions" => nil
          }
        )

      {[%{type: :item, item: item}], state}
    end
  end

  defp stream(state, %{} = event) do
    index = if is_integer(event["index"]), do: event["index"], else: -1

    case event["type"] do
      "message_start" ->
        id = if is_map(event["message"]), do: str(event["message"]["id"]), else: ""

        state = %{
          state
          | message: if(id != "", do: id, else: nil),
            streamed: if(id != "", do: MapSet.put(state.streamed, id), else: state.streamed),
            blocks: %{}
        }

        {[], state}

      "content_block_start" ->
        block = if is_map(event["content_block"]), do: event["content_block"], else: %{}

        kind =
          case block["type"] do
            "text" -> "agent_message"
            "thinking" -> "reasoning"
            _ -> nil
          end

        if is_nil(kind) or is_nil(state.message) do
          {[], state}
        else
          id = "#{state.message}:#{index}"

          item =
            if kind == "agent_message",
              do: Protocol.agent_message(id, "", true),
              else: Protocol.reasoning(id, "")

          state = %{state | blocks: Map.put(state.blocks, index, %{id: id, kind: kind, text: ""})}
          {[%{type: :item, item: item}], state}
        end

      "content_block_delta" ->
        open = Map.get(state.blocks, index)
        delta = if is_map(event["delta"]), do: event["delta"], else: %{}
        piece = str(delta[if(delta["type"] == "thinking_delta", do: "thinking", else: "text")])

        if is_nil(open) or piece == "" do
          {[], state}
        else
          blocks = Map.put(state.blocks, index, %{open | text: open.text <> piece})
          state = %{state | blocks: blocks}
          {[%{type: :delta, item_id: open.id, text: piece}], state}
        end

      "content_block_stop" ->
        case Map.get(state.blocks, index) do
          nil ->
            {[], state}

          open ->
            item = text_item(open.kind, open.id, open.text)
            state = %{state | blocks: Map.delete(state.blocks, index)}
            {[%{type: :item, item: item}], state}
        end

      _ ->
        {[], state}
    end
  end

  defp stream(state, _), do: {[], state}

  defp text_item("agent_message", id, text), do: Protocol.agent_message(id, text, false)
  defp text_item("reasoning", id, text), do: Protocol.reasoning(id, text)

  defp assistant(state, message) do
    body = if is_map(message["message"]), do: message["message"], else: %{}
    message_id = str(body["id"])
    content = if is_list(body["content"]), do: body["content"], else: []
    state = %{state | held: held_tokens(body) || state.held}

    error_events =
      if is_binary(message["error"]) do
        [
          %{
            type: :item,
            item:
              Protocol.error(
                "#{if message_id != "", do: message_id, else: state.now.()}:error",
                error_text(message["error"])
              )
          }
        ]
      else
        []
      end

    {events, state} =
      content
      |> Enum.with_index()
      |> Enum.reduce({error_events, state}, fn {block, index}, {events, st} ->
        if not is_map(block) do
          {events, st}
        else
          {text_events, st} = assistant_text_block(st, block, message_id, index)
          {tool_events, st} = assistant_tool_block(st, block)
          {events ++ text_events ++ tool_events, st}
        end
      end)

    {events, state}
  end

  defp assistant_text_block(state, block, message_id, index) do
    cond do
      block["type"] in ["text", "thinking"] and not MapSet.member?(state.streamed, message_id) ->
        key = if block["type"] == "text", do: "text", else: "thinking"
        value = str(block[key])
        kind = if block["type"] == "text", do: "agent_message", else: "reasoning"

        if value != "" do
          item = text_item(kind, "#{message_id}:#{index}", value)
          {[%{type: :item, item: item}], state}
        else
          {[], state}
        end

      true ->
        {[], state}
    end
  end

  defp assistant_tool_block(state, %{"type" => "tool_use"} = block) do
    id = str(block["id"])
    name = str(block["name"])
    input = if is_map(block["input"]), do: block["input"], else: %{}

    cond do
      id == "" ->
        {[], state}

      name in ["TodoWrite", "todo_write", "task_write", "plan_write", "update_plan"] ->
        raw_list =
          cond do
            is_list(input["todos"]) -> input["todos"]
            is_list(input["tasks"]) -> input["tasks"]
            is_list(input["plan"]) -> input["plan"]
            is_list(input["entries"]) -> input["entries"]
            true -> []
          end

        entries =
          raw_list
          |> Enum.filter(&is_map/1)
          |> Enum.with_index()
          |> Enum.map(fn {todo, i} ->
            title =
              (str(todo["content"]) != "" and str(todo["content"])) ||
                (str(todo["title"]) != "" and str(todo["title"])) ||
                (str(todo["step"]) != "" and str(todo["step"])) ||
                str(todo["activeForm"])

            base = %{
              "id" => if(str(todo["id"]) != "", do: str(todo["id"]), else: to_string(i + 1)),
              "title" => title,
              "status" => todo_status(str(todo["status"]))
            }

            base
            |> maybe_put("quotedAsk", str(todo["quotedAsk"]))
            |> maybe_put("doneWhen", str(todo["doneWhen"]))
            |> maybe_put("ownerAgent", str(todo["ownerAgent"]))
            |> maybe_put("progressNote", str(todo["progressNote"]))
          end)

        {[%{type: :item, item: Protocol.todo_list(id, entries)}], state}

      name == "ExitPlanMode" ->
        {[%{type: :item, item: Protocol.plan(id, str(input["plan"]))}], state}

      true ->
        {verb, target} = describe_tool(name, input)
        item = Protocol.tool_call(id, verb, target, "running", nil, [])
        tool = %{item: item, name: name, input: input, started_at: state.now.()}
        state = %{state | tools: Map.put(state.tools, id, tool)}
        {[%{type: :item, item: item}], state}
    end
  end

  defp assistant_tool_block(state, _), do: {[], state}

  defp user(state, body) do
    content = if is_map(body) and is_list(body["content"]), do: body["content"], else: []

    {events, state} =
      Enum.reduce(content, {[], state}, fn block, {events, st} ->
        if is_map(block) and block["type"] == "tool_result" do
          tool_id = str(block["tool_use_id"])

          case Map.get(st.tools, tool_id) do
            nil ->
              {events, st}

            tool ->
              failed = block["is_error"] == true
              task_id = Map.get(st.task_by_tool, tool.item["id"], "")
              task = Map.get(st.agent_tasks, task_id)

              if task && task.background && not failed do
                {events, st}
              else
                item = %{
                  tool.item
                  | "status" => if(failed, do: "failed", else: "done"),
                    "durationMs" => st.now.() - tool.started_at,
                    "content" =>
                      tool_content(tool.name, tool.input, result_text(block["content"]), failed)
                }

                st = %{st | tools: Map.delete(st.tools, tool_id)}

                st =
                  if task do
                    %{
                      st
                      | agent_tasks:
                          Map.update!(st.agent_tasks, task_id, fn t -> %{t | item: item} end)
                    }
                  else
                    st
                  end

                {events ++ [%{type: :item, item: item}], st}
              end
          end
        else
          {events, st}
        end
      end)

    {events, state}
  end

  @doc "Tool calls still running when a turn ends; marked stopped."
  def stop_open_tools(%State{} = state) do
    events =
      state.tools
      |> Enum.reject(fn {id, _tool} ->
        task = Map.get(state.agent_tasks, Map.get(state.task_by_tool, id, ""))
        task && task.background
      end)
      |> Enum.map(fn {_id, tool} ->
        %{
          type: :item,
          item: %{
            tool.item
            | "status" => "stopped",
              "durationMs" => state.now.() - tool.started_at
          }
        }
      end)

    {events, %{state | tools: %{}}}
  end

  defp tool_content("Bash", input, output, _failed) do
    _ = output
    {value, truncated} = clip_tuple(output)

    [
      Protocol.tool_content_terminal(str(input["command"]), value, nil, truncated)
    ]
  end

  defp tool_content(name, input, _output, false) when name in ["Edit", "Write"] do
    [
      Protocol.tool_content_diff(
        str(input["file_path"]),
        if(name == "Edit", do: str(input["old_string"]), else: ""),
        if(name == "Edit", do: str(input["new_string"]), else: str(input["content"]))
      )
    ]
  end

  defp tool_content(_name, _input, output, _failed) do
    if output != "", do: [Protocol.tool_content_text(elem(clip_tuple(output), 0))], else: []
  end

  defp result_text(content) when is_binary(content), do: content

  defp result_text(content) when is_list(content) do
    content
    |> Enum.map(fn block ->
      if is_map(block) and block["type"] == "text", do: str(block["text"]), else: ""
    end)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n")
  end

  defp result_text(_), do: ""

  defp clip(value) when is_binary(value), do: elem(clip_tuple(value), 0)

  defp clip_tuple(value) when is_binary(value) do
    if String.length(value) > @max_output do
      {String.slice(value, 0, @max_output) <> "\n…", true}
    else
      {value, false}
    end
  end

  defp held_tokens(body) do
    usage = if is_map(body["usage"]), do: body["usage"], else: nil

    if usage do
      parts =
        [
          usage["input_tokens"],
          usage["cache_read_input_tokens"],
          usage["cache_creation_input_tokens"]
        ]
        |> Enum.filter(&(is_integer(&1) and &1 >= 0))

      if parts == [], do: nil, else: Enum.sum(parts)
    else
      nil
    end
  end

  @error_text %{
    "authentication_failed" =>
      "Claude Code is not signed in. Run `claude` in a terminal and log in.",
    "billing_error" => "Claude Code reported a billing problem with this account.",
    "rate_limit" => "Claude Code hit a usage limit. Try again later.",
    "overloaded" => "Claude is overloaded right now. Try again shortly."
  }

  def error_text(code) when is_binary(code) do
    Map.get(@error_text, code, "Claude Code reported an error: #{code}.")
  end

  defp todo_status(status) do
    case status do
      s when s in ["completed", "done"] -> "completed"
      s when s in ["in-progress", "in_progress", "inProgress"] -> "in-progress"
      s when s in ["cancelled", "canceled"] -> "cancelled"
      _ -> "pending"
    end
  end

  defp tokens(v) when is_integer(v) and v >= 0, do: v
  defp tokens(_), do: nil

  defp str(v) when is_binary(v), do: v
  defp str(_), do: ""

  defp truthy(v), do: v not in [nil, false, ""]

  defp maybe_put(map, _key, ""), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
