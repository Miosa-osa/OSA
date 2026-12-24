defmodule OptimalSystemAgent.Harness.Adapters.Codex do
  @moduledoc """
  Codex adapter: one `codex app-server` child per Chat, newline-delimited
  JSON-RPC over stdio, ported from Miosa Desktop's `adapters/codex/index.ts`.

  Runs `initialize` -> `thread/start` (or `thread/resume`) -> `turn/start`,
  normalizes notifications into AgentItem-like maps, routes command /
  file-change / MCP-tool / question approval requests through the host, and
  supports `turn/interrupt`.
  """

  @behaviour OptimalSystemAgent.Harness.Adapter

  use GenServer
  require Logger

  alias OptimalSystemAgent.Harness.AdapterHost
  alias OptimalSystemAgent.Harness.Adapters.Codex.{Normalize, Rpc}
  alias OptimalSystemAgent.Harness.Transport.ChildProcess

  @call_timeout 600_000
  @rpc_timeout 15_000

  defstruct [
    :options,
    :host,
    :child,
    :child_monitor,
    :rpc,
    :normalizer,
    :turn,
    :thread_id,
    :native_session_id,
    :closed,
    pending_approvals: %{}
  ]

  # ── Adapter behaviour ─────────────────────────────────────────────────

  @impl true
  def harness, do: "codex"

  @impl true
  def open(options, host) when is_map(options) and is_pid(host) do
    GenServer.start(__MODULE__, {options, host})
  end

  @impl true
  def prompt(pid, turn) do
    GenServer.call(pid, {:prompt, turn}, @call_timeout)
  catch
    :exit, reason -> %{status: :failed, error: "Codex session unavailable: #{inspect(reason)}"}
  end

  @impl true
  def interrupt(pid) do
    GenServer.call(pid, :interrupt, 5_000)
  catch
    :exit, _ -> :ok
  end

  @impl true
  def close(pid) do
    GenServer.call(pid, :close, 5_000)
  catch
    :exit, _ -> :ok
  end

  @impl true
  def alive?(pid) when is_pid(pid), do: Process.alive?(pid)
  def alive?(_), do: false

  @impl true
  def session_exists?(native_session_id, cwd, options \\ []) do
    case Keyword.get(options, :session_exists) do
      fun when is_function(fun, 2) ->
        fun.(native_session_id, cwd)

      fun when is_function(fun, 1) ->
        fun.(native_session_id)

      _ ->
        home =
          Keyword.get(options, :codex_home) || System.get_env("CODEX_HOME") ||
            Path.join(System.user_home!(), ".codex")

        pattern = Path.join([home, "sessions", "**", "*#{native_session_id}*"])
        Path.wildcard(pattern) != []
    end
  end

  @impl true
  def status(options \\ []) do
    command = Keyword.get(options, :command) || System.find_executable("codex") || "codex"

    %{
      harness: "codex",
      installed: System.find_executable(command) != nil or File.exists?(command),
      version: nil,
      logged_in: nil,
      account: nil
    }
  end

  # ── GenServer ─────────────────────────────────────────────────────────

  @impl true
  def init({options, host}) do
    Process.flag(:trap_exit, true)
    options = normalize_options(options)
    command = options[:command] || System.find_executable("codex") || "codex"
    args = options[:args] || ["app-server"] ++ (options[:extra_args] || [])

    case ChildProcess.start_link(
           command: command,
           args: args,
           cd: options[:cwd],
           env: options[:env] || %{},
           notify: self()
         ) do
      {:ok, child} ->
        Process.unlink(child)
        monitor = Process.monitor(child)

        {:ok,
         %__MODULE__{
           options: options,
           host: host,
           child: child,
           child_monitor: monitor,
           rpc: Rpc.new(),
           normalizer: Normalize.new(),
           native_session_id: options[:resume],
           closed: false
         }}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  defp normalize_options(options) do
    Map.new(options, fn
      {k, v} when is_binary(k) -> {String.to_atom(k), v}
      {k, v} -> {k, v}
    end)
  end

  @impl true
  def handle_call({:prompt, turn}, from, state) do
    cond do
      state.closed ->
        {:reply, %{status: :failed, error: "The Codex session has ended."}, state}

      state.turn != nil ->
        {:reply, %{status: :failed, error: "A turn is already running."}, state}

      true ->
        turn = normalize_turn(turn)

        turn_state = %{
          turn_id: turn.turn_id,
          from: from,
          codex_turn_id: nil,
          interrupted: false,
          timer: nil,
          text: turn.text,
          settings: turn.settings,
          model: turn.model
        }

        state = %{state | turn: turn_state}

        if state.thread_id do
          {:noreply, send_turn_start(state, state.thread_id, turn_state)}
        else
          pid = self()
          options = state.options
          Task.start(fn -> send(pid, {:codex_handshake_done, handshake(pid, options)}) end)
          {:noreply, state}
        end
    end
  end

  def handle_call({:rpc_call, method, params, _timeout}, from, state) do
    {id, line, rpc} = Rpc.request(state.rpc, method, params)
    ChildProcess.send_line(state.child, line)
    rpc = %{rpc | pending: Map.put(rpc.pending, id, {:call, from})}
    {:noreply, %{state | rpc: rpc}}
  end

  def handle_call({:rpc_notify, method, params}, _from, state) do
    line =
      if is_nil(params),
        do: Rpc.encode_notification(method),
        else: Rpc.encode_notification(method, params)

    ChildProcess.send_line(state.child, line)
    {:reply, :ok, state}
  end

  def handle_call(:interrupt, _from, state) do
    state =
      case state.turn do
        nil ->
          state

        turn ->
          turn = %{turn | interrupted: true}
          send_interrupt(state, turn)
          timer = Process.send_after(self(), {:interrupt_timeout, turn.turn_id}, 2_000)
          %{state | turn: %{turn | timer: timer}}
      end

    {:reply, :ok, state}
  end

  def handle_call(:close, _from, state) do
    state = end_turn(state, %{status: :cancelled, error: "Session closed"})
    if state.child, do: ChildProcess.close(state.child)
    {:stop, :normal, :ok, %{state | child: nil, closed: true}}
  end

  @impl true
  def handle_info({:codex_handshake_done, {:ok, thread_id}}, state) do
    thread_id = thread_id || state.native_session_id
    AdapterHost.emit(state.host, self(), %{type: :native_session, native_session_id: thread_id})
    state = %{state | thread_id: thread_id, native_session_id: thread_id}

    state =
      case state.turn do
        nil -> state
        turn -> send_turn_start(state, thread_id, turn)
      end

    {:noreply, state}
  end

  def handle_info({:codex_handshake_done, {:error, reason}}, state) do
    {:noreply,
     end_turn(state, %{status: :failed, error: "Codex handshake failed: #{inspect(reason)}"})}
  end

  def handle_info({:harness_child, child, {:line, line}}, %{child: child} = state) do
    {:noreply, handle_line(line, state)}
  end

  def handle_info({:harness_child, child, {:exit, status}}, %{child: child} = state) do
    outcome =
      case state.turn do
        %{interrupted: true} ->
          %{status: :cancelled, error: nil}

        nil ->
          nil

        _ ->
          %{
            status: :failed,
            error: "codex app-server exited before finishing (#{inspect(status)})"
          }
      end

    state = %{state | child: nil}
    state = if outcome, do: end_turn(state, outcome), else: state
    {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{child_monitor: ref} = state) do
    if state.child == nil do
      {:noreply, state}
    else
      outcome =
        case state.turn do
          %{interrupted: true} -> %{status: :cancelled, error: nil}
          nil -> nil
          _ -> %{status: :failed, error: "codex app-server ended: #{inspect(reason)}"}
        end

      state = %{state | child: nil, child_monitor: nil}
      state = if outcome, do: end_turn(state, outcome), else: state
      {:noreply, state}
    end
  end

  def handle_info({:harness_approval_answer, ref, answer}, state) do
    case Map.pop(state.pending_approvals, ref) do
      {nil, _} ->
        {:noreply, state}

      {pending, rest} ->
        result =
          case pending.method do
            "request_user_input" ->
              %{"answers" => %{}}

            _ ->
              %{"decision" => if(AdapterHost.approved?(answer), do: "accept", else: "decline")}
          end

        ChildProcess.send_line(state.child, Rpc.encode_response(pending.rpc_id, result))
        {:noreply, %{state | pending_approvals: rest}}
    end
  end

  def handle_info({:interrupt_timeout, turn_id}, %{turn: %{turn_id: turn_id} = turn} = state) do
    state = %{state | turn: %{turn | interrupted: true}}
    {:noreply, end_turn(state, %{status: :cancelled, error: nil})}
  end

  def handle_info({:interrupt_timeout, _turn_id}, state), do: {:noreply, state}
  def handle_info(_other, state), do: {:noreply, state}

  # ── Handshake ─────────────────────────────────────────────────────────

  defp handshake(pid, options) do
    init_params = %{
      "clientInfo" => %{"name" => "osa", "title" => "OSA", "version" => "1.0"},
      "capabilities" => nil
    }

    with {:ok, _} <- rpc_call(pid, "initialize", init_params) do
      _ = GenServer.call(pid, {:rpc_notify, "initialized", nil}, 5_000)

      resume = options[:resume]

      result =
        if is_binary(resume) and resume != "" do
          case rpc_call(pid, "thread/resume", thread_params(options, resume)) do
            {:ok, res} -> {:ok, res}
            {:error, _} -> rpc_call(pid, "thread/start", thread_params(options, nil))
          end
        else
          rpc_call(pid, "thread/start", thread_params(options, nil))
        end

      case result do
        {:ok, res} ->
          case res do
            %{"thread" => %{"id" => id}} when is_binary(id) -> {:ok, id}
            _ -> {:error, :missing_thread_id}
          end

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp rpc_call(pid, method, params) do
    GenServer.call(pid, {:rpc_call, method, params, @rpc_timeout}, @rpc_timeout)
  catch
    :exit, {:timeout, _} -> {:error, "RPC #{method} timed out"}
    :exit, reason -> {:error, reason}
  end

  defp thread_params(options, thread_id) do
    settings = options[:settings] || %{}
    {approval, sandbox} = policy(settings)

    %{
      "model" => options[:model],
      "cwd" => options[:cwd],
      "approvalPolicy" => approval,
      "sandbox" => sandbox
    }
    |> then(fn p -> if thread_id, do: Map.put(p, "threadId", thread_id), else: p end)
  end

  defp policy(settings) do
    mode = settings["interactionMode"] || settings[:interaction_mode] || "chat"
    autonomy = settings["autonomy"] || settings[:autonomy] || "low"

    cond do
      mode == "plan" -> {"untrusted", "read-only"}
      autonomy == "high" -> {"never", "danger-full-access"}
      true -> {"on-request", "workspace-write"}
    end
  end

  defp sandbox_policy(sandbox) do
    case sandbox do
      "read-only" ->
        %{"type" => "readOnly", "networkAccess" => false}

      "danger-full-access" ->
        %{"type" => "dangerFullAccess"}

      _ ->
        %{
          "type" => "workspaceWrite",
          "writableRoots" => [],
          "networkAccess" => false,
          "excludeTmpdirEnvVar" => false,
          "excludeSlashTmp" => false
        }
    end
  end

  defp send_turn_start(state, thread_id, turn) do
    {approval, sandbox} = policy(turn.settings || %{})
    normalizer = Normalize.begin_turn(state.normalizer, turn.turn_id)

    params =
      %{
        "threadId" => thread_id,
        "input" => [%{"type" => "text", "text" => turn.text, "text_elements" => []}],
        "approvalPolicy" => approval,
        "sandboxPolicy" => sandbox_policy(sandbox)
      }
      |> then(fn p ->
        if is_binary(turn.model) and turn.model != "",
          do: Map.put(p, "model", turn.model),
          else: p
      end)

    {id, line, rpc} = Rpc.request(state.rpc, "turn/start", params)
    ChildProcess.send_line(state.child, line)
    rpc = %{rpc | pending: Map.put(rpc.pending, id, {:turn_start, turn.turn_id})}
    %{state | rpc: rpc, normalizer: normalizer}
  end

  defp send_interrupt(state, turn) do
    params = %{
      "threadId" => state.thread_id || "",
      "turnId" => turn.codex_turn_id || turn.turn_id
    }

    {_id, line, rpc} = Rpc.request(state.rpc, "turn/interrupt", params)
    ChildProcess.send_line(state.child, line)
    rpc
  end

  # ── Incoming lines ────────────────────────────────────────────────────

  defp handle_line(line, state) do
    case Rpc.parse_line(line) do
      {:notification, method, params} ->
        handle_notification(method, params || %{}, state)

      {:request, id, method, params} ->
        handle_server_request(id, method, params || %{}, state)

      {:response, id, result} ->
        handle_response(id, result, state)

      {:response_error, id, error} ->
        handle_response_error(id, error, state)

      :ignore ->
        state
    end
  end

  defp handle_notification("turn/started", params, state) do
    turn_id = get_in(params, ["turn", "id"])

    state =
      if is_binary(turn_id) and state.turn,
        do: %{state | turn: %{state.turn | codex_turn_id: turn_id}},
        else: state

    state
  end

  defp handle_notification("turn/completed", params, state) do
    outcome = Normalize.outcome(params["turn"] || %{})
    end_turn(state, outcome)
  end

  defp handle_notification(method, params, state) do
    {events, normalizer} = Normalize.notification(state.normalizer, method, params)
    state = %{state | normalizer: normalizer}

    Enum.each(events, fn event ->
      AdapterHost.emit(state.host, self(), event)
    end)

    state
  end

  defp handle_server_request(id, method, params, state) do
    if method in [
         "item/commandExecution/requestApproval",
         "item/fileChange/requestApproval",
         "item/mcpToolCall/requestApproval",
         "request_user_input"
       ] do
      request = Normalize.approval_request(method, params, state.normalizer)
      ref = make_ref()

      state = %{
        state
        | pending_approvals: Map.put(state.pending_approvals, ref, %{rpc_id: id, method: method})
      }

      AdapterHost.request_approval(state.host, self(), ref, request)
      state
    else
      ChildProcess.send_line(
        state.child,
        Rpc.encode_error(id, -32_601, "OSA does not handle #{method}")
      )

      state
    end
  end

  defp handle_response(id, result, state) do
    case Map.pop(state.rpc.pending, id) do
      {nil, _} ->
        state

      {{:call, from}, pending} ->
        GenServer.reply(from, {:ok, result})
        %{state | rpc: %{state.rpc | pending: pending}}

      {{:turn_start, _turn_id}, pending} ->
        state = %{state | rpc: %{state.rpc | pending: pending}}
        codex_turn_id = get_in(result, ["turn", "id"])

        if is_binary(codex_turn_id) and state.turn do
          %{state | turn: %{state.turn | codex_turn_id: codex_turn_id}}
        else
          state
        end
    end
  end

  defp handle_response_error(id, error, state) do
    case Map.pop(state.rpc.pending, id) do
      {nil, _} ->
        state

      {{:call, from}, pending} ->
        GenServer.reply(from, {:error, error})
        %{state | rpc: %{state.rpc | pending: pending}}

      {{:turn_start, _turn_id}, pending} ->
        state = %{state | rpc: %{state.rpc | pending: pending}}

        message =
          if is_map(error),
            do: error["message"] || "Codex rejected turn/start",
            else: inspect(error)

        end_turn(state, %{status: :failed, error: message})
    end
  end

  defp end_turn(%{turn: nil} = state, _outcome), do: state

  defp end_turn(%{turn: turn} = state, outcome) do
    if turn.timer, do: Process.cancel_timer(turn.timer)
    GenServer.reply(turn.from, outcome)
    %{state | turn: nil}
  end

  defp normalize_turn(turn) do
    turn = if is_map(turn), do: turn, else: %{}

    %{
      turn_id:
        to_string(
          turn[:turn_id] || turn["turn_id"] || "turn-#{System.unique_integer([:positive])}"
        ),
      text: to_string(turn[:text] || turn["text"] || ""),
      settings: turn[:settings] || turn["settings"] || %{},
      model: turn[:model] || turn["model"]
    }
  end
end
