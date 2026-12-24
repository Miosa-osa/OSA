defmodule OptimalSystemAgent.Agent.HaltSignal do
  @moduledoc """
  Cross-process completion signal for the agent loop.

  Tools run inside short-lived tasks (ToolOrchestrator), so a halt declared by a
  tool (`computer_finished` returns `{:halt, :finished, payload}` and sets
  `:osa_halt` in its own process dictionary) would never reach the loop process.
  This ETS table keyed by session id carries the signal from the tool task to
  `ReactLoop.run/1`, which consumes it once and returns the final response.
  """
  @table :osa_halt_signals

  @doc "Record a halt for the session. Overwrites any previous signal."
  @spec signal(String.t() | nil, atom(), map() | term()) :: :ok
  def signal(session_id, kind, payload) when is_binary(session_id) do
    ensure_table()
    :ets.insert(@table, {session_id, kind, payload})
    :ok
  rescue
    _ -> :ok
  end

  def signal(_session_id, _kind, _payload), do: :ok

  @doc "Consume the pending halt for the session, if any."
  @spec take(String.t() | nil) :: {atom(), term()} | nil
  def take(session_id) when is_binary(session_id) do
    ensure_table()

    case :ets.take(@table, session_id) do
      [{^session_id, kind, payload}] -> {kind, payload}
      _ -> nil
    end
  rescue
    _ -> nil
  end

  def take(_), do: nil

  @doc "Discard any pending halt for the session."
  @spec clear(String.t() | nil) :: :ok
  def clear(session_id) when is_binary(session_id) do
    ensure_table()
    :ets.delete(@table, session_id)
    :ok
  rescue
    _ -> :ok
  end

  def clear(_), do: :ok

  @doc "Create the table under the calling long-lived owner."
  def init_table do
    case :ets.whereis(@table) do
      :undefined ->
        :ets.new(@table, [:named_table, :public, :set])
        :ok

      _ ->
        :ok
    end
  rescue
    ArgumentError -> :ok
  end

  defp ensure_table do
    if :ets.whereis(@table) == :undefined, do: init_table()
  end
end
