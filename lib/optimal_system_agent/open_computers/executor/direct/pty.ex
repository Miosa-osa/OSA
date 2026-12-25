defmodule OptimalSystemAgent.OpenComputers.Executor.Direct.Pty do
  @moduledoc """
  PTY executor for OpenComputers terminal sessions.

  Spawns a real interactive shell with a PTY on the host machine.
  Each session is independently tracked in a GenServer state map.

  ## Shell selection

  The requested shell is validated against an allowlist from
  `~/.osa/open_computers.toml` (key `[pty] allowed_shells`).

  Default allowlist (Unix): bash, sh, zsh, fish and the account's own `$SHELL`.
  The list keeps the platform from starting an arbitrary program as a "shell"; it is
  not a sandbox, since any shell can run anything its user can.
  Default allowlist (Windows): `["powershell.exe", "cmd.exe"]` — Windows
  ConPTY support is not yet implemented; `pty_error :pty_unavailable` is
  returned for all Windows PTY requests. See TODO: issue #51.

  ## PTY spawning (Unix)

  Uses `:erlexec` (`{:erlexec, "~> 2.0"}`) for PTY spawning with
  `:pty`, `:stdin`, `:stdout`, `:monitor` options. Initial geometry is
  set at spawn time and changed with `:exec.winsz/3`. The shell is a login
  shell, so it has the person's own PATH and aliases even when OSA was started
  by launchd or systemd with a bare environment.

  ## Backpressure

  At most 4 MiB of a session's output may wait to be sent. The session process
  reports every chunk it sent with `output_sent/2`. When the connection is
  slower than the shell, the chunk over the limit is dropped and a
  `pty_error :backpressure_overflow` is emitted (session remains open).

  ## Wire protocol

  Inbound frames (from FrameRouter):
    - `{:pty_open_request, %{session_id, shell, cols, rows, cwd, env}}`
    - `{:pty_input, %{session_id, data}}`
    - `{:pty_resize, %{session_id, cols, rows}}`
    - `{:pty_close, %{session_id, exit_code}}`

  Outbound frames (to FrameRouter):
    - `{:pty_opened, %{session_id, pid: self()}}`
    - `{:pty_output, %{session_id, data}}`
    - `{:pty_close, %{session_id, exit_code}}`
    - `{:pty_error, %{session_id, reason}}`
  """

  use GenServer
  require Logger

  alias OptimalSystemAgent.OpenComputers.FrameRouter

  @max_output_queue_bytes 4 * 1024 * 1024

  # ── Default shell allowlists ─────────────────────────────────────────────────

  @unix_default_shells ["/bin/bash", "/bin/sh", "/bin/zsh", "/usr/bin/fish"]
  @windows_default_shells ["powershell.exe", "cmd.exe"]

  # A new process sets its first size itself, a moment after it is started, and undoes a resize
  # that arrived before that. So the wanted size is set again; the same size twice does nothing.
  @settle_ms [150, 600, 2_000]

  # ── Public API ───────────────────────────────────────────────────────────────

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, %{}, Keyword.merge([name: __MODULE__], opts))
  end

  @doc "Route an inbound pty_* frame from the control plane."
  @spec handle_frame(term()) :: :ok
  def handle_frame(frame) do
    GenServer.cast(__MODULE__, {:inbound, frame})
  end

  @doc "`bytes` of a session's output left the queue: sent to the platform, or dropped with the connection."
  @spec output_sent(term(), non_neg_integer()) :: :ok
  def output_sent(session_id, bytes) do
    GenServer.cast(__MODULE__, {:output_sent, session_id, bytes})
  end

  # ── GenServer ────────────────────────────────────────────────────────────────

  @impl true
  def init(_opts) do
    # sessions: %{session_id => %{os_pid, port, queued_bytes}}
    {:ok, %{sessions: %{}}}
  end

  @impl true
  def handle_cast({:inbound, {:pty_open_request, payload}}, state) do
    session_id = payload[:session_id] || payload["session_id"]
    shell = payload[:shell] || payload["shell"] || default_shell()
    cols = payload[:cols] || payload["cols"] || 80
    rows = payload[:rows] || payload["rows"] || 24
    cwd = payload[:cwd] || payload["cwd"] || Path.expand("~")
    env = payload[:env] || payload["env"] || []

    case open_pty(session_id, shell, cols, rows, cwd, env) do
      {:ok, os_pid, port} ->
        Logger.info("[OC.Pty] opened session=#{session_id} shell=#{shell} pid=#{os_pid}")

        FrameRouter.send_frame({:pty_opened, %{session_id: session_id, pid: self()}})

        new_sessions =
          Map.put(state.sessions, session_id, %{
            os_pid: os_pid,
            port: port,
            queued_bytes: 0,
            size: {rows, cols}
          })

        for wait <- @settle_ms, do: Process.send_after(self(), {:settle_size, session_id}, wait)

        {:noreply, %{state | sessions: new_sessions}}

      {:error, reason} ->
        Logger.warning("[OC.Pty] open failed session=#{session_id} reason=#{reason}")
        FrameRouter.send_frame({:pty_error, %{session_id: session_id, reason: reason}})
        {:noreply, state}
    end
  end

  def handle_cast({:inbound, {:pty_input, payload}}, state) do
    session_id = payload[:session_id] || payload["session_id"]
    data = payload[:data] || payload["data"] || ""

    case Map.get(state.sessions, session_id) do
      nil ->
        Logger.debug("[OC.Pty] pty_input for unknown session=#{session_id}, dropping")
        {:noreply, state}

      %{os_pid: os_pid} ->
        send_to_os_pid(os_pid, data)
        {:noreply, state}
    end
  end

  def handle_cast({:inbound, {:pty_resize, payload}}, state) do
    session_id = payload[:session_id] || payload["session_id"]
    cols = payload[:cols] || payload["cols"] || 80
    rows = payload[:rows] || payload["rows"] || 24

    case Map.get(state.sessions, session_id) do
      nil ->
        {:noreply, state}

      %{os_pid: os_pid} ->
        set_size(os_pid, rows, cols)
        {:noreply, put_in(state.sessions[session_id].size, {rows, cols})}
    end
  end

  def handle_cast({:inbound, {:pty_close, payload}}, state) do
    session_id = payload[:session_id] || payload["session_id"]

    case Map.get(state.sessions, session_id) do
      nil ->
        {:noreply, state}

      %{os_pid: os_pid} ->
        # Send SIGHUP to the shell to trigger graceful shutdown
        try do
          :exec.kill(os_pid, :sighup)
        rescue
          e ->
            Logger.warning("[OpenComputers.Pty] pty_close sighup failed: #{Exception.message(e)}")
            :ok
        catch
          kind, reason ->
            Logger.warning(
              "[OpenComputers.Pty] pty_close sighup failed: #{inspect({kind, reason})}"
            )

            :ok
        end

        {:noreply, %{state | sessions: Map.delete(state.sessions, session_id)}}
    end
  end

  def handle_cast({:inbound, _frame}, state), do: {:noreply, state}

  def handle_cast({:output_sent, session_id, bytes}, state) do
    case state.sessions do
      %{^session_id => session} ->
        left = max(session.queued_bytes - bytes, 0)
        {:noreply, put_in(state.sessions[session_id], %{session | queued_bytes: left})}

      _ ->
        {:noreply, state}
    end
  end

  # ── Port / erlexec messages ──────────────────────────────────────────────────

  @impl true
  # erlexec stdout data
  def handle_info({:stdout, os_pid, data}, state) do
    session_id = find_session_by_os_pid(state.sessions, os_pid)

    if session_id do
      session = state.sessions[session_id]
      new_queued = session.queued_bytes + byte_size(data)

      if new_queued > @max_output_queue_bytes do
        Logger.warning("[OC.Pty] backpressure overflow session=#{session_id}, dropping chunk")

        FrameRouter.send_frame(
          {:pty_error, %{session_id: session_id, reason: :backpressure_overflow}}
        )

        # The dropped chunk never joined the queue, so the count stays — session stays open
        {:noreply, state}
      else
        FrameRouter.send_frame({:pty_output, %{session_id: session_id, data: data}})
        {:noreply, put_in(state.sessions[session_id].queued_bytes, new_queued)}
      end
    else
      {:noreply, state}
    end
  end

  # erlexec process down — {exit_status, N} on non-zero / SIGTERM;
  # :normal or :shutdown when the shell exits cleanly via PTY on some platforms.
  def handle_info({:DOWN, os_pid, :process, _, {:exit_status, status}}, state) do
    emit_pty_close(os_pid, exit_status_to_code(status), state)
  end

  def handle_info({:DOWN, os_pid, :process, _, :normal}, state) do
    emit_pty_close(os_pid, 0, state)
  end

  def handle_info({:DOWN, os_pid, :process, _, :shutdown}, state) do
    emit_pty_close(os_pid, 0, state)
  end

  def handle_info({:DOWN, os_pid, :process, _, {:shutdown, _}}, state) do
    emit_pty_close(os_pid, 0, state)
  end

  def handle_info({:settle_size, session_id}, state) do
    with %{os_pid: os_pid, size: {rows, cols}} <- state.sessions[session_id],
         do: set_size(os_pid, rows, cols)

    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # ── Private: PTY spawning ────────────────────────────────────────────────────

  defp open_pty(session_id, shell, cols, rows, cwd, env) do
    case :os.type() do
      {:win32, _} ->
        Logger.warning(
          "[OC.Pty] session=#{session_id} Windows ConPTY not yet supported (TODO: issue #51)"
        )

        {:error, :pty_unavailable}

      {:unix, _} ->
        open_unix_pty(session_id, shell, cols, rows, cwd, env)
    end
  end

  defp open_unix_pty(_session_id, shell, cols, rows, cwd, env) do
    # erlexec is started HERE, on first PTY use, not as an OTP dependency at
    # boot. Its port program refuses to run as root, and as an auto-started
    # dependency that failure took the whole application down inside every
    # root container. Degrading here costs a PTY session; degrading there cost
    # the entire agent. See OptimalSystemAgent.System.Erlexec.
    with :ok <- OptimalSystemAgent.System.Erlexec.ensure_started(),
         true <- shell_allowed?(shell),
         resolved when is_binary(resolved) <- System.find_executable(shell) || shell,
         true <- File.exists?(resolved) do
      # Build env list for erlexec
      exec_env =
        env
        |> Enum.flat_map(fn
          {k, v} -> [{"#{k}", "#{v}"}]
          %{"key" => k, "value" => v} -> [{"#{k}", "#{v}"}]
          _ -> []
        end)
        |> with_terminal_defaults()

      exec_opts =
        [
          :pty,
          :stdin,
          :stdout,
          # Shells write their prompt to stderr, and without echo nobody sees what they type.
          {:stderr, :stdout},
          :pty_echo,
          :monitor,
          {:cd, to_charlist(Path.expand(cwd))},
          {:winsz, {rows, cols}},
          {:env, exec_env}
        ]

      try do
        case :exec.run(to_charlist(resolved) ++ ~c" -l -i", exec_opts) do
          {:ok, _, os_pid} ->
            {:ok, os_pid, nil}

          {:error, _reason} ->
            {:error, :spawn_failed}
        end
      rescue
        _ -> {:error, :spawn_failed}
      catch
        _, _ -> {:error, :spawn_failed}
      end
    else
      # One of the words the platform knows: it drops a frame with any other one, and the person
      # would wait for a terminal that never comes instead of reading why.
      {:error, _erlexec_reason} -> {:error, :pty_unavailable}
      false -> {:error, :shell_not_allowed}
      _ -> {:error, :shell_not_allowed}
    end
  end

  # A service has no terminal of its own, so the shell would start without a type (no colours,
  # no clear, no editors) or with the one OSA itself was started from.
  defp with_terminal_defaults(env) do
    defaults =
      [{"TERM", "xterm-256color"}] ++
        if System.get_env("LANG") in [nil, ""], do: [{"LANG", default_locale()}], else: []

    Enum.reject(defaults, fn {name, _} -> List.keymember?(env, name, 0) end) ++ env
  end

  defp default_locale do
    if match?({:unix, :darwin}, :os.type()), do: "en_US.UTF-8", else: "C.UTF-8"
  end

  defp shell_allowed?(shell) do
    allowed = read_allowed_shells()
    # Match by exact path or basename
    shell in allowed or Path.basename(shell) in Enum.map(allowed, &Path.basename/1)
  end

  defp read_allowed_shells do
    config_dir =
      Application.get_env(:optimal_system_agent, :config_dir, "~/.osa")
      |> Path.expand()

    toml_path = Path.join(config_dir, "open_computers.toml")

    # Try TOML config first; fall back to platform defaults
    case File.read(toml_path) do
      {:ok, content} ->
        case parse_pty_allowed_shells(content) do
          [_ | _] = shells -> shells
          _ -> default_allowed_shells()
        end

      {:error, _} ->
        default_allowed_shells()
    end
  end

  # Minimal TOML parser for the [pty] allowed_shells key.
  # Handles: allowed_shells = ["/bin/bash", "/bin/sh"]
  defp parse_pty_allowed_shells(content) do
    content
    |> String.split("\n")
    |> Enum.drop_while(&(String.trim(&1) != "[pty]"))
    |> Enum.drop(1)
    |> Enum.take_while(&(not String.starts_with?(String.trim(&1), "[")))
    |> Enum.find_value(fn line ->
      case Regex.run(~r/allowed_shells\s*=\s*\[([^\]]*)\]/, line) do
        [_, list_str] ->
          list_str
          |> String.split(",")
          |> Enum.map(&(String.trim(&1) |> String.trim(~S("))))
          |> Enum.reject(&(&1 == ""))

        _ ->
          nil
      end
    end)
    |> case do
      nil -> []
      shells -> shells
    end
  end

  defp default_allowed_shells do
    case :os.type() do
      {:win32, _} -> @windows_default_shells
      _ -> Enum.uniq(@unix_default_shells ++ List.wrap(own_shell()))
    end
  end

  # Only a full path: this is what the account itself is set to start.
  defp own_shell do
    case System.get_env("SHELL") do
      "/" <> _ = path -> path
      _ -> nil
    end
  end

  defp default_shell do
    case :os.type() do
      {:win32, _} -> "powershell.exe"
      _ -> "/bin/bash"
    end
  end

  defp set_size(os_pid, rows, cols) do
    case :exec.winsz(os_pid, rows, cols) do
      :ok -> :ok
      other -> Logger.warning("[OC.Pty] resize failed: #{inspect(other)}")
    end
  catch
    kind, reason -> Logger.warning("[OC.Pty] resize failed: #{inspect({kind, reason})}")
  end

  # Send input to the erlexec-managed OS process stdin (PTY input).
  defp send_to_os_pid(nil, _data), do: :ok

  defp send_to_os_pid(os_pid, data) when is_integer(os_pid) do
    try do
      :exec.send(os_pid, data)
    rescue
      _ -> :ok
    catch
      _, _ -> :ok
    end
  end

  defp emit_pty_close(os_pid, exit_code, state) do
    session_id = find_session_by_os_pid(state.sessions, os_pid)

    if session_id do
      Logger.info("[OC.Pty] session=#{session_id} shell exited with code=#{exit_code}")
      FrameRouter.send_frame({:pty_close, %{session_id: session_id, exit_code: exit_code}})
      {:noreply, %{state | sessions: Map.delete(state.sessions, session_id)}}
    else
      {:noreply, state}
    end
  end

  defp find_session_by_os_pid(sessions, os_pid) do
    Enum.find_value(sessions, fn {sid, session} ->
      if Map.get(session, :os_pid) == os_pid, do: sid
    end)
  end

  # erlexec reports the raw wait status. A shell ended by a signal counts as 128 + signal.
  defp exit_status_to_code(status) when is_integer(status) do
    case :exec.status(status) do
      {:status, code} -> code
      {:signal, _name, _core?} -> 128 + rem(status, 128)
    end
  end

  defp exit_status_to_code(_), do: -1
end
