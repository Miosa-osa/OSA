defmodule OptimalSystemAgent.Harness.Adapters.Codex.Normalize do
  @moduledoc """
  Codex app-server notifications -> protocol items, ported from Miosa
  Desktop's `adapters/codex/normalize.ts`.

  Codex item ids are only unique within a thread's turn, so item ids are
  prefixed with the runner's turn id. `userMessage` items are skipped: the
  session manager records the person's prompt itself.
  """

  alias OptimalSystemAgent.Harness.Protocol

  @max_output 64 * 1024
  @todo_tools ~w(update_plan todo_write TodoWrite task_write plan_write)

  defmodule State do
    @moduledoc false
    defstruct turn_id: "",
              file_changes: %{},
              delegations: %{},
              pending_agent_messages: MapSet.new(),
              pending_agent_text: %{},
              emitted_agent_messages: MapSet.new(),
              streamed_agent_text: %{}
  end

  def new, do: %State{}

  def begin_turn(%State{} = state, turn_id) do
    %{
      state
      | turn_id: turn_id,
        pending_agent_messages: MapSet.new(),
        pending_agent_text: %{},
        emitted_agent_messages: MapSet.new(),
        streamed_agent_text: %{}
    }
  end

  def turn_id(%State{turn_id: id}), do: id

  def notification(%State{} = state, method, params) do
    case method do
      "thread/tokenUsage/updated" ->
        token_usage = params["tokenUsage"] || %{}
        last = token_usage["last"] || %{}
        input = tokens(last["inputTokens"])
        output = tokens(last["outputTokens"])
        window = tokens(token_usage["modelContextWindow"])

        if Enum.all?([input, output, window], &is_nil/1) do
          {[], state}
        else
          item =
            Protocol.notice("#{state.turn_id}/context", "Context usage", %{
              "usedTokens" => nil,
              "windowTokens" => window,
              "inputTokens" => input,
              "outputTokens" => output,
              "costUsd" => nil,
              "compactions" => nil
            })

          {[emit(item)], state}
        end

      m when m in ["item/started", "item/completed"] ->
        item_event(state, params["item"] || %{}, m == "item/completed")

      "item/agentMessage/delta" ->
        agent_message_delta(state, params["itemId"], params["delta"])

      "item/reasoning/summaryTextDelta" ->
        {[%{type: :delta, item_id: id(state, params["itemId"]), text: params["delta"] || ""}],
         state}

      "turn/plan/updated" ->
        plan = if is_list(params["plan"]), do: params["plan"], else: []

        entries =
          plan
          |> Enum.with_index()
          |> Enum.map(fn {step, i} ->
            %{
              "id" => to_string(i),
              "title" => step["step"] || "",
              "status" =>
                if(step["status"] == "inProgress",
                  do: "in-progress",
                  else: step["status"] || "pending"
                )
            }
          end)

        {[emit(Protocol.todo_list("#{state.turn_id}/plan", entries))], state}

      "error" ->
        if params["willRetry"] == true do
          {[], state}
        else
          {[emit(Protocol.error("#{state.turn_id}/error", error_text(params["error"] || %{})))],
           state}
        end

      _ ->
        {[], state}
    end
  end

  @doc "How a completed Codex turn ended."
  def outcome(turn) when is_map(turn) do
    error = if is_map(turn["error"]), do: error_text(turn["error"]), else: nil

    case turn["status"] do
      "completed" -> %{status: :completed, error: nil}
      "interrupted" -> %{status: :cancelled, error: error}
      _ -> %{status: :failed, error: error || "Codex ended the turn without saying why"}
    end
  end

  def outcome(_), do: %{status: :failed, error: "Codex ended the turn without saying why"}

  @doc "What the approval card shows for a command or a file change."
  def approval_request("item/commandExecution/requestApproval", params, _state) do
    command = params["command"]

    %{
      tool_name: "commandExecution",
      summary: if(command, do: "Run #{command}", else: "Run a command"),
      input_preview:
        if(command,
          do: "#{if(params["cwd"], do: params["cwd"] <> " ", else: "")}$ #{command}",
          else: params["reason"]
        )
    }
  end

  def approval_request("item/fileChange/requestApproval", params, state) do
    files = Map.get(state.file_changes, params["itemId"], [])

    %{
      tool_name: "fileChange",
      summary: if(files != [], do: "Edit #{Enum.join(files, ", ")}", else: "Edit files"),
      input_preview:
        cond do
          files != [] -> Enum.join(files, "\n")
          params["grantRoot"] -> "Write access to #{params["grantRoot"]}"
          true -> params["reason"]
        end
    }
  end

  def approval_request("item/mcpToolCall/requestApproval", params, _state) do
    server = params["server"] || params["serverName"] || ""
    tool = params["tool"] || params["toolName"] || "tool"

    %{
      tool_name: if(server != "", do: "mcp__#{server}__#{tool}", else: tool),
      summary: if(server != "", do: "Run #{tool} on #{server}", else: "Run #{tool}"),
      input_preview: params |> Jason.encode!() |> String.slice(0, 200)
    }
  end

  def approval_request("request_user_input", params, _state) do
    preview = params |> Jason.encode!() |> String.slice(0, 2000)

    %{
      tool_name: "request_user_input",
      summary: "Codex has questions for you",
      input_preview: "```miosa-decisions\n#{preview}\n```"
    }
  end

  def approval_request(method, params, _state) do
    %{
      tool_name: to_string(method),
      summary: "Run #{method}",
      input_preview:
        if(is_map(params), do: params |> Jason.encode!() |> String.slice(0, 200), else: nil)
    }
  end

  # ── Items ─────────────────────────────────────────────────────────────

  defp item_event(state, item, completed) do
    id = id(state, item["id"])

    case item["type"] do
      "agentMessage" ->
        agent_message(state, id, item["text"] || "", completed)

      "reasoning" ->
        parts =
          case item["summary"] do
            list when is_list(list) and list != [] -> list
            _ -> if is_list(item["content"]), do: item["content"], else: []
          end

        text = Enum.join(parts, "\n\n")
        {[emit(Protocol.reasoning(id, text))], state}

      "plan" ->
        if completed,
          do: {[emit(Protocol.plan(id, item["text"] || ""))], state},
          else: {[], state}

      "commandExecution" ->
        command = item["command"] || ""
        output = item["aggregatedOutput"] || ""
        truncated = String.length(output) > @max_output
        clipped = tail(output, @max_output)

        tool =
          Protocol.tool_call(
            id,
            "Run",
            command,
            tool_status(item["status"], item["exitCode"]),
            item["durationMs"],
            [Protocol.tool_content_terminal(command, clipped, item["exitCode"], truncated)]
          )

        {[emit(tool)], state}

      "fileChange" ->
        changes = if is_list(item["changes"]), do: item["changes"], else: []
        paths = Enum.map(changes, & &1["path"])
        state = %{state | file_changes: Map.put(state.file_changes, item["id"], paths)}

        content =
          Enum.map(changes, fn c ->
            Protocol.tool_content_text("#{c["path"]}\n#{c["diff"]}")
          end)

        tool =
          Protocol.tool_call(
            id,
            "Edit",
            Enum.join(paths, ", "),
            tool_status(item["status"], nil),
            nil,
            content
          )

        {[emit(tool)], state}

      "mcpToolCall" ->
        text =
          cond do
            is_map(item["error"]) and is_binary(item["error"]["message"]) ->
              item["error"]["message"]

            is_map(item["result"]) and is_list(item["result"]["content"]) ->
              mcp_text(item["result"]["content"])

            true ->
              ""
          end

        tool =
          Protocol.tool_call(
            id,
            "Call",
            "#{item["server"]}/#{item["tool"]}",
            tool_status(item["status"], nil),
            item["durationMs"],
            if(text != "", do: [Protocol.tool_content_text(text)], else: [])
          )

        {[emit(tool)], state}

      "dynamicToolCall" ->
        if item["tool"] in @todo_tools do
          entries = parse_todo_entries(item["arguments"])

          if entries != [] do
            {[emit(Protocol.todo_list("#{state.turn_id}/plan", entries))], state}
          else
            dynamic_tool(state, id, item)
          end
        else
          dynamic_tool(state, id, item)
        end

      "collabAgentToolCall" ->
        delegate(state, item)

      "webSearch" ->
        tool =
          Protocol.tool_call(
            id,
            "Search",
            item["query"] || "",
            if(completed, do: "done", else: "running"),
            nil,
            []
          )

        {[emit(tool)], state}

      "imageView" ->
        tool =
          Protocol.tool_call(
            id,
            "View",
            item["path"] || "",
            if(completed, do: "done", else: "running"),
            nil,
            []
          )

        {[emit(tool)], state}

      "contextCompaction" ->
        if completed do
          {[emit(Protocol.notice(id, "Context compacted"))], state}
        else
          {[], state}
        end

      _ ->
        {[], state}
    end
  end

  defp dynamic_tool(state, id, item) do
    text =
      (item["contentItems"] || [])
      |> Enum.map(fn c -> c["text"] || "" end)
      |> Enum.join()

    tool =
      Protocol.tool_call(
        id,
        "Call",
        item["tool"] || "",
        tool_status(item["status"], nil),
        item["durationMs"],
        if(text != "", do: [Protocol.tool_content_text(text)], else: [])
      )

    {[emit(tool)], state}
  end

  defp agent_message(state, id, text, completed) do
    if not completed do
      if String.trim(text) == "" do
        state = %{
          state
          | pending_agent_messages: MapSet.put(state.pending_agent_messages, id),
            pending_agent_text:
              if(text != "",
                do: Map.update(state.pending_agent_text, id, text, &(&1 <> text)),
                else: state.pending_agent_text
              )
        }

        {[], state}
      else
        state = %{
          state
          | pending_agent_messages: MapSet.delete(state.pending_agent_messages, id),
            pending_agent_text: Map.delete(state.pending_agent_text, id),
            emitted_agent_messages: MapSet.put(state.emitted_agent_messages, id),
            streamed_agent_text: Map.put(state.streamed_agent_text, id, text)
        }

        {[emit(Protocol.agent_message(id, text, true))], state}
      end
    else
      already = MapSet.member?(state.emitted_agent_messages, id)
      streamed = Map.get(state.streamed_agent_text, id, "")

      state = %{
        state
        | pending_agent_messages: MapSet.delete(state.pending_agent_messages, id),
          pending_agent_text: Map.delete(state.pending_agent_text, id),
          emitted_agent_messages: MapSet.delete(state.emitted_agent_messages, id),
          streamed_agent_text: Map.delete(state.streamed_agent_text, id)
      }

      final = if String.trim(text) != "", do: text, else: streamed

      if String.trim(final) == "" do
        if already, do: {[emit(Protocol.agent_message(id, "", false))], state}, else: {[], state}
      else
        {[emit(Protocol.agent_message(id, final, false))], state}
      end
    end
  end

  defp agent_message_delta(state, _codex_item_id, delta) when delta in [nil, ""], do: {[], state}

  defp agent_message_delta(state, codex_item_id, delta) do
    id = id(state, codex_item_id)

    if MapSet.member?(state.emitted_agent_messages, id) do
      state = %{
        state
        | streamed_agent_text: Map.update(state.streamed_agent_text, id, delta, &(&1 <> delta))
      }

      {[%{type: :delta, item_id: id, text: delta}], state}
    else
      buffered = Map.get(state.pending_agent_text, id, "") <> delta

      if String.trim(buffered) == "" do
        state = %{
          state
          | pending_agent_messages: MapSet.put(state.pending_agent_messages, id),
            pending_agent_text: Map.put(state.pending_agent_text, id, buffered)
        }

        {[], state}
      else
        state = %{
          state
          | pending_agent_messages: MapSet.delete(state.pending_agent_messages, id),
            pending_agent_text: Map.delete(state.pending_agent_text, id),
            emitted_agent_messages: MapSet.put(state.emitted_agent_messages, id),
            streamed_agent_text: Map.put(state.streamed_agent_text, id, buffered)
        }

        {[
           emit(Protocol.agent_message(id, "", true)),
           %{type: :delta, item_id: id, text: buffered}
         ], state}
      end
    end
  end

  defp delegate(state, item) do
    spawned = item["tool"] == "spawnAgent"
    states = if is_map(item["agentsStates"]), do: item["agentsStates"], else: %{}
    workers = Enum.uniq((item["receiverThreadIds"] || []) ++ Map.keys(states))

    {events, state} =
      Enum.reduce(workers, {[], state}, fn worker, {events, st} ->
        prior = Map.get(st.delegations, worker)
        reported = Map.get(states, worker)

        if (not spawned and is_nil(reported)) or
             ((prior && prior["status"] == "done") and item["tool"] == "closeAgent") do
          {events, st}
        else
          raw_status =
            if is_map(reported),
              do: reported["status"],
              else: if(item["status"] == "failed", do: "errored", else: "running")

          status = delegated_status(raw_status)

          if is_nil(status) do
            {events, st}
          else
            target =
              (prior && prior["target"]) ||
                if(spawned and is_binary(item["prompt"]) and String.trim(item["prompt"]) != "",
                  do: String.trim(item["prompt"]),
                  else: ""
                ) ||
                "Delegated task"

            message = if is_map(reported), do: reported["message"], else: nil

            content =
              if is_binary(message) and message != "" do
                [Protocol.tool_content_text(String.slice(message, 0, @max_output))]
              else
                (prior && prior["content"]) || []
              end

            action =
              Protocol.tool_call(
                "delegate:codex:#{worker}",
                "Delegated",
                String.slice(target, 0, 480),
                status,
                nil,
                content
              )

            st = %{st | delegations: Map.put(st.delegations, worker, action)}
            {events ++ [emit(action)], st}
          end
        end
      end)

    {events, state}
  end

  defp delegated_status(status) do
    case status do
      s when s in ["pendingInit", "running"] -> "running"
      "completed" -> "done"
      s when s in ["errored", "notFound"] -> "failed"
      s when s in ["interrupted", "shutdown"] -> "stopped"
      _ -> nil
    end
  end

  defp tool_status(status, exit_code) do
    case status do
      "inProgress" -> "running"
      "completed" -> if(is_integer(exit_code) and exit_code != 0, do: "failed", else: "done")
      "failed" -> "failed"
      "declined" -> "stopped"
      _ -> "running"
    end
  end

  defp parse_todo_entries(args) when is_map(args) do
    raw =
      cond do
        is_list(args["plan"]) -> args["plan"]
        is_list(args["todos"]) -> args["todos"]
        is_list(args["tasks"]) -> args["tasks"]
        true -> []
      end

    raw
    |> Enum.with_index()
    |> Enum.flat_map(fn {item, i} ->
      if is_map(item) do
        title = to_string(item["step"] || item["content"] || item["title"] || "") |> String.trim()

        if title == "" do
          []
        else
          raw_status =
            to_string(item["status"] || "pending") |> String.trim() |> String.downcase()

          status =
            case raw_status do
              s when s in ["completed", "done"] -> "completed"
              s when s in ["inprogress", "in_progress", "in-progress"] -> "in-progress"
              s when s in ["cancelled", "canceled"] -> "cancelled"
              _ -> "pending"
            end

          entry = %{
            "id" =>
              if(is_binary(item["id"]) and String.trim(item["id"]) != "",
                do: String.trim(item["id"]),
                else: to_string(i)
              ),
            "title" => title,
            "content" => title,
            "status" => status
          }

          entry =
            entry
            |> maybe_put("quotedAsk", item["quotedAsk"])
            |> maybe_put("doneWhen", item["doneWhen"])
            |> maybe_put("ownerAgent", item["ownerAgent"])

          [entry]
        end
      else
        []
      end
    end)
  end

  defp parse_todo_entries(_), do: []

  defp maybe_put(map, _key, value) when not is_binary(value), do: map

  defp maybe_put(map, key, value) do
    if String.trim(value) != "", do: Map.put(map, key, String.trim(value)), else: map
  end

  defp error_text(error) do
    message = error["message"] || "Codex reported an error"
    details = error["additionalDetails"]
    if is_binary(details) and details != "", do: "#{message}\n#{details}", else: message
  end

  defp mcp_text(content) do
    content
    |> Enum.map(fn
      %{"text" => text} when is_binary(text) -> text
      _ -> ""
    end)
    |> Enum.join()
  end

  defp id(state, codex_item_id), do: "#{state.turn_id}/#{codex_item_id}"

  defp emit(item), do: %{type: :item, item: item}

  defp tokens(v) when is_integer(v) and v >= 0, do: v
  defp tokens(_), do: nil

  defp tail(value, max) do
    if String.length(value) > max do
      String.slice(value, -max, max)
    else
      value
    end
  end
end
