defmodule OptimalSystemAgent.Tools.Builtins.ExecCommand.Tool do
  @moduledoc """
  `exec_command` — persistent command session tool (Codex `exec_command` +
  `write_stdin` equivalent).

  Actions (inferred when omitted):

    * `start` (`command`) — spawn a command, yield up to `yield_time_ms`
      (default 10s, 250ms..30s), return output and a `session_id` if still
      running.
    * `write` (`session_id`, `chars`) — write to stdin then yield (default
      250ms, 250ms..30s).
    * `read` (`session_id`) — poll for new output (empty yield defaults to 5s).
    * `kill` (`session_id`) — terminate the whole process group.

  Output per call is capped at `max_output_tokens` (default 10,000, ~4 chars
  per token) with 50/50 head/tail truncation. Up to 64 live sessions; idle
  sessions are capped by the Manager. Non-interactive (`TERM=dumb`); for
  screen/tty programs use the existing `pty_start`/`pty_send`/`pty_read` tools.
  """

  use OptimalSystemAgent.Tools.Behaviour

  alias OptimalSystemAgent.Agent.Safety.DangerousCommands
  alias OptimalSystemAgent.Tools.Builtins.ExecCommand.{Manager, Session}
  alias OptimalSystemAgent.Tools.UseContext

  @actions ~w(start read write kill)
  @default_yield_ms 10_000
  @default_read_yield_ms 5_000
  @default_write_yield_ms 250
  @default_max_output_tokens 10_000

  @impl true
  def name, do: "exec_command"

  @impl true
  def aliases, do: ["write_stdin", "shell_session", "exec_session"]

  @impl true
  def search_hint,
    do: "start a persistent shell command session, write stdin, read yielded output, kill it"

  @impl true
  def description do
    "Run a command in a persistent session: start (returns output + session_id if still running), read/poll new output, write chars to stdin, or kill the process group. Yields after yield_time_ms (default 10s) with output capped at max_output_tokens (default 10,000, head/tail truncated). Up to 64 sessions."
  end

  @impl true
  def prompt(_opts) do
    """
    ## exec_command (persistent sessions)

    Start a long-running or interactive command once and keep talking to it:

      {"action":"start","command":"npm run dev","yield_time_ms":10000}
        -> Chunk ID, Wall time, "Process running with session ID exec-1", Output
      {"action":"write","session_id":"exec-1","chars":"y\\n"}
      {"action":"read","session_id":"exec-1"}        # empty chars also polls
      {"action":"kill","session_id":"exec-1"}

    - `action` may be omitted: a `command` implies `start`; a `session_id` with
      non-empty `chars` implies `write`; otherwise `read`.
    - `yield_time_ms`: start default 10000 (250..30000); write default 250;
      empty read default 5000.
    - `max_output_tokens`: default 10000; output is truncated head/tail when it
      exceeds ~4 chars per token.
    - `workdir` (or `cwd`): working directory for `start`.
    - The child runs with a scrubbed deterministic environment (NO_COLOR=1,
      TERM=dumb, PAGER=cat) plus the startup shell snapshot.
    - For real TTY/editor/curses programs use `pty_start`, `pty_send`,
      `pty_read`, `pty_wait`, `pty_stop` instead.
    """
  end

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "action" => %{
          "type" => "string",
          "enum" => @actions,
          "description" => "start | read | write | kill (inferred when omitted)"
        },
        "command" => %{
          "type" => "string",
          "description" => "Command to run (action=start)"
        },
        "session_id" => %{
          "type" => "string",
          "description" => "Session ID returned by start (read/write/kill)"
        },
        "chars" => %{
          "type" => "string",
          "description" => "Characters to write to stdin (action=write); empty string polls"
        },
        "workdir" => %{
          "type" => "string",
          "description" => "Working directory for start (alias: cwd)"
        },
        "cwd" => %{
          "type" => "string",
          "description" => "Alias for workdir"
        },
        "yield_time_ms" => %{
          "type" => "integer",
          "description" => "Milliseconds to wait for output before yielding"
        },
        "max_output_tokens" => %{
          "type" => "integer",
          "description" => "Output token budget (default 10000; ~4 chars/token)"
        }
      }
    }
  end

  @impl true
  # Off unless the operator opts in (`OSA_EXPERIMENTAL_TOOLS=1`). It does not
  # yet follow `shell_execute` permission rules or sandbox routing.
  def available? do
    Application.get_env(:optimal_system_agent, :experimental_tools_enabled, false) === true
  end

  @impl true
  def should_defer?, do: false

  @impl true
  def always_load?, do: false

  @impl true
  def concurrency_safe?(_input, _ctx), do: false

  @impl true
  def read_only?(_input, _ctx), do: false

  @impl true
  def destructive?(_input, _ctx), do: false

  @impl true
  def open_world?(_input, _ctx), do: true

  @impl true
  def safety, do: :terminal

  @impl true
  def max_result_size_chars, do: 50_000

  @impl true
  def validate_input(input, _ctx) when is_map(input) do
    action = resolve_action(input)

    cond do
      is_nil(action) ->
        {:error, "Missing required parameter: command or session_id", -32_602}

      action not in @actions ->
        {:error, "action must be one of: #{Enum.join(@actions, ", ")}", -32_602}

      action == "start" and not non_empty_string?(input["command"]) ->
        {:error, "Missing required parameter: command", -32_602}

      action in ["read", "write", "kill"] and not non_empty_string?(input["session_id"]) ->
        {:error, "Missing required parameter: session_id", -32_602}

      action == "write" and not is_binary(input["chars"]) ->
        {:error, "write requires chars (string; empty string polls)", -32_602}

      true ->
        {:ok, Map.put(input, "action", action)}
    end
  end

  def validate_input(_, _ctx), do: {:error, "Input must be a map", -32_602}

  @impl true
  def check_permissions(%{"action" => "start", "command" => command} = input, _ctx)
      when is_binary(command) do
    case DangerousCommands.check_command(command) do
      {:blocked, reason} ->
        {:deny, "Blocked: #{reason}. Run it yourself if genuinely intended."}

      :ok ->
        {:allow, input}
    end
  end

  def check_permissions(%{"action" => "write", "chars" => chars} = input, _ctx)
      when is_binary(chars) do
    case DangerousCommands.check_command(chars) do
      {:blocked, reason} ->
        {:deny, "Blocked: #{reason}. Run it yourself if genuinely intended."}

      :ok ->
        {:allow, input}
    end
  end

  def check_permissions(input, _ctx), do: {:allow, input}

  @impl true
  def execute(input, %UseContext{} = ctx) do
    action = Map.get(input, "action") || resolve_action(input)
    yield_ms = resolve_yield_ms(action, input["yield_time_ms"])
    max_tokens = resolve_max_tokens(input["max_output_tokens"])

    case action do
      "start" ->
        start(input, ctx, yield_ms, max_tokens)

      "read" ->
        with_session(input["session_id"], fn pid ->
          pid |> Session.read(yield_ms, max_tokens) |> format_result()
        end)

      "write" ->
        with_session(input["session_id"], fn pid ->
          chars = Map.get(input, "chars", "")
          pid |> Session.write(chars, yield_ms, max_tokens) |> format_result()
        end)

      "kill" ->
        case Manager.kill(input["session_id"], "exec_command kill") do
          {:ok, result} ->
            {:ok, format_result(Map.put(result, :killed, true))}

          {:error, :not_found} ->
            {:error, "Unknown session_id: #{input["session_id"]}"}
        end

      other ->
        {:error, "Unsupported action: #{other}"}
    end
  end

  @impl true
  def execute(input), do: execute(input, UseContext.empty())

  @impl true
  def to_classifier_input(input) do
    %{action: input["action"], command: input["command"], session_id: input["session_id"]}
  end

  # ── Internals ────────────────────────────────────────────────────────────

  defp start(input, ctx, yield_ms, max_tokens) do
    command = String.trim(input["command"])
    workdir = resolve_workdir(input)

    if File.dir?(workdir) do
      opts = [
        cwd: workdir,
        yield_time_ms: yield_ms,
        max_output_tokens: max_tokens,
        owner_session_id: ctx.session_id
      ]

      case Manager.start(command, opts) do
        {:ok, _id, result} -> {:ok, format_result(result)}
        {:error, reason} -> {:error, reason}
      end
    else
      {:error, "workdir does not exist: #{workdir}"}
    end
  end

  defp with_session(session_id, fun) do
    case Manager.lookup(session_id) do
      {:ok, pid} ->
        try do
          {:ok, fun.(pid)}
        catch
          :exit, _ -> {:error, "Session #{session_id} is no longer running"}
        end

      {:error, :not_found} ->
        {:error, "Unknown session_id: #{session_id}"}
    end
  end

  defp resolve_action(input) do
    cond do
      is_binary(input["action"]) and input["action"] != "" ->
        input["action"]

      non_empty_string?(input["command"]) ->
        "start"

      non_empty_string?(input["session_id"]) and is_binary(input["chars"]) and
          input["chars"] != "" ->
        "write"

      non_empty_string?(input["session_id"]) ->
        "read"

      true ->
        nil
    end
  end

  defp resolve_workdir(input) do
    candidate = input["workdir"] || input["cwd"]

    cond do
      is_binary(candidate) and candidate != "" ->
        Path.expand(candidate)

      true ->
        case OptimalSystemAgent.Workspace.Cwd.get() do
          dir when is_binary(dir) and dir != "" -> dir
          _ -> File.cwd!()
        end
    end
  rescue
    _ -> File.cwd!()
  end

  @doc false
  def resolve_yield_ms("start", nil), do: clamp(@default_yield_ms, 250, 30_000)
  def resolve_yield_ms("read", nil), do: clamp(@default_read_yield_ms, 250, 300_000)
  def resolve_yield_ms("write", nil), do: clamp(@default_write_yield_ms, 250, 30_000)
  def resolve_yield_ms("kill", _), do: 0

  def resolve_yield_ms("read", value), do: clamp(value, 250, 300_000)
  def resolve_yield_ms(_action, value), do: clamp(value, 250, 30_000)

  defp resolve_max_tokens(nil), do: @default_max_output_tokens
  defp resolve_max_tokens(value), do: clamp(value, 100, 50_000)

  defp clamp(value, min, max) when is_integer(value), do: value |> max(min) |> min(max)
  defp clamp(_, min, _max), do: min

  defp non_empty_string?(value), do: is_binary(value) and String.trim(value) != ""

  @doc false
  def format_result(result) do
    status_line =
      cond do
        Map.get(result, :killed) == true ->
          "Process killed (session ID #{result.session_id})"

        result.exit_code != nil ->
          "Process exited with code #{result.exit_code}"

        true ->
          "Process running with session ID #{result.session_id}"
      end

    output = Map.get(result, :output, "")

    """
    Chunk ID: #{Map.get(result, :chunk_id, 0)}
    Wall time: #{format_seconds(Map.get(result, :wall_time_seconds, 0.0))} seconds
    #{status_line}
    Original token count: #{Map.get(result, :original_token_count, 0)}
    Output:
    #{output}
    """
    |> String.trim_trailing()
  end

  defp format_seconds(seconds) when is_number(seconds) do
    :erlang.float_to_binary(seconds * 1.0, decimals: 4)
  end

  defp format_seconds(_), do: "0.0000"
end
