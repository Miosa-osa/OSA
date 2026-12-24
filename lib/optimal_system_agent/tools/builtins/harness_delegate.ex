defmodule OptimalSystemAgent.Tools.Builtins.HarnessDelegate do
  @moduledoc """
  Delegate a task to an external coding harness (Claude Code, Codex, or
  OpenCode) running in an isolated git worktree, wait for the turn to finish,
  and return its final answer and a compact summary.

  The runner lives in `OptimalSystemAgent.Harness`: one harness session per
  chat with a redacted on-disk journal, approval replay, resume rules and a
  concurrency cap. Tests inject fake CLI processes / clients through
  `Application.put_env(:optimal_system_agent, :harness_adapter_options, ...)`
  so the real harness binaries are never required.
  """

  use OptimalSystemAgent.Tools.Behaviour

  alias OptimalSystemAgent.Harness.{SessionManager, WorktreeManager}
  alias OptimalSystemAgent.Tools.UseContext

  @harnesses ["claude", "codex", "opencode"]
  @default_timeout_s 600
  @poll_ms 50

  # ── Identity ──────────────────────────────────────────────────────────

  @impl true
  def name, do: "harness_delegate"

  @impl true
  def aliases, do: ["delegate_harness", "external_harness"]

  @impl true
  def search_hint,
    do: "delegate a coding task to Claude Code, Codex, or OpenCode in an isolated worktree"

  @impl true
  def description do
    "Delegate a task to an external coding harness (claude, codex, or opencode) running in an " <>
      "isolated git worktree, wait for the turn to finish, and return its final answer. Use when " <>
      "the user explicitly asks for another harness or a fresh external session is better."
  end

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "harness" => %{
          "type" => "string",
          "enum" => @harnesses,
          "description" => "Which external harness to run: claude, codex, or opencode."
        },
        "task" => %{
          "type" => "string",
          "description" => "The task prompt to hand to the external harness."
        },
        "cwd" => %{
          "type" => "string",
          "description" => "Repository directory to work in (defaults to the current workspace)."
        },
        "branch" => %{
          "type" => "string",
          "description" => "Worktree branch name (default: generated osa-harness-<n>)."
        },
        "worktree" => %{
          "type" => "boolean",
          "description" =>
            "Create an isolated git worktree (default true). Set false to run in place."
        },
        "model" => %{
          "type" => "string",
          "description" => "Optional model override for the harness."
        },
        "timeout_s" => %{
          "type" => "integer",
          "description" => "Wall-clock limit in seconds (default #{@default_timeout_s})."
        },
        "chat_id" => %{
          "type" => "string",
          "description" => "Optional chat id to reuse an existing harness session."
        }
      },
      "required" => ["harness", "task"]
    }
  end

  @impl true
  # Off unless the operator opts in (`OSA_EXPERIMENTAL_TOOLS=1`). It starts
  # another agent that inherits this process's environment.
  def available? do
    Application.get_env(:optimal_system_agent, :experimental_tools_enabled, false) === true
  end

  @impl true
  def should_defer?, do: true

  @impl true
  def read_only?(_input, _ctx), do: false

  @impl true
  def destructive?(_input, _ctx), do: false

  @impl true
  def open_world?(_input, _ctx), do: true

  @impl true
  def concurrency_safe?(_input, _ctx), do: false

  @impl true
  def safety, do: :terminal

  # ── Validation / permissions ──────────────────────────────────────────

  @impl true
  def validate_input(input, _ctx) when is_map(input) do
    harness = input["harness"]
    task = input["task"]

    cond do
      harness not in @harnesses ->
        {:error, "harness must be one of #{Enum.join(@harnesses, ", ")}", -32_602}

      not is_binary(task) or String.trim(task) == "" ->
        {:error, "task is required", -32_602}

      input["cwd"] != nil and not is_binary(input["cwd"]) ->
        {:error, "cwd must be a string", -32_602}

      input["timeout_s"] != nil and
          not (is_integer(input["timeout_s"]) and input["timeout_s"] in 1..3600) ->
        {:error, "timeout_s must be between 1 and 3600", -32_602}

      input["chat_id"] != nil and not is_binary(input["chat_id"]) ->
        {:error, "chat_id must be a string", -32_602}

      true ->
        {:ok, input}
    end
  end

  def validate_input(_input, _ctx), do: {:error, "Input must be a map", -32_602}

  @impl true
  def check_permissions(input, _ctx), do: {:allow, input}

  # ── Execution ─────────────────────────────────────────────────────────

  @impl true
  def execute(input, %UseContext{} = ctx), do: run(input, ctx)

  @impl true
  def execute(input) do
    OptimalSystemAgent.Tools.LegacyAdapter.execute(__MODULE__, input, UseContext.empty())
  end

  defp run(%{"harness" => harness, "task" => task} = input, _ctx) do
    repo_dir = Path.expand(input["cwd"] || current_dir())
    worktree? = input["worktree"] != false
    timeout_ms = (input["timeout_s"] || @default_timeout_s) * 1000

    with {:ok, cwd, branch, worktree_info} <- prepare_workspace(repo_dir, input, worktree?),
         {:ok, chat_id} <- chat_id(input, harness),
         :ok <- ensure_session(chat_id, harness, cwd, repo_dir, branch, input),
         :ok <- start_turn(chat_id, task, input) do
      case await_turn(chat_id, timeout_ms, auto_approve?()) do
        {:ok, status, answer, summary} ->
          {:ok, format_result(harness, branch, cwd, status, answer, summary, worktree_info)}

        {:error, reason} ->
          _ = SessionManager.cancel(chat_id)
          {:error, "harness_delegate failed: #{reason}"}
      end
    else
      {:error, reason} -> {:error, "harness_delegate failed: #{reason}"}
    end
  end

  defp run(_input, _ctx), do: {:error, "harness and task are required"}

  defp current_dir do
    OptimalSystemAgent.Workspace.Cwd.get()
  rescue
    _ -> File.cwd!()
  end

  defp prepare_workspace(repo_dir, input, false) do
    {:ok, repo_dir, input["branch"] || "", %{in_place: true}}
  end

  defp prepare_workspace(repo_dir, input, true) do
    branch = input["branch"] || "osa-harness-#{System.unique_integer([:positive])}"

    case WorktreeManager.ensure(repo_dir, branch,
           kind: "ephemeral",
           is_active: fn _ -> false end
         ) do
      {:ok, %{path: path, branch: actual, created: created}} ->
        {:ok, path, actual, %{in_place: false, path: path, created: created}}

      {:error, reason} ->
        {:error, "could not prepare worktree: #{reason}"}
    end
  end

  defp chat_id(input, harness) do
    case input["chat_id"] do
      id when is_binary(id) and id != "" -> {:ok, id}
      _ -> {:ok, "harness-#{harness}-#{System.unique_integer([:positive])}"}
    end
  end

  defp ensure_session(chat_id, harness, cwd, repo_dir, branch, input) do
    manager = SessionManager.default_manager()

    case SessionManager.status(manager, chat_id) do
      {:ok, _session} ->
        :ok

      {:error, _} ->
        opts = [
          harness: harness,
          cwd: cwd,
          worktree_path: cwd,
          workspace_path: repo_dir,
          branch: branch,
          model: input["model"],
          auto_reject_approvals: not auto_approve?(),
          settings: operator_settings()
        ]

        case SessionManager.start_session(manager, chat_id, opts) do
          {:ok, _session} -> :ok
          {:error, reason} -> {:error, reason}
        end
    end
  end

  # Both come from the operator's config only. They decide how much the child
  # harness may do unasked (`autonomy: "high"` is full disk access), so a value
  # supplied by the model in the tool call is ignored.
  defp auto_approve?,
    do: Application.get_env(:optimal_system_agent, :harness_auto_approve, false) === true

  defp operator_settings,
    do: Application.get_env(:optimal_system_agent, :harness_settings, %{})

  defp start_turn(chat_id, task, input) do
    case SessionManager.prompt(chat_id, task, model: input["model"]) do
      {:ok, _turn} -> :ok
      {:error, reason} -> {:error, to_string(reason)}
    end
  end

  defp await_turn(chat_id, timeout_ms, auto_approve) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_await(chat_id, deadline, auto_approve)
  end

  defp do_await(chat_id, deadline, auto_approve) do
    manager = SessionManager.default_manager()

    case SessionManager.status(manager, chat_id) do
      {:ok, session} ->
        if auto_approve do
          for approval_id <- session["pendingApprovals"] || [] do
            _ =
              SessionManager.respond(
                manager,
                chat_id,
                approval_id,
                "approve",
                "auto-approved by harness_delegate"
              )
          end
        end

        cond do
          is_nil(session["activeTurn"]) ->
            {status, answer, summary} = collect_result(manager, chat_id)
            {:ok, status, answer, summary}

          System.monotonic_time(:millisecond) >= deadline ->
            {:error, "timed out waiting for the harness turn"}

          true ->
            Process.sleep(@poll_ms)
            do_await(chat_id, deadline, auto_approve)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp collect_result(manager, chat_id) do
    {:ok, events} = SessionManager.read(manager, chat_id, nil)

    last_turn =
      events
      |> Enum.reverse()
      |> Enum.find_value(fn envelope ->
        case envelope["event"] do
          %{"type" => "turn", "turn" => turn} -> turn
          _ -> nil
        end
      end)

    items =
      Enum.flat_map(events, fn envelope ->
        case envelope["event"] do
          %{"type" => "item", "item" => item} -> [item]
          _ -> []
        end
      end)

    agent_items = Enum.filter(items, &(&1["kind"] == "agent_message"))
    answer = agent_items |> List.last() |> then(fn item -> (item && item["text"]) || "" end)
    tool_calls = Enum.count(items, &(&1["kind"] == "tool_call"))
    errors = items |> Enum.filter(&(&1["kind"] == "error")) |> Enum.map(& &1["text"])

    status = (last_turn && last_turn["status"]) || "completed"

    summary = %{
      tool_calls: tool_calls,
      errors: errors,
      turn_error: last_turn && last_turn["error"]
    }

    {status, answer, summary}
  end

  defp format_result(harness, branch, cwd, status, answer, summary, worktree_info) do
    location =
      if worktree_info[:in_place] do
        "in place at #{cwd}"
      else
        "worktree #{worktree_info[:path]} (branch #{branch})"
      end

    lines = [
      "Harness #{harness} #{status} — #{location}",
      "tool calls: #{summary.tool_calls}"
    ]

    lines =
      if summary.turn_error do
        lines ++ ["error: #{summary.turn_error}"]
      else
        lines
      end

    lines =
      if summary.errors != [] do
        lines ++ ["harness errors: " <> Enum.join(summary.errors, "; ")]
      else
        lines
      end

    lines = if answer != "", do: lines ++ ["", answer], else: lines
    Enum.join(lines, "\n")
  end
end
