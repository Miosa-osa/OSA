defmodule OptimalSystemAgent.Harness.Adapters.Claude do
  @moduledoc """
  Claude Code adapter (stream-json control protocol), ported from Miosa
  Desktop's `adapters/claude/adapter.ts`.

  Spawns `claude --print --output-format stream-json --input-format stream-json
  --verbose ...` (or a fake CLI script via `:command`/`:args` in tests), sends
  user messages as stream-json lines, normalizes assistant/tool/stream events
  into AgentItem-like maps, answers `can_use_tool` control requests through
  the host's approval flow, and resumes native sessions with `--resume`.
  """

  @behaviour OptimalSystemAgent.Harness.Adapter

  use GenServer
  require Logger

  alias OptimalSystemAgent.Harness.AdapterHost
  alias OptimalSystemAgent.Harness.Adapters.Claude.Normalize
  alias OptimalSystemAgent.Harness.Transport.ChildProcess

  @call_timeout 600_000

  defstruct [
    :options,
    :host,
    :child,
    :child_monitor,
    :normalizer,
    :turn,
    :native_session_id,
    :closed,
    :control_seq,
    pending_approvals: %{},
    stderr: []
  ]

  # ── Adapter behaviour ─────────────────────────────────────────────────

  @impl true
  def harness, do: "claude"

  @impl true
  def open(options, host) when is_map(options) and is_pid(host) do
    GenServer.start(__MODULE__, {options, host})
  end

  @impl true
  def prompt(pid, turn) do
    GenServer.call(pid, {:prompt, turn}, @call_timeout)
  catch
    :exit, reason -> %{status: :failed, error: "Claude session unavailable: #{inspect(reason)}"}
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
        config_dir =
          Keyword.get(options, :config_dir) ||
            System.get_env("CLAUDE_CONFIG_DIR") ||
            Path.join(System.user_home!(), ".claude")

        pattern = Path.join([config_dir, "projects", "**", "#{native_session_id}.jsonl"])
        Path.wildcard(pattern) != []
    end
  end

  @impl true
  def status(options \\ []) do
    command = Keyword.get(options, :command) || System.find_executable("claude") || "claude"

    %{
      harness: "claude",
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
    command = options[:command] || System.find_executable("claude") || "claude"
    args = options[:args] || default_args(options)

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
           normalizer: Normalize.new(),
           native_session_id: options[:resume],
           closed: false,
           control_seq: 0
         }}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  defp default_args(options) do
    base = [
      "--print",
      "--output-format",
      "stream-json",
      "--input-format",
      "stream-json",
      "--verbose"
    ]

    base =
      if is_binary(options[:resume]) and options[:resume] != "" do
        base ++ ["--resume", options[:resume]]
      else
        base
      end

    base =
      if is_binary(options[:model]) and options[:model] not in ["", "default"] do
        base ++ ["--model", options[:model]]
      else
        base
      end

    base ++ ["--permission-prompt-tool", "stdio"] ++ (options[:extra_args] || [])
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
        {:reply, %{status: :failed, error: "The Claude Code session has ended."}, state}

      state.turn != nil ->
        {:reply, %{status: :failed, error: "A turn is already running."}, state}

      true ->
        turn = normalize_turn(turn)
        uuid = uuid()

        content =
          if turn[:task_framing] not in [nil, ""] do
            [
              %{"type" => "text", "text" => turn.text},
              %{"type" => "text", "text" => turn.task_framing}
            ]
          else
            turn.text
          end

        line =
          Jason.encode!(%{
            "type" => "user",
            "message" => %{"role" => "user", "content" => content},
            "parent_tool_use_id" => nil,
            "uuid" => uuid
          })

        ChildProcess.send_line(state.child, line)
        turn_state = %{turn_id: turn.turn_id, from: from, interrupted: false, timer: nil}
        {:noreply, %{state | turn: turn_state}}
    end
  end

  def handle_call(:interrupt, _from, state) do
    state =
      case state.turn do
        nil ->
          state

        turn ->
          turn = %{turn | interrupted: true}
          send_interrupt(state)
          timer = Process.send_after(self(), {:interrupt_timeout, turn.turn_id}, 2_000)
          %{state | turn: %{turn | timer: timer}}
      end

    {:reply, :ok, state}
  end

  def handle_call(:close, _from, state) do
    state = cancel_active_turn(state, "Session closed")
    if state.child, do: ChildProcess.close(state.child)
    {:stop, :normal, :ok, %{state | child: nil, closed: true}}
  end

  def handle_call(:native_session_id, _from, state) do
    {:reply, state.native_session_id, state}
  end

  @impl true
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
          %{status: :failed, error: "Claude Code exited before finishing (#{inspect(status)})"}
      end

    state = %{state | child: nil}

    state =
      if outcome do
        end_turn(state, outcome)
      else
        state
      end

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
          _ -> %{status: :failed, error: "Claude Code process ended: #{inspect(reason)}"}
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
        response =
          if AdapterHost.approved?(answer) do
            %{"behavior" => "allow", "updatedInput" => pending.input}
          else
            %{
              "behavior" => "deny",
              "message" => answer["note"] || "The person denied this."
            }
          end

        line =
          Jason.encode!(%{
            "type" => "control_response",
            "response" => %{
              "subtype" => "success",
              "request_id" => pending.request_id,
              "response" => response
            }
          })

        ChildProcess.send_line(state.child, line)
        {:noreply, %{state | pending_approvals: rest}}
    end
  end

  def handle_info({:interrupt_timeout, turn_id}, %{turn: %{turn_id: turn_id} = turn} = state) do
    state = %{state | turn: %{turn | interrupted: true}}
    {:noreply, end_turn(state, %{status: :cancelled, error: nil})}
  end

  def handle_info({:interrupt_timeout, _turn_id}, state), do: {:noreply, state}

  def handle_info(_other, state), do: {:noreply, state}

  # ── Line handling ─────────────────────────────────────────────────────

  defp handle_line(line, state) do
    case Jason.decode(line) do
      {:ok, %{"type" => "control_request"} = message} ->
        handle_control_request(message, state)

      {:ok, %{} = message} ->
        {events, normalizer} = Normalize.handle(state.normalizer, message)
        state = emit_events(%{state | normalizer: normalizer}, events)

        if message["type"] == "result" do
          finish_from_result(state, message)
        else
          state
        end

      _ ->
        state
    end
  end

  defp finish_from_result(state, message) do
    {stop_events, normalizer} = Normalize.stop_open_tools(state.normalizer)
    state = emit_events(%{state | normalizer: normalizer}, stop_events)

    outcome =
      cond do
        match?(%{interrupted: true}, state.turn) ->
          %{status: :cancelled, error: nil}

        message["is_error"] == true or
            (is_binary(message["subtype"]) and message["subtype"] not in ["success"]) ->
          error =
            cond do
              is_binary(message["result"]) and message["result"] != "" -> message["result"]
              is_binary(message["error"]) -> Normalize.error_text(message["error"])
              true -> "Claude Code ended the turn with an error."
            end

          %{status: :failed, error: error}

        true ->
          %{status: :completed, error: nil}
      end

    end_turn(state, outcome)
  end

  defp handle_control_request(
         %{"request_id" => request_id, "request" => request} = _message,
         state
       ) do
    case request do
      %{"subtype" => "can_use_tool"} ->
        tool_name = to_string(request["tool_name"] || "tool")
        input = if is_map(request["input"]), do: request["input"], else: %{}
        {verb, target} = Normalize.describe_tool(tool_name, input)
        preview = input |> Jason.encode!() |> String.slice(0, 2000)

        summary = if target != "", do: "#{verb} #{target}", else: verb

        ref = make_ref()

        state = %{
          state
          | pending_approvals:
              Map.put(state.pending_approvals, ref, %{
                request_id: request_id,
                tool_name: tool_name,
                input: input
              })
        }

        AdapterHost.request_approval(state.host, self(), ref, %{
          tool_name: tool_name,
          summary: summary,
          input_preview: preview
        })

        state

      other ->
        send_control_error(
          state,
          request_id,
          "Unsupported control request: #{inspect(other["subtype"])}"
        )

        state
    end
  end

  defp handle_control_request(message, state) do
    if message["request_id"],
      do: send_control_error(state, message["request_id"], "Invalid control request")

    state
  end

  defp send_control_error(state, request_id, message) do
    line =
      Jason.encode!(%{
        "type" => "control_response",
        "response" => %{
          "subtype" => "error",
          "request_id" => request_id,
          "error" => message
        }
      })

    ChildProcess.send_line(state.child, line)
  end

  defp send_interrupt(state) do
    seq = state.control_seq + 1

    line =
      Jason.encode!(%{
        "type" => "control_request",
        "request_id" => "osa-interrupt-#{seq}",
        "request" => %{"subtype" => "interrupt"}
      })

    ChildProcess.send_line(state.child, line)
  end

  defp emit_events(state, events) do
    Enum.reduce(events, state, fn event, st ->
      case event do
        %{type: :native_session, native_session_id: sid} ->
          AdapterHost.emit(st.host, self(), event)
          %{st | native_session_id: sid}

        _ ->
          AdapterHost.emit(st.host, self(), event)
          st
      end
    end)
  end

  defp end_turn(%{turn: nil} = state, _outcome), do: state

  defp end_turn(%{turn: turn} = state, outcome) do
    if turn.timer, do: Process.cancel_timer(turn.timer)
    GenServer.reply(turn.from, outcome)
    %{state | turn: nil}
  end

  defp cancel_active_turn(%{turn: nil} = state, _reason), do: state

  defp cancel_active_turn(state, reason) do
    end_turn(state, %{status: :cancelled, error: reason})
  end

  defp normalize_turn(turn) do
    turn = if is_map(turn), do: turn, else: %{}

    %{
      turn_id:
        to_string(
          turn[:turn_id] || turn["turn_id"] || "turn-#{System.unique_integer([:positive])}"
        ),
      text: to_string(turn[:text] || turn["text"] || ""),
      task_framing: turn[:task_framing] || turn["task_framing"],
      settings: turn[:settings] || turn["settings"] || %{},
      model: turn[:model] || turn["model"]
    }
  end

  defp uuid do
    :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
  end
end
