defmodule OptimalSystemAgent.Tools.Builtins.ExecCommand.Session do
  @moduledoc """
  One persistent command session behind `exec_command` (Codex
  `exec_command` + `write_stdin` equivalent).

  Spawns the command through the platform shell in its own process group,
  accumulates output produced since the last read, and supports:

    * `read/3` — yield up to `yield_time_ms` for new output or exit
    * `write/4` — write chars to stdin, then yield
    * `kill/2` — terminate the whole process group (TERM then KILL)
    * `snapshot/1` — status + pending byte count

  Output is returned per chunk with a 50/50 head/tail cap (default 10,000
  tokens, ~4 chars/token), matching Codex's unified exec contract. The child
  gets a deterministic environment layered under `OS.Env` scrub and the
  startup `ShellSnapshot` environment.
  """

  use GenServer

  alias OptimalSystemAgent.Agent.ShellSnapshot
  alias OptimalSystemAgent.OS.ProcessGroup
  alias OptimalSystemAgent.OS.Shell

  @max_pending_bytes 4_194_304
  @retire_ms 600_000

  @deterministic_env [
    {"NO_COLOR", "1"},
    {"TERM", "dumb"},
    {"LANG", "C.UTF-8"},
    {"LC_CTYPE", "C.UTF-8"},
    {"LC_ALL", "C.UTF-8"},
    {"COLORTERM", ""},
    {"PAGER", "cat"},
    {"GIT_PAGER", "cat"},
    {"GH_PAGER", "cat"},
    {"OSA_CI", "1"}
  ]

  defstruct [
    :id,
    :command,
    :cwd,
    :port,
    :os_pid,
    :wrapper?,
    :owner_session_id,
    :started_at,
    pending: "",
    pending_bytes: 0,
    exited?: false,
    exit_code: nil,
    chunk_seq: 0,
    killed?: false
  ]

  # ── Public API ───────────────────────────────────────────────────────────

  def start(id, command, opts \\ []) do
    GenServer.start(__MODULE__, {id, command, opts})
  end

  def read(pid, yield_ms, max_tokens) do
    GenServer.call(pid, {:read, yield_ms, max_tokens}, yield_ms + 5_000)
  end

  def write(pid, chars, yield_ms, max_tokens) do
    GenServer.call(pid, {:write, chars, yield_ms, max_tokens}, yield_ms + 5_000)
  end

  def kill(pid, reason \\ "requested") do
    GenServer.call(pid, {:kill, reason}, 10_000)
  end

  def snapshot(pid), do: GenServer.call(pid, :snapshot, 5_000)

  # ── GenServer ────────────────────────────────────────────────────────────

  @impl true
  def init({id, command, opts}) do
    cwd = Keyword.get(opts, :cwd) || File.cwd!()
    shell = Shell.executable()
    args = Shell.port_flags() ++ [command <> " 2>&1"]
    plan = ProcessGroup.spawn_plan(shell, args)
    env = ShellSnapshot.env(@deterministic_env)

    port =
      Port.open(
        {:spawn_executable, plan.exe},
        [
          :binary,
          :exit_status,
          :hide,
          {:args, plan.args},
          {:cd, cwd},
          {:env, env}
        ]
      )

    os_pid =
      case Port.info(port, :os_pid) do
        {:os_pid, pid} -> pid
        _ -> nil
      end

    state = %__MODULE__{
      id: id,
      command: command,
      cwd: cwd,
      port: port,
      os_pid: os_pid,
      wrapper?: plan.group?,
      owner_session_id: Keyword.get(opts, :owner_session_id),
      started_at: System.monotonic_time(:millisecond)
    }

    {:ok, state}
  rescue
    e -> {:stop, Exception.message(e)}
  end

  @impl true
  def handle_info({port, {:data, data}}, %{port: port} = state) do
    {:noreply, append_output(state, data)}
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    Process.send_after(self(), :retire, @retire_ms)
    {:noreply, %{state | exited?: true, exit_code: status}}
  end

  def handle_info(:retire, state) do
    {:stop, :normal, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def handle_call({:read, yield_ms, max_tokens}, _from, state) do
    {result, state} = wait_for_output(state, yield_ms, max_tokens)
    {:reply, result, state}
  end

  def handle_call({:write, chars, yield_ms, max_tokens}, _from, state) do
    state =
      if state.exited? or chars == "" do
        state
      else
        try do
          Port.command(state.port, chars)
          state
        rescue
          ArgumentError -> %{state | exited?: true}
        end
      end

    {result, state} = wait_for_output(state, yield_ms, max_tokens)
    {:reply, result, state}
  end

  def handle_call({:kill, _reason}, _from, state) do
    state = terminate_child(state)
    result = build_result(state, state.pending, state.pending_bytes, 10_000)
    {:stop, :normal, Map.put(result, :killed, true), %{state | pending: "", pending_bytes: 0}}
  end

  def handle_call(:snapshot, _from, state) do
    reply = %{
      id: state.id,
      command: state.command,
      cwd: state.cwd,
      running: not state.exited?,
      exit_code: state.exit_code,
      pending_bytes: state.pending_bytes,
      owner_session_id: state.owner_session_id,
      started_at: state.started_at
    }

    {:reply, reply, state}
  end

  @impl true
  def terminate(_reason, state) do
    if not state.exited?, do: terminate_child(state)
    close_port(state.port)
    :ok
  end

  # ── Output / wait ────────────────────────────────────────────────────────

  defp append_output(state, data) when is_binary(data) do
    pending = state.pending <> data

    if byte_size(pending) > @max_pending_bytes do
      half = div(@max_pending_bytes, 2)
      head = binary_part(pending, 0, half)
      tail = binary_part(pending, byte_size(pending) - half, half)
      omitted = byte_size(pending) - 2 * half
      pending = head <> "\n...[output buffer truncated #{omitted} bytes]...\n" <> tail
      %{state | pending: pending, pending_bytes: byte_size(pending)}
    else
      %{state | pending: pending, pending_bytes: byte_size(pending)}
    end
  end

  defp wait_for_output(state, yield_ms, max_tokens) do
    if state.pending != "" or state.exited? do
      state = drain_mailbox(state)
      deliver(state, max_tokens)
    else
      deadline = System.monotonic_time(:millisecond) + max(0, yield_ms)
      do_wait(state, deadline, max_tokens)
    end
  end

  # Wait for the process to exit or the yield deadline to elapse, accumulating
  # output as it arrives (Codex exec_command yield semantics: return at exit or
  # yield time, not at the first byte).
  defp do_wait(state, deadline, max_tokens) do
    if state.exited? do
      state = drain_mailbox(state)
      deliver(state, max_tokens)
    else
      remaining = deadline - System.monotonic_time(:millisecond)

      if remaining <= 0 do
        state = drain_mailbox_nonblocking(state)
        deliver(state, max_tokens)
      else
        receive do
          {port, {:data, data}} when port == state.port ->
            state = append_output(state, data)
            do_wait(state, deadline, max_tokens)

          {port, {:exit_status, status}} when port == state.port ->
            state = %{state | exited?: true, exit_code: status}
            Process.send_after(self(), :retire, @retire_ms)
            state = drain_mailbox(state)
            deliver(state, max_tokens)
        after
          remaining ->
            state = drain_mailbox_nonblocking(state)
            deliver(state, max_tokens)
        end
      end
    end
  end

  # Drain already-queued port messages without blocking so an exit status that
  # arrived right behind the data chunk is reflected in the same reply.
  defp drain_mailbox(state) do
    receive do
      {port, {:data, data}} when port == state.port ->
        state |> append_output(data) |> drain_mailbox()

      {port, {:exit_status, status}} when port == state.port ->
        Process.send_after(self(), :retire, @retire_ms)
        %{state | exited?: true, exit_code: status}
    after
      0 -> state
    end
  end

  defp drain_mailbox_nonblocking(state), do: drain_mailbox(state)

  defp deliver(state, max_tokens) do
    chunk = state.pending
    bytes = state.pending_bytes
    state = %{state | pending: "", pending_bytes: 0, chunk_seq: state.chunk_seq + 1}
    {build_result(state, chunk, bytes, max_tokens), state}
  end

  defp build_result(state, chunk, original_bytes, max_tokens) do
    cap_chars = max_tokens * 4
    output = cap_output(chunk, cap_chars)

    %{
      session_id: state.id,
      chunk_id: state.chunk_seq,
      output: output,
      original_token_count: div(original_bytes, 4),
      wall_time_seconds: (System.monotonic_time(:millisecond) - state.started_at) / 1000,
      exit_code: state.exit_code,
      running: not state.exited?,
      killed: state.killed?
    }
  end

  @doc false
  def cap_output(chunk, max_chars) when is_binary(chunk) do
    len = String.length(chunk)

    if len <= max_chars do
      chunk
    else
      head_len = div(max_chars, 2)
      tail_len = max_chars - head_len
      omitted = len - max_chars
      head = String.slice(chunk, 0, head_len)
      tail = String.slice(chunk, len - tail_len, tail_len)
      head <> "\n...[omitted #{omitted} chars]...\n" <> tail
    end
  end

  # ── Termination ──────────────────────────────────────────────────────────

  defp terminate_child(state) do
    if not state.exited? do
      terminate_os(state)
    end

    close_port(state.port)
    %{state | exited?: true, killed?: true}
  end

  defp terminate_os(%{os_pid: nil}), do: :ok

  defp terminate_os(%{os_pid: os_pid, wrapper?: wrapper?}) do
    case :os.type() do
      {:win32, _} ->
        _ =
          System.cmd("taskkill", ["/PID", to_string(os_pid), "/T", "/F"], stderr_to_stdout: true)

        :ok

      _ ->
        pgid =
          if wrapper? do
            ProcessGroup.resolve_pgid(os_pid)
          else
            ProcessGroup.pgid_of(os_pid)
          end

        case pgid do
          nil ->
            ProcessGroup.terminate_pid(os_pid, 500)

          pgid ->
            case ProcessGroup.terminate_group(pgid, 500) do
              :ok -> :ok
              {:error, :unsafe_pgid} -> ProcessGroup.terminate_pid(os_pid, 500)
            end
        end
    end
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp close_port(port) do
    Port.close(port)
  rescue
    ArgumentError -> :ok
  catch
    _, _ -> :ok
  end
end
