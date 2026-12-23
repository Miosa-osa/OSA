defmodule OptimalSystemAgent.Harness.Transport.ChildProcess do
  @moduledoc """
  A child process with line-oriented stdio, used by harness adapters.

  Opens the executable directly through an Erlang Port (`:spawn_executable`,
  no shell interpolation), merges stderr into stdout, and forwards complete
  lines to the `:notify` pid:

    * `{:harness_child, pid, {:line, line}}`
    * `{:harness_child, pid, {:exit, status}}`

  Tests point `:command`/`:args` at a fake CLI script so no real harness
  binary is required.
  """

  use GenServer
  require Logger

  defstruct [:port, :notify, :buffer]

  @doc "Start a child process. Options: `:command`, `:args`, `:cd`, `:env`, `:notify`."
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @doc "Send one line (a trailing newline is appended)."
  def send_line(pid, line) when is_binary(line) do
    GenServer.call(pid, {:write, line <> "\n"})
  catch
    :exit, _ -> :ok
  end

  @doc "Write raw data to the child's stdin."
  def write(pid, data) when is_binary(data) do
    GenServer.call(pid, {:write, data})
  catch
    :exit, _ -> :ok
  end

  @doc "Close stdin and stop the process."
  def close(pid) do
    GenServer.call(pid, :close, 5_000)
  catch
    :exit, _ -> :ok
  end

  @doc "True while the child process is alive."
  def alive?(pid) when is_pid(pid) do
    Process.alive?(pid)
  catch
    _, _ -> false
  end

  @impl true
  def init(opts) do
    command = Keyword.fetch!(opts, :command)
    args = Keyword.get(opts, :args, [])
    cd = Keyword.get(opts, :cd)
    notify = Keyword.get(opts, :notify, self())
    env = build_env(Keyword.get(opts, :env, %{}))

    path = resolve_command(command)

    port_opts = [
      :binary,
      :exit_status,
      :stderr_to_stdout,
      :hide,
      {:args, Enum.map(args, &String.to_charlist/1)},
      {:env, env}
    ]

    port_opts = if cd, do: [{:cd, String.to_charlist(cd)} | port_opts], else: port_opts

    try do
      port = Port.open({:spawn_executable, String.to_charlist(path)}, port_opts)
      {:ok, %__MODULE__{port: port, notify: notify, buffer: ""}}
    rescue
      e -> {:stop, {:spawn_failed, Exception.message(e)}}
    catch
      kind, reason -> {:stop, {:spawn_failed, {kind, reason}}}
    end
  end

  @impl true
  def handle_call({:write, data}, _from, state) do
    Port.command(state.port, data)
    {:reply, :ok, state}
  rescue
    _ -> {:reply, :ok, state}
  end

  def handle_call(:close, _from, state) do
    close_port(state.port)
    {:stop, :normal, :ok, %{state | port: nil}}
  end

  @impl true
  def handle_info({port, {:data, data}}, %{port: port} = state) when is_binary(data) do
    {lines, rest} = split_lines(state.buffer <> data)

    Enum.each(lines, fn line ->
      send(state.notify, {:harness_child, self(), {:line, line}})
    end)

    {:noreply, %{state | buffer: rest}}
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    if state.buffer != "" do
      send(state.notify, {:harness_child, self(), {:line, state.buffer}})
    end

    send(state.notify, {:harness_child, self(), {:exit, status}})
    {:stop, :normal, %{state | port: nil, buffer: ""}}
  end

  def handle_info({:EXIT, port, _reason}, %{port: port} = state) do
    send(state.notify, {:harness_child, self(), {:exit, nil}})
    {:stop, :normal, %{state | port: nil}}
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if state.port, do: close_port(state.port)
    :ok
  end

  defp close_port(port) do
    if Port.info(port) != nil do
      try do
        Port.command(port, <<4>>)
      rescue
        _ -> :ok
      end

      try do
        Port.close(port)
      rescue
        _ -> :ok
      end
    end

    :ok
  rescue
    _ -> :ok
  end

  defp split_lines(buffer) do
    parts = String.split(buffer, "\n")
    {complete, [rest]} = Enum.split(parts, -1)

    lines =
      complete
      |> Enum.map(&String.trim_trailing(&1, "\r"))
      |> Enum.reject(&(&1 == ""))

    {lines, rest}
  end

  defp resolve_command(command) do
    cond do
      String.contains?(command, "/") -> Path.expand(command)
      true -> System.find_executable(command) || command
    end
  end

  defp build_env(overrides) do
    base = System.get_env()

    merged =
      base
      |> Map.merge(stringify_keys(overrides || %{}))
      |> ensure_utf8_locale()

    Enum.map(merged, fn {k, v} ->
      {String.to_charlist(to_string(k)), String.to_charlist(to_string(v))}
    end)
  end

  defp stringify_keys(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {to_string(k), to_string(v)} end)
  end

  defp stringify_keys(list) when is_list(list) do
    Map.new(list, fn {k, v} -> {to_string(k), to_string(v)} end)
  end

  defp stringify_keys(_), do: %{}

  defp ensure_utf8_locale(env) do
    locale = Map.get(env, "LANG", "")

    if locale in ["", "C", "POSIX"] or not Regex.match?(~r/utf-?8/iu, locale) do
      env
      |> Map.put("LANG", "en_US.UTF-8")
      |> Map.put("LC_CTYPE", "en_US.UTF-8")
    else
      env
    end
  end
end
