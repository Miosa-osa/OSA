defmodule OptimalSystemAgent.Harness.Protocol do
  @moduledoc """
  Miosa Desktop runner protocol shapes (ported from `packages/protocol`):
  Session -> Turn -> Items with a `{epoch, seq}` journal cursor.

  Structs are JSON-ready through `to_map/1`; items are AgentItem-like maps with
  string keys matching the runner's wire format (`kind`, `id`, `text`,
  `streaming`, `verb`, `target`, `status`, `durationMs`, `content`, ...).
  """

  defmodule Cursor do
    @moduledoc "A position in a session's journal: `epoch` changes on rebuild, `seq` counts within it."
    @enforce_keys [:epoch, :seq]
    defstruct epoch: 1, seq: 0

    def new(epoch \\ 1, seq \\ 0), do: %__MODULE__{epoch: epoch, seq: seq}

    def to_map(%__MODULE__{epoch: e, seq: s}), do: %{"epoch" => e, "seq" => s}

    def from_map(%{"epoch" => e, "seq" => s}) when is_integer(e) and is_integer(s),
      do: %__MODULE__{epoch: e, seq: s}

    def from_map(%{epoch: e, seq: s}) when is_integer(e) and is_integer(s),
      do: %__MODULE__{epoch: e, seq: s}

    def from_map(_), do: nil
  end

  defmodule Turn do
    @moduledoc "One turn of a harness session."
    @enforce_keys [:turn_id, :status, :started_at]
    defstruct turn_id: nil, status: "running", started_at: 0, ended_at: nil, error: nil

    @statuses ~w(running waiting completed failed cancelled)

    def to_map(%__MODULE__{} = t) do
      %{
        "turnId" => t.turn_id,
        "status" => t.status,
        "startedAt" => t.started_at,
        "endedAt" => t.ended_at,
        "error" => t.error
      }
    end

    def from_map(%{} = m) do
      status = m["status"] || m[:status] || "running"

      %__MODULE__{
        turn_id: m["turnId"] || m[:turn_id],
        status: if(status in @statuses, do: status, else: "running"),
        started_at: m["startedAt"] || m[:started_at] || 0,
        ended_at: m["endedAt"] || m[:ended_at],
        error: m["error"] || m[:error]
      }
    end
  end

  defmodule Session do
    @moduledoc "A runner Chat: one harness session in one worktree."
    @enforce_keys [:session_id, :harness, :workspace_path, :worktree_path, :branch]
    defstruct session_id: nil,
              harness: nil,
              model: nil,
              workspace_path: nil,
              worktree_path: nil,
              branch: "",
              in_place: false,
              environment: "local",
              settings: %{},
              status: "idle",
              cursor: nil,
              native_session_id: nil,
              last_turn: nil,
              created_at: 0,
              updated_at: 0,
              last_prompt_at: nil,
              auto_reject_approvals: false,
              account_id: nil,
              scope: nil

    @statuses ~w(idle running waiting error)

    def to_map(%__MODULE__{} = s) do
      %{
        "sessionId" => s.session_id,
        "harness" => s.harness,
        "model" => s.model,
        "workspacePath" => s.workspace_path,
        "worktreePath" => s.worktree_path,
        "branch" => s.branch,
        "inPlace" => s.in_place,
        "environment" => s.environment,
        "settings" => s.settings,
        "status" => if(s.status in @statuses, do: s.status, else: "idle"),
        "cursor" => if(s.cursor, do: Cursor.to_map(s.cursor), else: nil),
        "nativeSessionId" => s.native_session_id,
        "lastTurn" => if(s.last_turn, do: turn_map(s.last_turn), else: nil),
        "createdAt" => s.created_at,
        "updatedAt" => s.updated_at,
        "lastPromptAt" => s.last_prompt_at,
        "autoRejectApprovals" => s.auto_reject_approvals,
        "accountId" => s.account_id,
        "scope" => s.scope
      }
    end

    def from_map(%{} = m) do
      %__MODULE__{
        session_id: m["sessionId"] || m[:session_id],
        harness: m["harness"] || m[:harness],
        model: m["model"] || m[:model],
        workspace_path: m["workspacePath"] || m[:workspace_path],
        worktree_path: m["worktreePath"] || m[:worktree_path],
        branch: m["branch"] || m[:branch] || "",
        in_place: m["inPlace"] == true,
        environment: m["environment"] || "local",
        settings: m["settings"] || m[:settings] || %{},
        status: m["status"] || m[:status] || "idle",
        cursor: Cursor.from_map(m["cursor"] || m[:cursor]),
        native_session_id: m["nativeSessionId"] || m[:native_session_id],
        last_turn: m["lastTurn"] || m[:last_turn],
        created_at: m["createdAt"] || m[:created_at] || 0,
        updated_at: m["updatedAt"] || m[:updated_at] || 0,
        last_prompt_at: m["lastPromptAt"] || m[:last_prompt_at],
        auto_reject_approvals: m["autoRejectApprovals"] == true,
        account_id: m["accountId"] || m[:account_id],
        scope: m["scope"] || m[:scope]
      }
    end

    defp turn_map(%Turn{} = t), do: Turn.to_map(t)
    defp turn_map(%{} = m), do: m
  end

  # ── Envelope ──────────────────────────────────────────────────────────

  @doc "Build a journal envelope map (`v`, `sessionId`, `cursor`, `ts`, `event`)."
  def envelope(session_id, cursor, event, ts) do
    %{
      "v" => 1,
      "sessionId" => session_id,
      "cursor" => Cursor.to_map(cursor),
      "ts" => ts,
      "event" => event
    }
  end

  @doc "True when `envelope` has the minimum required shape."
  def valid_envelope?(%{
        "v" => 1,
        "sessionId" => sid,
        "cursor" => %{"epoch" => e, "seq" => s},
        "ts" => ts,
        "event" => %{"type" => t}
      })
      when is_binary(sid) and is_integer(e) and is_integer(s) and is_number(ts) and is_binary(t),
      do: true

  def valid_envelope?(_), do: false

  # ── Session events ────────────────────────────────────────────────────

  def session_event(%Session{} = s), do: %{"type" => "session", "session" => Session.to_map(s)}

  def turn_event(%Turn{} = t), do: %{"type" => "turn", "turn" => Turn.to_map(t)}

  def turn_event(%{} = m), do: %{"type" => "turn", "turn" => m}

  def item_event(turn_id, item, extra \\ %{}) do
    Map.merge(%{"type" => "item", "turnId" => turn_id, "item" => item}, extra)
  end

  def delta_event(turn_id, item_id, text) do
    %{"type" => "delta", "turnId" => turn_id, "itemId" => item_id, "text" => text}
  end

  def reset_event(reason), do: %{"type" => "reset", "reason" => reason}

  def notice_event(code, model, requested, applied) do
    %{
      "type" => "notice",
      "notice" => %{
        "code" => code,
        "model" => model,
        "requested" => requested,
        "applied" => applied
      }
    }
  end

  # ── AgentItem-like maps ───────────────────────────────────────────────

  def user_message(id, text, at \\ nil) do
    base = %{"kind" => "user_message", "id" => id, "text" => text}
    if at, do: Map.put(base, "at", at), else: base
  end

  def agent_message(id, text, streaming \\ false) do
    %{"kind" => "agent_message", "id" => id, "text" => text, "streaming" => streaming}
  end

  def reasoning(id, text) do
    %{"kind" => "reasoning", "id" => id, "text" => text}
  end

  def plan(id, markdown), do: %{"kind" => "plan", "id" => id, "markdown" => markdown}

  def todo_list(id, entries), do: %{"kind" => "todo_list", "id" => id, "entries" => entries}

  def tool_call(id, verb, target, status, duration_ms \\ nil, content \\ []) do
    %{
      "kind" => "tool_call",
      "id" => id,
      "verb" => verb,
      "target" => target,
      "status" => status,
      "durationMs" => duration_ms,
      "content" => content
    }
  end

  def approval_request(id, turn_id, approval) do
    %{"kind" => "approval_request", "id" => id, "turnId" => turn_id, "approval" => approval}
  end

  def approval(id, turn_id, tool_name, summary, input_preview, opts \\ []) do
    now = Keyword.get(opts, :now, System.system_time(:millisecond))

    %{
      "id" => id,
      "status" => "pending",
      "runId" => turn_id,
      "harness" => Keyword.get(opts, :harness),
      "toolName" => tool_name,
      "summary" => summary,
      "inputPreview" => input_preview,
      "requestedAt" => now,
      "resolvedAt" => nil,
      "decision" => nil
    }
  end

  def notice(id, text, context_reading \\ nil) do
    base = %{"kind" => "notice", "id" => id, "text" => text}
    if context_reading, do: Map.put(base, "contextReading", context_reading), else: base
  end

  def error(id, text), do: %{"kind" => "error", "id" => id, "text" => text}

  def tool_content_text(text) when is_binary(text), do: %{"type" => "text", "text" => text}

  def tool_content_diff(path, old_text, new_text) do
    %{"type" => "diff", "path" => path, "oldText" => old_text, "newText" => new_text}
  end

  def tool_content_terminal(command, output, exit_code \\ nil, truncated \\ false) do
    %{
      "type" => "terminal",
      "command" => command,
      "output" => output,
      "exitCode" => exit_code,
      "truncated" => truncated
    }
  end

  @doc "Convert an adapter event (atom-keyed) into a journal SessionEvent (string-keyed)."
  def adapter_event_to_journal(event, turn_id)

  def adapter_event_to_journal(%{type: :item, item: item}, turn_id),
    do: {:ok, item_event(turn_id, item)}

  def adapter_event_to_journal(%{type: :delta, item_id: item_id, text: text}, turn_id),
    do: {:ok, delta_event(turn_id, item_id, text)}

  def adapter_event_to_journal(
        %{type: :reasoning_clamped, model: model, requested: requested, applied: applied},
        _turn_id
      ),
      do: {:ok, notice_event("reasoning_clamped", model, requested, applied)}

  def adapter_event_to_journal(%{type: :turn_settled, outcome: outcome}, _turn_id),
    do: {:ignore, outcome}

  def adapter_event_to_journal(%{type: :native_session}, _turn_id), do: {:native_session, nil}

  def adapter_event_to_journal(_other, _turn_id), do: :ignore
end
