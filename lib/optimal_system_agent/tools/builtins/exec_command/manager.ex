defmodule OptimalSystemAgent.Tools.Builtins.ExecCommand.Manager do
  @moduledoc """
  Session registry for the `exec_command` tool.

  Tracks up to 64 live persistent command sessions (Codex
  `MAX_UNIFIED_EXEC_PROCESSES = 64`) in a lazily-created ETS table. Sessions
  themselves are unlinked `ExecCommand.Session` GenServers so they outlive the
  tool call that started them.
  """

  alias OptimalSystemAgent.Tools.Builtins.ExecCommand.Session

  @table :osa_exec_command_sessions
  @default_max_sessions 64
  @hard_max_sessions 64

  @doc "Configured session cap (clamped to 64)."
  @spec max_sessions() :: pos_integer()
  def max_sessions do
    configured =
      Application.get_env(
        :optimal_system_agent,
        :exec_command_max_sessions,
        @default_max_sessions
      )

    cond do
      is_integer(configured) and configured > 0 -> min(configured, @hard_max_sessions)
      true -> @default_max_sessions
    end
  end

  @doc "Start a command session and return `{:ok, session_id, first_result}`."
  @spec start(String.t(), keyword()) :: {:ok, String.t(), map()} | {:error, String.t()}
  def start(command, opts \\ []) when is_binary(command) do
    table = ensure_table()
    cleanup_dead(table)

    if :ets.info(table, :size) >= max_sessions() do
      {:error, "Too many exec_command sessions (max #{max_sessions()}); kill one first."}
    else
      id = generate_id()

      case Session.start(id, command, opts) do
        {:ok, pid} ->
          :ets.insert(table, {id, pid})
          yield_ms = Keyword.get(opts, :yield_time_ms, 10_000)
          max_tokens = Keyword.get(opts, :max_output_tokens, 10_000)
          result = Session.read(pid, yield_ms, max_tokens)
          {:ok, id, result}

        {:error, reason} ->
          {:error, "Failed to start command: #{format_reason(reason)}"}
      end
    end
  end

  @doc "Look up a live session pid by id."
  @spec lookup(String.t()) :: {:ok, pid()} | {:error, :not_found}
  def lookup(id) when is_binary(id) do
    table = ensure_table()

    case :ets.lookup(table, id) do
      [{^id, pid}] ->
        if Process.alive?(pid) do
          {:ok, pid}
        else
          :ets.delete(table, id)
          {:error, :not_found}
        end

      _ ->
        {:error, :not_found}
    end
  end

  @doc "List live sessions."
  @spec list() :: [map()]
  def list do
    table = ensure_table()
    cleanup_dead(table)

    :ets.tab2list(table)
    |> Enum.map(fn {id, pid} ->
      snap =
        try do
          Session.snapshot(pid)
        catch
          _, _ -> nil
        end

      %{id: id, pid: pid, snapshot: snap}
    end)
  end

  @doc "Kill and remove a session."
  @spec kill(String.t(), String.t()) :: {:ok, map()} | {:error, :not_found}
  def kill(id, reason \\ "requested") do
    table = ensure_table()

    case lookup(id) do
      {:ok, pid} ->
        result =
          try do
            Session.kill(pid, reason)
          catch
            :exit, _ -> %{output: "", exit_code: nil, killed: true}
          end

        :ets.delete(table, id)
        {:ok, result}

      {:error, :not_found} ->
        {:error, :not_found}
    end
  end

  @doc "Remove an id from the registry without killing (after natural exit cleanup)."
  @spec forget(String.t()) :: :ok
  def forget(id) do
    :ets.delete(ensure_table(), id)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Kill every session owned by `session_id` (best effort; used for teardown)."
  @spec kill_for_session(String.t()) :: non_neg_integer()
  def kill_for_session(session_id) when is_binary(session_id) do
    list()
    |> Enum.filter(fn %{snapshot: snap} ->
      is_map(snap) and snap[:owner_session_id] == session_id
    end)
    |> Enum.reduce(0, fn %{id: id}, acc ->
      case kill(id, "session ended") do
        {:ok, _} -> acc + 1
        _ -> acc
      end
    end)
  end

  defp cleanup_dead(table) do
    :ets.tab2list(table)
    |> Enum.each(fn {id, pid} ->
      unless Process.alive?(pid), do: :ets.delete(table, id)
    end)
  end

  defp ensure_table do
    case :ets.whereis(@table) do
      :undefined ->
        try do
          :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
        rescue
          ArgumentError -> @table
        end

      _ ->
        @table
    end
  end

  defp generate_id do
    "exec-" <> Integer.to_string(System.unique_integer([:positive, :monotonic]))
  end

  defp format_reason(reason) when is_binary(reason), do: reason
  defp format_reason(reason), do: inspect(reason)
end
