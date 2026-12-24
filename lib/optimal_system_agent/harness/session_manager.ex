defmodule OptimalSystemAgent.Harness.SessionManager do
  @moduledoc """
  One harness session per Chat, ported from Miosa Desktop's
  `session/manager.ts`.

  Owns the Chat's journal (redacted JSONL on disk), the adapter process, the
  active turn, pending approvals (replayed across restarts), resume decisions,
  cancellation, and a concurrency cap.

  ## API

      {:ok, session} = SessionManager.start_session(chat_id, harness: "claude", cwd: dir)
      {:ok, turn}    = SessionManager.prompt(chat_id, "Fix the failing test")
      SessionManager.respond(chat_id, approval_id, "approve")
      SessionManager.cancel(chat_id)
      SessionManager.read(chat_id, cursor)
      SessionManager.close_session(chat_id)

  Tests can start an isolated manager with `start_link(root: tmp, max_concurrent: 2)`.
  """

  use GenServer
  require Logger

  alias OptimalSystemAgent.Harness.{Adapter, AdapterHost, Journal, Protocol, Resume}
  alias OptimalSystemAgent.Harness.Protocol.Turn

  defstruct [:root, :max_concurrent, :adapter_options, sessions: %{}, monitors: %{}, seq: 0]

  # ── Public API ────────────────────────────────────────────────────────

  def start_link(opts \\ []) do
    name = opts[:name]

    gen_opts =
      if is_atom(name) and not is_nil(name) do
        [name: name]
      else
        []
      end

    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  @doc "Start the process-wide default manager if it is not running."
  def default_manager do
    case Process.whereis(__MODULE__) do
      nil ->
        case GenServer.start(__MODULE__, [], name: __MODULE__) do
          {:ok, pid} -> pid
          {:error, {:already_started, pid}} -> pid
        end

      pid ->
        pid
    end
  end

  def start_session(chat_id, opts \\ []), do: start_session(default_manager(), chat_id, opts)

  def start_session(manager, chat_id, opts) do
    GenServer.call(manager, {:start_session, to_string(chat_id), opts}, 15_000)
  end

  def prompt(chat_id, text, opts \\ []), do: prompt(default_manager(), chat_id, text, opts)

  def prompt(manager, chat_id, text, opts) do
    GenServer.call(manager, {:prompt, to_string(chat_id), text, opts}, 30_000)
  end

  def respond(chat_id, approval_id, decision, note \\ nil),
    do: respond(default_manager(), chat_id, approval_id, decision, note)

  def respond(manager, chat_id, approval_id, decision, note) do
    GenServer.call(manager, {:respond, to_string(chat_id), approval_id, decision, note}, 30_000)
  end

  def cancel(chat_id), do: cancel(default_manager(), chat_id)

  def cancel(manager, chat_id) do
    GenServer.call(manager, {:cancel, to_string(chat_id)}, 15_000)
  end

  def close_session(chat_id), do: close_session(default_manager(), chat_id)

  def close_session(manager, chat_id) do
    GenServer.call(manager, {:close_session, to_string(chat_id)}, 15_000)
  end

  def read(chat_id, since \\ nil), do: read(default_manager(), chat_id, since)

  def read(manager, chat_id, since) do
    GenServer.call(manager, {:read, to_string(chat_id), since}, 15_000)
  end

  def status(chat_id), do: status(default_manager(), chat_id)

  def status(manager, chat_id) do
    GenServer.call(manager, {:status, to_string(chat_id)}, 15_000)
  end

  def list, do: list(default_manager())

  def list(manager) do
    GenServer.call(manager, :list, 15_000)
  end

  @doc "Pure resume decision (see `OptimalSystemAgent.Harness.Resume`)."
  def resume_decision(facts), do: Resume.decide(facts)

  # ── GenServer ─────────────────────────────────────────────────────────

  @impl true
  def init(opts) do
    root =
      opts[:root] ||
        Application.get_env(:optimal_system_agent, :harness_root) ||
        Path.join([System.user_home!(), ".osa", "harness"])

    max_concurrent =
      opts[:max_concurrent] ||
        Application.get_env(:optimal_system_agent, :harness_max_concurrent) ||
        4

    adapter_options =
      opts[:adapter_options] ||
        Application.get_env(:optimal_system_agent, :harness_adapter_options) ||
        %{}

    {:ok,
     %__MODULE__{root: root, max_concurrent: max_concurrent, adapter_options: adapter_options}}
  end

  @impl true
  def handle_call({:start_session, chat_id, opts}, _from, state) do
    opts = to_map(opts)

    cond do
      Map.has_key?(state.sessions, chat_id) ->
        {:reply, {:error, "chat #{chat_id} already has a harness session"}, state}

      map_size(state.sessions) >= state.max_concurrent ->
        {:reply, {:error, "max concurrent harness sessions reached (#{state.max_concurrent})"},
         state}

      true ->
        case do_start_session(state, chat_id, opts) do
          {:ok, live, state} ->
            state = put_session(state, chat_id, live)
            {:reply, {:ok, live.session}, state}

          {:error, reason} ->
            {:reply, {:error, reason}, state}
        end
    end
  end

  def handle_call({:prompt, chat_id, text, opts}, _from, state) do
    opts = to_map(opts)

    case Map.get(state.sessions, chat_id) do
      nil ->
        if opts[:harness] do
          case do_start_session(state, chat_id, opts) do
            {:ok, live, state} ->
              state = put_session(state, chat_id, live)
              {reply, state} = do_prompt(state, chat_id, live, text, opts)
              {:reply, reply, state}

            {:error, reason} ->
              {:reply, {:error, reason}, state}
          end
        else
          {:reply, {:error, "no harness session for chat #{chat_id}"}, state}
        end

      live ->
        {reply, state} = do_prompt(state, chat_id, live, text, opts)
        {:reply, reply, state}
    end
  end

  def handle_call({:respond, chat_id, approval_id, decision, note}, _from, state) do
    case Map.get(state.sessions, chat_id) do
      nil ->
        {:reply, {:error, "no harness session for chat #{chat_id}"}, state}

      live ->
        {reply, live} = do_respond(state, chat_id, live, approval_id, decision, note)
        {:reply, reply, put_session(state, chat_id, live)}
    end
  end

  def handle_call({:cancel, chat_id}, _from, state) do
    case Map.get(state.sessions, chat_id) do
      nil ->
        {:reply, {:error, "no harness session for chat #{chat_id}"}, state}

      live ->
        live = do_cancel(live)
        {:reply, :ok, put_session(state, chat_id, live)}
    end
  end

  def handle_call({:close_session, chat_id}, _from, state) do
    case Map.pop(state.sessions, chat_id) do
      {nil, _} ->
        {:reply, {:error, "no harness session for chat #{chat_id}"}, state}

      {live, rest} ->
        if live.adapter_pid do
          safe_call(fn -> live.adapter_mod.close(live.adapter_pid) end)
          if live.adapter_monitor, do: Process.demonitor(live.adapter_monitor, [:flush])
        end

        state = %{state | sessions: rest, monitors: Map.delete(state.monitors, chat_id)}
        {:reply, :ok, state}
    end
  end

  def handle_call({:read, chat_id, since}, _from, state) do
    case Map.get(state.sessions, chat_id) do
      nil ->
        {:reply, {:error, "no harness session for chat #{chat_id}"}, state}

      live ->
        {:reply, {:ok, Journal.read(live.journal, since)}, state}
    end
  end

  def handle_call({:status, chat_id}, _from, state) do
    case Map.get(state.sessions, chat_id) do
      nil -> {:reply, {:error, "no harness session for chat #{chat_id}"}, state}
      live -> {:reply, {:ok, session_map(live)}, state}
    end
  end

  def handle_call(:list, _from, state) do
    {:reply, Enum.map(state.sessions, fn {id, live} -> {id, session_map(live)} end), state}
  end

  @impl true
  def handle_info({:harness_event, adapter_pid, event}, state) do
    case find_chat_by_adapter(state, adapter_pid) do
      nil ->
        {:noreply, state}

      chat_id ->
        live = Map.fetch!(state.sessions, chat_id)
        live = handle_adapter_event(live, event)
        {:noreply, put_session(state, chat_id, live)}
    end
  end

  def handle_info({:harness_approval_request, adapter_pid, ref, request}, state) do
    case find_chat_by_adapter(state, adapter_pid) do
      nil ->
        {:noreply, state}

      chat_id ->
        live = Map.fetch!(state.sessions, chat_id)

        live =
          if live.auto_reject_approvals do
            AdapterHost.answer(adapter_pid, ref, %{
              "decision" => "deny",
              "note" => "Headless run: approvals are disabled."
            })

            live
          else
            record_approval_request(live, adapter_pid, ref, request)
          end

        {:noreply, put_session(state, chat_id, live)}
    end
  end

  def handle_info({:prompt_finished, chat_id, turn_id, outcome}, state) do
    case Map.get(state.sessions, chat_id) do
      nil ->
        {:noreply, state}

      live ->
        if live.turn && live.turn.turn_id == turn_id do
          live = finish_turn(live, turn_id, outcome)
          {:noreply, put_session(state, chat_id, live)}
        else
          {:noreply, state}
        end
    end
  end

  def handle_info({:DOWN, ref, :process, pid, reason}, state) do
    case Enum.find(state.sessions, fn {_id, live} ->
           live.adapter_monitor == ref or live.adapter_pid == pid
         end) do
      nil ->
        {:noreply, state}

      {chat_id, live} ->
        live = %{live | adapter_pid: nil, adapter_monitor: nil}

        live =
          if live.turn do
            finish_turn(live, live.turn.turn_id, %{
              status: :failed,
              error: "Harness process exited unexpectedly: #{inspect(reason)}"
            })
          else
            live
          end

        {:noreply, put_session(state, chat_id, live)}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    Enum.each(state.sessions, fn {_chat_id, live} ->
      if is_pid(live.adapter_pid) do
        safe_call(fn -> live.adapter_mod.close(live.adapter_pid) end)
      end
    end)

    :ok
  end

  # ── Session start / replay ────────────────────────────────────────────

  defp do_start_session(state, chat_id, opts) do
    harness = to_string(opts[:harness] || "")

    with {:ok, adapter_mod} <- Adapter.for_harness(harness),
         {:ok, journal} <-
           Journal.open(Journal.path(state.root, chat_id), chat_id, opts[:epoch] || 1) do
      now = System.system_time(:millisecond)
      events = Journal.read(journal)
      replayed = replay(events)
      cwd = opts[:cwd] || opts[:worktree_path] || opts[:workspace_path] || File.cwd!()

      session =
        case replayed.session do
          nil ->
            %Protocol.Session{
              session_id: chat_id,
              harness: harness,
              model: opts[:model],
              workspace_path: opts[:workspace_path] || cwd,
              worktree_path: opts[:worktree_path] || cwd,
              branch: opts[:branch] || "",
              settings: opts[:settings] || %{},
              status: if(replayed.approvals != %{}, do: "waiting", else: "idle"),
              cursor: Journal.cursor(journal),
              native_session_id: replayed.native_session_id,
              created_at: now,
              updated_at: now,
              auto_reject_approvals: opts[:auto_reject_approvals] == true
            }

          %Protocol.Session{} = s ->
            %{
              s
              | harness: harness,
                model: opts[:model] || s.model,
                workspace_path: opts[:workspace_path] || s.workspace_path,
                worktree_path: opts[:worktree_path] || s.worktree_path,
                branch: opts[:branch] || s.branch,
                settings: opts[:settings] || s.settings,
                cursor: Journal.cursor(journal),
                status: if(replayed.approvals != %{}, do: "waiting", else: s.status),
                updated_at: now,
                auto_reject_approvals: opts[:auto_reject_approvals] == true
            }
        end

      {_env, journal} = Journal.append(journal, Protocol.session_event(session))

      live = %{
        session: session,
        journal: journal,
        adapter_mod: adapter_mod,
        adapter_pid: nil,
        adapter_monitor: nil,
        turn: nil,
        approvals: replayed.approvals,
        transcript: replayed.transcript,
        native_session_id: session.native_session_id || replayed.native_session_id,
        last_turn: replayed.last_turn,
        interrupted_by_runner: false,
        options: opts,
        harness: harness,
        auto_reject_approvals: opts[:auto_reject_approvals] == true,
        cancelled_by_runner: false,
        adapter_options: state.adapter_options
      }

      {:ok, live, state}
    end
  end

  defp replay(events) do
    Enum.reduce(
      events,
      %{session: nil, transcript: [], approvals: %{}, last_turn: nil, native_session_id: nil},
      fn envelope, acc ->
        event = envelope["event"] || %{}

        case event["type"] do
          "session" ->
            session = Protocol.Session.from_map(event["session"] || %{})

            %{
              acc
              | session: session,
                native_session_id: event["session"]["nativeSessionId"] || acc.native_session_id
            }

          "turn" ->
            %{acc | last_turn: event["turn"]}

          "item" ->
            item = event["item"] || %{}
            transcript = upsert(acc.transcript, item)
            approvals = update_replayed_approvals(acc.approvals, item)
            %{acc | transcript: transcript, approvals: approvals}

          "delta" ->
            item_id = event["itemId"]
            text = event["text"] || ""

            transcript =
              Enum.map(acc.transcript, fn
                %{"id" => ^item_id, "text" => existing} = item when is_binary(existing) ->
                  %{item | "text" => existing <> text}

                item ->
                  item
              end)

            %{acc | transcript: transcript}

          _ ->
            acc
        end
      end
    )
  end

  defp update_replayed_approvals(approvals, %{
         "kind" => "approval_request",
         "id" => id,
         "approval" => approval
       }) do
    if approval["status"] == "pending" do
      Map.put(approvals, id, %{
        item: %{
          "kind" => "approval_request",
          "id" => id,
          "turnId" => approval["runId"] || "",
          "approval" => approval
        },
        adapter_pid: nil,
        ref: nil,
        turn_id: approval["runId"] || "",
        approval: approval
      })
    else
      Map.delete(approvals, id)
    end
  end

  defp update_replayed_approvals(approvals, _item), do: approvals

  # ── Prompt / turn ─────────────────────────────────────────────────────

  defp do_prompt(state, chat_id, live, text, opts) do
    cond do
      map_size(live.approvals) > 0 ->
        {{:error, "This Chat is waiting for an approval"}, state}

      live.turn != nil ->
        {{:error, "A turn is already running"}, state}

      true ->
        now = System.system_time(:millisecond)
        turn_id = opts[:turn_id] || "turn-#{System.unique_integer([:positive])}"
        session = %{live.session | status: "running", last_prompt_at: now, updated_at: now}
        turn = %Protocol.Turn{turn_id: turn_id, status: "running", started_at: now}

        user_item =
          Protocol.user_message(
            opts[:message_id] || "user-#{turn_id}",
            text,
            now
          )

        {_, journal} = Journal.append(live.journal, Protocol.turn_event(turn))
        {_, journal} = Journal.append(journal, Protocol.item_event(turn_id, user_item))
        {_, journal} = Journal.append(journal, Protocol.session_event(session))

        live = %{
          live
          | session: session,
            journal: journal,
            transcript: upsert(live.transcript, user_item),
            cancelled_by_runner: false
        }

        {resume_id, prompt_text, live} = prepare_prompt(live, text, now, turn_id, opts)

        live = %{live | options: Map.merge(live.options || %{}, opts)}

        case ensure_adapter(live, resume_id, opts) do
          {:ok, live} ->
            {reply, live} =
              start_prompt_task(state, chat_id, live, turn_id, prompt_text, opts, now)

            {reply, put_session(state, chat_id, live)}

          {:error, reason} ->
            live = fail_turn_start(live, turn_id, reason)
            {{:error, reason}, put_session(state, chat_id, live)}
        end
    end
  end

  defp prepare_prompt(live, text, now, turn_id, opts) do
    native_id = live.native_session_id

    if is_binary(native_id) and native_id != "" do
      adapter_opts = adapter_options_for(live, opts)

      facts = %{
        native_session_id: native_id,
        saved_cwd: live.options[:cwd] || live.session.worktree_path,
        cwd: live.session.worktree_path,
        session_file_exists:
          live.adapter_mod.session_exists?(
            native_id,
            live.session.worktree_path,
            Keyword.new(adapter_opts)
          ),
        last_active_at: last_active_at(live),
        now: now,
        last_turn_status: (live.last_turn && live.last_turn["status"]) || "completed",
        interrupted_by_runner: live.interrupted_by_runner,
        saved_account: live.session.account_id || "default",
        account: opts[:account] || live.options[:account] || "default"
      }

      case Resume.decide(facts) do
        %{resume: true} ->
          {native_id, text, live}

        %{resume: false, reason: reason} ->
          fresh_with_notice(live, text, turn_id, now, reason)
      end
    else
      {nil, text, live}
    end
  end

  defp fresh_with_notice(live, text, turn_id, _now, reason) do
    notice =
      Protocol.notice(
        "notice-reset-#{turn_id}",
        "Started a fresh harness session (#{reason})."
      )

    {_, journal} = Journal.append(live.journal, Protocol.item_event(turn_id, notice))

    live = %{
      live
      | journal: journal,
        transcript: upsert(live.transcript, notice),
        native_session_id: nil
    }

    {nil, Resume.seeded_prompt(live.transcript, text), live}
  end

  defp last_active_at(live) do
    cond do
      is_map(live.last_turn) and is_integer(live.last_turn["endedAt"]) ->
        live.last_turn["endedAt"]

      is_map(live.last_turn) and is_integer(live.last_turn["startedAt"]) ->
        live.last_turn["startedAt"]

      true ->
        live.session.updated_at || 0
    end
  end

  defp ensure_adapter(%{adapter_pid: pid} = live, _resume_id, _opts) when is_pid(pid),
    do: {:ok, live}

  defp ensure_adapter(live, resume_id, opts) do
    adapter_opts = adapter_options_for(live, opts, resume_id)

    case live.adapter_mod.open(adapter_opts, self()) do
      {:ok, pid} ->
        monitor = Process.monitor(pid)
        {:ok, %{live | adapter_pid: pid, adapter_monitor: monitor, native_session_id: resume_id}}

      {:error, reason} ->
        {:error, "could not start #{live.harness}: #{inspect(reason)}"}
    end
  end

  defp adapter_options_for(live, opts, resume_id \\ nil) do
    base = %{
      session_id: live.session.session_id,
      cwd: live.session.worktree_path,
      model: opts[:model] || live.session.model,
      settings: live.session.settings || %{},
      env: live.options[:env] || %{},
      resume: resume_id
    }

    from_config =
      harness_adapter_options(live.harness, live.adapter_options, opts[:adapter_options])

    from_opts =
      Map.take(live.options || %{}, [
        :command,
        :args,
        :extra_args,
        :client,
        :client_options,
        :session_exists,
        :session_dir,
        :config_dir,
        :codex_home
      ])

    base
    |> Map.merge(from_config)
    |> Map.merge(from_opts)
    |> Map.merge(
      Map.take(opts, [:command, :args, :extra_args, :client, :client_options, :session_exists])
    )
    |> Map.put(:resume, resume_id)
  end

  defp harness_adapter_options(harness, adapter_options, opts_override) do
    from_state =
      Application.get_env(:optimal_system_agent, :harness_adapter_options, %{})
      |> to_map()
      |> Map.get(harness, %{})
      |> to_map()

    from_manager =
      adapter_options
      |> to_map()
      |> Map.get(harness, %{})
      |> to_map()

    from_state
    |> Map.merge(from_manager)
    |> Map.merge(to_map(opts_override || %{}))
  end

  defp to_map(value) when is_map(value), do: value
  defp to_map(value) when is_list(value), do: Map.new(value)

  defp start_prompt_task(_state, chat_id, live, turn_id, prompt_text, opts, now) do
    adapter_mod = live.adapter_mod
    adapter_pid = live.adapter_pid
    manager = self()

    task =
      Task.start(fn ->
        outcome =
          adapter_mod.prompt(adapter_pid, %{
            turn_id: turn_id,
            text: prompt_text,
            settings: live.session.settings || %{},
            model: opts[:model] || live.session.model,
            task_framing: opts[:task_framing],
            image_paths: opts[:image_paths]
          })

        send(manager, {:prompt_finished, chat_id, turn_id, outcome})
      end)

    live = %{live | turn: %{turn_id: turn_id, task_pid: task, started_at: now, status: "running"}}
    {{:ok, %Protocol.Turn{turn_id: turn_id, status: "running", started_at: now}}, live}
  end

  defp fail_turn_start(live, turn_id, reason) do
    now = System.system_time(:millisecond)

    turn = %Protocol.Turn{
      turn_id: turn_id,
      status: "failed",
      started_at: now,
      ended_at: now,
      error: reason
    }

    {_, journal} = Journal.append(live.journal, Protocol.turn_event(turn))
    session = %{live.session | status: "error", last_turn: turn, updated_at: now}
    {_, journal} = Journal.append(journal, Protocol.session_event(session))
    %{live | journal: journal, session: session, last_turn: Turn.to_map(turn)}
  end

  # ── Approvals ─────────────────────────────────────────────────────────

  defp record_approval_request(live, adapter_pid, ref, request) do
    now = System.system_time(:millisecond)
    turn_id = (live.turn && live.turn.turn_id) || "turn"
    approval_id = "approval-#{System.unique_integer([:positive])}"

    approval =
      Protocol.approval(
        approval_id,
        turn_id,
        request.tool_name,
        request.summary,
        request.input_preview,
        harness: live.harness,
        now: now
      )

    item = Protocol.approval_request(approval_id, turn_id, approval)
    {_, journal} = Journal.append(live.journal, Protocol.item_event(turn_id, item))
    session = %{live.session | status: "waiting", updated_at: now}

    {journal, live} =
      if live.turn do
        turn = %Protocol.Turn{
          turn_id: turn_id,
          status: "waiting",
          started_at: live.turn.started_at
        }

        {_, journal} = Journal.append(journal, Protocol.turn_event(turn))
        {journal, %{live | turn: Map.put(live.turn, :status, "waiting")}}
      else
        {journal, live}
      end

    {_, journal} = Journal.append(journal, Protocol.session_event(session))

    approval_entry = %{
      item: item,
      adapter_pid: adapter_pid,
      ref: ref,
      turn_id: turn_id,
      approval: approval
    }

    %{
      live
      | journal: journal,
        session: session,
        transcript: upsert(live.transcript, item),
        approvals: Map.put(live.approvals, approval_id, approval_entry)
    }
  end

  defp do_respond(state, chat_id, live, approval_id, decision, note) do
    case Map.pop(live.approvals, approval_id) do
      {nil, _} ->
        {{:error, "No pending approval #{approval_id}"}, live}

      {entry, approvals} ->
        now = System.system_time(:millisecond)
        approved? = to_string(decision) in ["approve", "approved", "allow", "accept"]
        status = if approved?, do: "approved", else: "denied"

        approval =
          Map.merge(entry.approval, %{
            "status" => status,
            "resolvedAt" => now,
            "decision" => %{
              "outcome" => if(approved?, do: "approve", else: "deny"),
              "note" => note,
              "stopRun" => false,
              "decidedBy" => "user"
            }
          })

        item = %{entry.item | "approval" => approval}
        {_, journal} = Journal.append(live.journal, Protocol.item_event(entry.turn_id, item))

        live = %{
          live
          | journal: journal,
            transcript: upsert(live.transcript, item),
            approvals: approvals
        }

        cond do
          is_pid(entry.adapter_pid) ->
            AdapterHost.answer(entry.adapter_pid, entry.ref, %{
              "decision" => status,
              "note" => note
            })

            live =
              if map_size(approvals) == 0 and live.turn do
                session = %{live.session | status: "running", updated_at: now}

                turn = %Protocol.Turn{
                  turn_id: live.turn.turn_id,
                  status: "running",
                  started_at: live.turn.started_at
                }

                {_, journal} = Journal.append(live.journal, Protocol.turn_event(turn))
                {_, journal} = Journal.append(journal, Protocol.session_event(session))

                %{
                  live
                  | session: session,
                    journal: journal,
                    turn: Map.put(live.turn, :status, "running")
                }
              else
                live
              end

            {{:ok, item}, live}

          approved? ->
            # Approval replayed after a restart: continue the turn in a resumed
            # or freshly seeded harness session.
            live = %{live | options: Map.merge(live.options || %{}, %{})}

            continuation =
              "The user approved the pending action (#{entry.approval["summary"]}). " <>
                if(is_binary(note) and note != "", do: "Their note: #{note}. ", else: "") <>
                "Continue the task from where it stopped."

            turn_id = "#{entry.turn_id}-resume"
            session = %{live.session | status: "running", updated_at: now}
            turn = %Protocol.Turn{turn_id: turn_id, status: "running", started_at: now}
            {_, journal} = Journal.append(live.journal, Protocol.turn_event(turn))
            {_, journal} = Journal.append(journal, Protocol.session_event(session))

            live = %{
              live
              | journal: journal,
                session: session,
                turn: %{turn_id: turn_id, started_at: now, status: "running", task_pid: nil}
            }

            {resume_id, prompt_text, live} = prepare_prompt(live, continuation, now, turn_id, %{})

            case ensure_adapter(live, resume_id, %{}) do
              {:ok, live} ->
                {_reply, live} =
                  start_prompt_task(state, chat_id, live, turn_id, prompt_text, %{}, now)

                {{:ok, item}, live}

              {:error, reason} ->
                {{:ok, item}, fail_turn_start(live, turn_id, reason)}
            end

          true ->
            # Denied replay: mark the turn cancelled.
            turn =
              %Protocol.Turn{
                turn_id: entry.turn_id,
                status: "cancelled",
                started_at: now,
                ended_at: now,
                error: "The user denied the pending action."
              }

            {_, journal} = Journal.append(live.journal, Protocol.turn_event(turn))
            session = %{live.session | status: "idle", last_turn: turn, updated_at: now}
            {_, journal} = Journal.append(journal, Protocol.session_event(session))

            live = %{
              live
              | journal: journal,
                session: session,
                turn: nil,
                last_turn: Turn.to_map(turn)
            }

            {{:ok, item}, live}
        end
    end
  end

  # ── Cancel / finish ───────────────────────────────────────────────────

  defp do_cancel(live) do
    now = System.system_time(:millisecond)

    {live, journal} =
      Enum.reduce(live.approvals, {live, live.journal}, fn {id, entry}, {live, journal} ->
        approval =
          Map.merge(entry.approval, %{
            "status" => "canceled",
            "resolvedAt" => now,
            "decision" => %{
              "outcome" => "cancel",
              "note" => "The person stopped this turn.",
              "stopRun" => true,
              "decidedBy" => "user"
            }
          })

        item = %{entry.item | "approval" => approval}
        {_, journal} = Journal.append(journal, Protocol.item_event(entry.turn_id, item))

        if is_pid(entry.adapter_pid),
          do:
            AdapterHost.answer(entry.adapter_pid, entry.ref, %{
              "decision" => "deny",
              "note" => "The person stopped this turn."
            })

        {%{
           live
           | approvals: Map.delete(live.approvals, id),
             transcript: upsert(live.transcript, item)
         }, journal}
      end)

    {live, journal, cancelled_turn} =
      case live.turn do
        nil ->
          {live, journal, nil}

        turn ->
          turn_struct = %Protocol.Turn{
            turn_id: turn.turn_id,
            status: "cancelled",
            started_at: turn.started_at,
            ended_at: now
          }

          {_, journal} = Journal.append(journal, Protocol.turn_event(turn_struct))
          {%{live | turn: nil, last_turn: Turn.to_map(turn_struct)}, journal, turn_struct}
      end

    session = %{
      live.session
      | status: "idle",
        updated_at: now,
        last_turn: cancelled_turn || live.session.last_turn
    }

    {_, journal} = Journal.append(journal, Protocol.session_event(session))

    live = %{
      live
      | journal: journal,
        session: session,
        interrupted_by_runner: true,
        cancelled_by_runner: true
    }

    if is_pid(live.adapter_pid) do
      adapter_pid = live.adapter_pid
      adapter_mod = live.adapter_mod
      Task.start(fn -> safe_call(fn -> adapter_mod.interrupt(adapter_pid) end) end)
    end

    live
  end

  defp finish_turn(live, turn_id, outcome) do
    now = System.system_time(:millisecond)
    status = to_string(outcome.status || outcome[:status] || :failed)
    error = outcome.error || outcome[:error]
    started_at = (live.turn && live.turn.started_at) || now

    turn = %Protocol.Turn{
      turn_id: (live.turn && live.turn.turn_id) || turn_id,
      status: status,
      started_at: started_at,
      ended_at: now,
      error: error
    }

    {_, journal} = Journal.append(live.journal, Protocol.turn_event(turn))
    session_status = if status == "failed", do: "error", else: "idle"
    session = %{live.session | status: session_status, last_turn: turn, updated_at: now}
    {_, journal} = Journal.append(journal, Protocol.session_event(session))

    %{
      live
      | journal: journal,
        session: session,
        turn: nil,
        last_turn: Turn.to_map(turn),
        interrupted_by_runner: live.interrupted_by_runner or status == "cancelled"
    }
  end

  # ── Adapter events ────────────────────────────────────────────────────

  defp handle_adapter_event(live, %{type: :native_session, native_session_id: sid}) do
    now = System.system_time(:millisecond)
    session = %{live.session | native_session_id: sid, updated_at: now}
    {_, journal} = Journal.append(live.journal, Protocol.session_event(session))
    %{live | native_session_id: sid, session: session, journal: journal}
  end

  defp handle_adapter_event(live, %{type: :item, item: item}) do
    turn_id = (live.turn && live.turn.turn_id) || "turn"
    {_, journal} = Journal.append(live.journal, Protocol.item_event(turn_id, item))
    %{live | journal: journal, transcript: upsert(live.transcript, item)}
  end

  defp handle_adapter_event(live, %{type: :delta, item_id: item_id, text: text}) do
    turn_id = (live.turn && live.turn.turn_id) || "turn"
    {_, journal} = Journal.append(live.journal, Protocol.delta_event(turn_id, item_id, text))

    transcript =
      Enum.map(live.transcript, fn
        %{"id" => ^item_id, "text" => existing} = item when is_binary(existing) ->
          %{item | "text" => existing <> text}

        item ->
          item
      end)

    %{live | journal: journal, transcript: transcript}
  end

  defp handle_adapter_event(live, %{
         type: :reasoning_clamped,
         model: model,
         requested: requested,
         applied: applied
       }) do
    {_, journal} =
      Journal.append(
        live.journal,
        Protocol.notice_event("reasoning_clamped", model, requested, applied)
      )

    %{live | journal: journal}
  end

  defp handle_adapter_event(live, _event), do: live

  # ── Helpers ───────────────────────────────────────────────────────────

  defp put_session(state, chat_id, live) do
    %{state | sessions: Map.put(state.sessions, chat_id, live)}
  end

  defp find_chat_by_adapter(state, adapter_pid) do
    Enum.find_value(state.sessions, fn {chat_id, live} ->
      if live.adapter_pid == adapter_pid, do: chat_id
    end)
  end

  defp session_map(live) do
    live.session
    |> Map.put(:cursor, Journal.cursor(live.journal))
    |> Protocol.Session.to_map()
    |> Map.put("pendingApprovals", Map.keys(live.approvals))
    |> Map.put("activeTurn", live.turn && live.turn.turn_id)
  end

  defp upsert(items, %{"id" => id} = item) do
    if Enum.any?(items, &(&1["id"] == id)) do
      Enum.map(items, fn existing ->
        if existing["id"] == id, do: Map.merge(existing, item), else: existing
      end)
    else
      items ++ [item]
    end
  end

  defp upsert(items, item), do: items ++ [item]

  defp safe_call(fun) do
    try do
      fun.()
    rescue
      _ -> :ok
    catch
      _, _ -> :ok
    end
  end
end
