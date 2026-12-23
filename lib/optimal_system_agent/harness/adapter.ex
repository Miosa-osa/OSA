defmodule OptimalSystemAgent.Harness.Adapter do
  @moduledoc """
  The seam between the session manager and a harness (Claude Code, Codex,
  OpenCode), ported from Miosa Desktop's `adapters/types.ts`.

  An adapter owns one harness: it starts or resumes the harness's native
  session in a worktree, runs one turn at a time, and reports what happened as
  protocol items. It never touches the journal and never decides on resume.

  Session processes are GenServers exposing:

    * `prompt(pid, turn)` — blocks until the turn ends, returns
      `%{status: :completed | :failed | :cancelled, error: String.t() | nil}`
    * `interrupt(pid)` — stops the running turn
    * `close(pid)` — ends the harness process
    * `alive?(pid)`
  """

  @type turn :: %{
          required(:turn_id) => String.t(),
          required(:text) => String.t(),
          optional(:settings) => map(),
          optional(:model) => String.t() | nil,
          optional(:task_framing) => String.t(),
          optional(:image_paths) => [String.t()]
        }

  @type outcome :: %{status: :completed | :failed | :cancelled, error: String.t() | nil}

  @callback harness() :: String.t()
  @callback open(options :: map(), host :: pid()) :: {:ok, pid()} | {:error, term()}
  @callback prompt(pid(), turn()) :: outcome()
  @callback interrupt(pid()) :: :ok
  @callback close(pid()) :: :ok
  @callback alive?(pid()) :: boolean()
  @callback session_exists?(
              native_session_id :: String.t(),
              cwd :: String.t(),
              options :: keyword()
            ) ::
              boolean()
  @callback status(options :: keyword()) :: map()

  @adapters %{
    "claude" => OptimalSystemAgent.Harness.Adapters.Claude,
    "codex" => OptimalSystemAgent.Harness.Adapters.Codex,
    "opencode" => OptimalSystemAgent.Harness.Adapters.OpenCode
  }

  @doc "Adapter module for a harness id (`claude`, `codex`, `opencode`)."
  @spec for_harness(String.t() | atom()) :: {:ok, module()} | {:error, String.t()}
  def for_harness(harness) do
    key = to_string(harness)

    case Map.get(@adapters, key) do
      nil -> {:error, "unknown harness #{inspect(key)} (expected claude, codex, or opencode)"}
      mod -> {:ok, mod}
    end
  end

  @doc "Known harness ids."
  def harnesses, do: Map.keys(@adapters)

  @doc "Start a harness session process (unlinked; the manager monitors it)."
  def open(adapter, options, host) when is_atom(adapter) do
    adapter.open(options, host)
  end

  def prompt(adapter, pid, turn) when is_atom(adapter), do: adapter.prompt(pid, turn)
  def interrupt(adapter, pid) when is_atom(adapter), do: adapter.interrupt(pid)
  def close(adapter, pid) when is_atom(adapter), do: adapter.close(pid)
  def alive?(adapter, pid) when is_atom(adapter), do: adapter.alive?(pid)
end
