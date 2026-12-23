defmodule OptimalSystemAgent.Agent.ShellSnapshot do
  @moduledoc """
  Startup shell snapshot prewarm — captures the login shell environment ONCE
  and reuses it for every subsequent child process (Codex `shell_snapshot.rs`
  pattern).

  A login shell (`$SHELL -l -c 'env -0'`) is run once in the background (or on
  first use), the NUL-separated environment is parsed into a map, and cached in
  `:persistent_term`. `env/1` returns a ready-to-use Port/System.cmd env list
  that layers the snapshot under the `OS.Env` scrub so secret-shaped variables
  are still unset (the scrub always wins).

  This module is additive and opt-in: call `prewarm/1` at startup (or
  `prewarm_async/1` off the critical path) and pass `ShellSnapshot.env/1` as
  the `:env` overlay when spawning long-lived shells / `exec_command` sessions.
  """

  alias OptimalSystemAgent.OS.Env, as: OsEnv

  @key {__MODULE__, :snapshot}
  @default_timeout_ms 3_000

  @type snapshot :: %{
          env: %{String.t() => String.t()},
          shell: String.t(),
          captured_at: integer(),
          count: non_neg_integer()
        }

  @doc "True when a snapshot is cached."
  @spec captured?() :: boolean()
  def captured?, do: :persistent_term.get(@key, nil) != nil

  @doc "Return the cached snapshot, or nil."
  @spec get() :: snapshot() | nil
  def get, do: :persistent_term.get(@key, nil)

  @doc "Return the cached snapshot, capturing one synchronously if missing."
  @spec snapshot(keyword()) :: {:ok, snapshot()} | {:error, term()}
  def snapshot(opts \\ []) do
    case get() do
      nil -> capture(opts)
      snap -> {:ok, snap}
    end
  end

  @doc """
  Capture the login shell environment once and cache it.

  Options: `:shell` (default `$SHELL`, then `/bin/zsh` on macOS / `/bin/sh`),
  `:timeout_ms` (default 3,000), `:force` (default false).
  """
  @spec prewarm(keyword()) :: {:ok, snapshot()} | {:error, term()}
  def prewarm(opts \\ []) do
    if Keyword.get(opts, :force, false) do
      invalidate()
    end

    case get() do
      nil -> capture(opts)
      snap -> {:ok, snap}
    end
  end

  @doc """
  Start a background capture if none is cached. Returns `{:ok, pid}` for the
  task, `:cached` when a snapshot already exists, or `{:error, reason}` when
  no task supervisor is available.
  """
  @spec prewarm_async(keyword()) :: {:ok, pid()} | :cached | {:error, term()}
  def prewarm_async(opts \\ []) do
    if captured?() do
      :cached
    else
      fun = fn ->
        case capture(opts) do
          {:ok, snap} -> {:ok, snap}
          {:error, reason} -> {:error, reason}
        end
      end

      try do
        case Task.Supervisor.start_child(OptimalSystemAgent.TaskSupervisor, fun) do
          {:ok, pid} -> {:ok, pid}
          {:error, reason} -> {:error, reason}
        end
      rescue
        _ ->
          case Task.start(fun) do
            {:ok, pid} -> {:ok, pid}
            {:error, reason} -> {:error, reason}
          end
      end
    end
  end

  @doc "Capture the login shell environment without consulting the cache."
  @spec capture(keyword()) :: {:ok, snapshot()} | {:error, term()}
  def capture(opts \\ []) do
    shell = Keyword.get(opts, :shell) || default_shell()
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)

    task =
      Task.async(fn ->
        System.cmd(shell, ["-l", "-c", "env -0"],
          env: OsEnv.cmd_env(),
          stderr_to_stdout: false
        )
      end)

    case Task.yield(task, timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, {output, 0}} ->
        env = parse_env(output)

        snap = %{
          env: env,
          shell: shell,
          captured_at: System.monotonic_time(:millisecond),
          count: map_size(env)
        }

        :persistent_term.put(@key, snap)
        {:ok, snap}

      {:ok, {output, status}} ->
        {:error, {:exit_status, status, String.slice(to_string(output), 0, 200)}}

      nil ->
        {:error, :timeout}

      {:exit, reason} ->
        {:error, reason}
    end
  rescue
    e -> {:error, {:exception, Exception.message(e)}}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  @doc "Forget the cached snapshot."
  @spec invalidate() :: :ok
  def invalidate do
    :persistent_term.erase(@key)
    :ok
  end

  @doc "Re-capture and replace the cached snapshot."
  @spec refresh(keyword()) :: {:ok, snapshot()} | {:error, term()}
  def refresh(opts \\ []) do
    invalidate()
    capture(opts)
  end

  @doc """
  Port/System.cmd env overlay for a child process.

  Layers the cached snapshot environment UNDER `OS.Env.port_env(extra)` so
  secret-shaped names are still unset (the scrub always wins) and explicit
  `extra` entries override both.
  """
  @spec env(keyword() | [{String.t(), String.t() | false}]) :: [
          {charlist(), charlist() | false}
        ]
  def env(extra \\ []) do
    scrub = OsEnv.port_env(extra)

    case get() do
      nil ->
        scrub

      %{env: env} ->
        base = Map.new(env, fn {k, v} -> {to_charlist(k), to_charlist(v)} end)
        overrides = Map.new(scrub, fn {k, v} -> {k, v} end)
        Map.merge(base, overrides) |> Map.to_list()
    end
  end

  @doc "Parse NUL-separated `env -0` output into a map (first `=` splits)."
  @spec parse_env(String.t()) :: %{String.t() => String.t()}
  def parse_env(output) when is_binary(output) do
    output
    |> String.split(<<0>>, trim: true)
    |> Enum.reduce(%{}, fn entry, acc ->
      case String.split(entry, "=", parts: 2) do
        [key, value] when key != "" -> Map.put(acc, key, value)
        _ -> acc
      end
    end)
  end

  def parse_env(_), do: %{}

  defp default_shell do
    case System.get_env("SHELL") do
      shell when is_binary(shell) and shell != "" ->
        shell

      _ ->
        case :os.type() do
          {:unix, :darwin} -> "/bin/zsh"
          {:win32, _} -> System.get_env("COMSPEC") || "cmd"
          _ -> "/bin/sh"
        end
    end
  end
end
