defmodule OptimalSystemAgent.Tools.Builtins.Script.Runner do
  @moduledoc """
  Sandboxed JavaScript script runner for programmatic tool calling (`script`
  tool) — modeled on Codex code mode and Factory Script mode.

  The model writes the body of an async JavaScript function. Inside it:

      const tree = await tools.computer_use({ action: "get_tree" });
      const found = await tools.call("file_read", { path: "/tmp/x" });
      const all = await tools.list();
      const hits = await tools.search("browser");
      print(found);
      return "done";

  Only what the script prints or returns reaches the model. Intermediate tool
  results stay inside the script (Factory measured 312 tool calls collapsing
  from 36 requests / ~3.1M input tokens to 2 requests / ~61k tokens).

  ## Sandbox

    * Node runs with `--permission --allow-fs-read=<driver>` where supported
      (Node 20+): no filesystem writes, no child processes, no workers. Only
      the generated driver file is readable.
    * User code executes inside `vm.createContext` with `codeGeneration:
      {strings: false, wasm: false}` (no `eval` / `new Function`), no
      `require`, no `process`, no `fetch`, no timers. Only `tools`, `print`,
      `console` and the VM's own standard builtins are visible.
    * The child environment is scrubbed through `OS.Env.port_env/1` and
      `NODE_OPTIONS` is unset.
    * Tool calls are dispatched back to Elixir and go through the normal
      `Tools.Registry` validation/permission/circuit-breaker pipeline, so the
      workspace path policy and tool permission checks still apply. The
      `script` tool itself is excluded from the catalog (no recursion).
    * Overall wall-clock timeout, per-run tool-call cap, per-tool-result cap
      and final output truncation are enforced in Elixir.
  """

  alias OptimalSystemAgent.OS.Env, as: OsEnv
  alias OptimalSystemAgent.Tools.Registry

  @default_timeout_ms 15_000
  @min_timeout_ms 250
  @max_timeout_ms 60_000
  @default_max_output_chars 12_000
  @min_max_output_chars 100
  @max_max_output_chars 50_000
  @default_max_tool_calls 100
  @max_tool_result_chars 100_000
  @blocked_tools ["script"]

  @driver_js ~S"""
  'use strict';
  const vm = require('node:vm');
  const readline = require('node:readline');

  const rl = readline.createInterface({ input: process.stdin, terminal: false });
  const pending = new Map();
  let nextId = 1;
  let ctx = null;
  let logs = [];

  function stringify(value) {
    if (typeof value === 'string') return value;
    if (value === undefined) return '';
    try { return JSON.stringify(value); } catch (_) { return String(value); }
  }

  function send(obj) {
    process.stdout.write(JSON.stringify(obj) + '\n');
  }

  function sendAndExit(obj) {
    process.stdout.write(JSON.stringify(obj) + '\n', () => process.exit(0));
  }

  function callTool(name, args) {
    const id = nextId++;
    send({ type: 'call', id, name, args: args === undefined ? {} : args });
    return new Promise((resolve, reject) => {
      pending.set(id, { resolve, reject });
    });
  }

  function makeTools(catalog) {
    const byName = new Map(catalog.map((t) => [t.name, t]));
    const api = {
      call: callTool,
      list: () => catalog.map((t) => ({ name: t.name, description: t.description })),
      search: (query) => {
        const q = String(query || '').toLowerCase().trim();
        if (!q) return [];
        return catalog
          .filter((t) => t.name.toLowerCase().includes(q) || String(t.description || '').toLowerCase().includes(q))
          .map((t) => ({ name: t.name, description: t.description }));
      },
    };
    return new Proxy(api, {
      get(target, prop) {
        if (prop in target) return target[prop];
        if (typeof prop !== 'string') return undefined;
        if (!byName.has(prop)) {
          return () => Promise.reject(new Error('Unknown tool: ' + prop));
        }
        return (args) => callTool(prop, args || {});
      },
    });
  }

  function start(msg) {
    const catalog = Array.isArray(msg.catalog) ? msg.catalog : [];
    const timeoutMs = Number.isFinite(msg.timeout_ms) && msg.timeout_ms > 0 ? Math.floor(msg.timeout_ms) : 15000;
    logs = [];
    const record = (...args) => {
      logs.push(args.map((a) => (typeof a === 'string' ? a : stringify(a))).join(' '));
    };
    const sandbox = {
      tools: makeTools(catalog),
      print: record,
      console: { log: record, error: record, warn: record, info: record },
    };
    ctx = vm.createContext(sandbox, { codeGeneration: { strings: false, wasm: false } });

    (async () => {
      let finished = false;
      try {
        const wrapped = '(async () => {\n' + String(msg.code || '') + '\n})()';
        const fn = vm.runInContext(wrapped, ctx, { timeout: timeoutMs });
        const value = await fn;
        let out = logs.join('\n');
        if (value !== undefined && value !== null) {
          const rendered = stringify(value);
          if (rendered !== '') out = out ? out + '\n' + rendered : rendered;
        }
        sendAndExit({ type: 'done', output: out });
        finished = true;
      } catch (err) {
        const message = err && err.message ? String(err.message) : String(err);
        sendAndExit({ type: 'error', error: message });
        finished = true;
      } finally {
        if (!finished) process.exit(1);
      }
    })();
  }

  rl.on('line', (line) => {
    if (!line || !line.trim()) return;
    let msg;
    try { msg = JSON.parse(line); } catch (_) { return; }
    if (!msg || typeof msg !== 'object') return;
    if (msg.type === 'init') {
      start(msg);
    } else if (msg.type === 'result') {
      const p = pending.get(msg.id);
      if (!p) return;
      pending.delete(msg.id);
      if (msg.ok) p.resolve(msg.result);
      else p.reject(new Error(msg.result === undefined ? 'Tool failed' : String(msg.result)));
    }
  });

  send({ type: 'ready' });
  """

  @doc "Resolve the effective timeout in ms (clamped)."
  def resolve_timeout_ms(opts) do
    opts
    |> Keyword.get(:timeout_ms, @default_timeout_ms)
    |> clamp(@min_timeout_ms, @max_timeout_ms)
  end

  @doc "Resolve the output character cap (clamped)."
  def resolve_max_output_chars(opts) do
    opts
    |> Keyword.get(:max_output_chars, @default_max_output_chars)
    |> clamp(@min_max_output_chars, @max_max_output_chars)
  end

  defp clamp(value, min, max) when is_integer(value), do: value |> max(min) |> min(max)
  defp clamp(value, min, max) when is_float(value), do: value |> trunc() |> max(min) |> min(max)
  defp clamp(_, min, _max), do: min

  @doc """
  Run a JavaScript script body.

  Options:
    * `:executor` — `fn name, args -> {:ok, result} | {:error, reason}` (default:
      dispatch through `Tools.Registry.execute_direct/2`)
    * `:catalog` — list of `%{name:, description:, parameters:}` maps exposed
      to the script (default: `default_catalog/0`)
    * `:timeout_ms` — wall clock budget (default 15,000, clamped 250..60,000)
    * `:max_output_chars` — final output cap (default 12,000, clamped 100..50,000)
    * `:max_tool_calls` — cap on bridged tool calls (default 100)
    * `:cwd` — working directory for the node child
    * `:node` — node executable path override

  Returns `{:ok, %{output:, raw_output_chars:, truncated?:, tool_calls:, duration_ms:}}`
  or `{:error, reason}`.
  """
  @spec run(String.t(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def run(code, opts \\ []) when is_binary(code) do
    timeout_ms = resolve_timeout_ms(opts)
    max_output_chars = resolve_max_output_chars(opts)
    max_tool_calls = Keyword.get(opts, :max_tool_calls, @default_max_tool_calls)
    catalog = Keyword.get(opts, :catalog) || default_catalog()

    executor =
      Keyword.get(opts, :executor) || fn name, args -> default_execute(name, args, opts) end

    cwd = Keyword.get(opts, :cwd) || File.cwd!()

    with {:ok, node} <- find_node(opts),
         {:ok, dir, driver} <- write_driver() do
      try do
        run_port(%{
          node: node,
          dir: dir,
          driver: driver,
          cwd: cwd,
          code: code,
          catalog: catalog,
          timeout_ms: timeout_ms,
          max_output_chars: max_output_chars,
          max_tool_calls: max_tool_calls,
          executor: executor
        })
      after
        File.rm_rf(dir)
      end
    end
  end

  defp find_node(opts) do
    case Keyword.get(opts, :node) || Application.get_env(:optimal_system_agent, :script_node_path) ||
           System.find_executable("node") do
      nil -> {:error, "node runtime not available for script mode"}
      path -> {:ok, path}
    end
  end

  defp write_driver do
    base = if File.dir?("/private/tmp"), do: "/private/tmp", else: System.tmp_dir!()

    dir =
      Path.join(
        base,
        "osa-script-#{System.unique_integer([:positive, :monotonic])}-#{System.os_time(:microsecond)}"
      )

    File.mkdir_p!(dir)
    real_dir = physical_path(dir)
    driver = Path.join(real_dir, "driver.js")
    File.write!(driver, @driver_js)
    {:ok, dir, driver}
  end

  defp physical_path(dir) do
    case System.cmd("/bin/pwd", ["-P"], cd: dir, stderr_to_stdout: true) do
      {out, 0} ->
        trimmed = String.trim(out)
        if trimmed != "" and File.dir?(trimmed), do: trimmed, else: dir

      _ ->
        dir
    end
  rescue
    _ -> dir
  end

  defp run_port(ctx) do
    started_at = System.monotonic_time(:millisecond)
    args = node_args(ctx.node, ctx.driver)
    port_env = OsEnv.port_env([{"NODE_OPTIONS", false}, {"NODE_PATH", false}])

    port =
      Port.open(
        {:spawn_executable, ctx.node},
        [
          :binary,
          :exit_status,
          :hide,
          :stderr_to_stdout,
          {:args, args},
          {:cd, ctx.cwd},
          {:env, port_env}
        ]
      )

    init =
      Jason.encode!(%{
        type: "init",
        code: ctx.code,
        catalog: ctx.catalog,
        timeout_ms: ctx.timeout_ms
      })

    Port.command(port, init <> "\n")

    loop(%{
      port: port,
      buffer: "",
      raw_log: "",
      tool_calls: 0,
      deadline: started_at + ctx.timeout_ms,
      started_at: started_at,
      ctx: ctx,
      partial_output: ""
    })
  end

  defp node_args(node, driver) do
    if permission_model_supported?(node) do
      [
        "--permission",
        "--allow-fs-read=#{driver}",
        "--disallow-code-generation-from-strings",
        "--no-warnings",
        driver
      ]
    else
      ["--disallow-code-generation-from-strings", "--no-warnings", driver]
    end
  end

  defp permission_model_supported?(node) do
    key = {__MODULE__, :permission_model, node}

    case :persistent_term.get(key, nil) do
      nil ->
        {_out, status} =
          System.cmd(node, ["--permission", "--disallow-code-generation-from-strings", "-e", "0"],
            stderr_to_stdout: true
          )

        supported = status == 0
        :persistent_term.put(key, supported)
        supported

      value ->
        value
    end
  rescue
    _ -> false
  end

  defp loop(state) do
    remaining = state.deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      timeout_result(state)
    else
      receive do
        {port, {:data, data}} when port == state.port ->
          state = %{state | buffer: state.buffer <> data}

          case process_buffer(state) do
            {:done, result} ->
              close_port(state.port)
              finish_ok(result, state)

            {:error, reason} ->
              close_port(state.port)
              finish_error(reason, state)

            {:continue, state} ->
              loop(state)
          end

        {port, {:exit_status, status}} when port == state.port ->
          # Flush any complete trailing line before concluding.
          state = %{state | buffer: state.buffer <> "\n"}

          case process_buffer(state) do
            {:done, result} ->
              finish_ok(result, state)

            {:error, reason} ->
              finish_error(reason, state)

            {:continue, state} ->
              if status == 0 do
                finish_error("Script runtime exited without a result", state)
              else
                finish_error("Script runtime exited with status #{status}", state)
              end
          end
      after
        remaining ->
          timeout_result(state)
      end
    end
  end

  defp process_buffer(state) do
    parts = String.split(state.buffer, "\n")
    {complete, rest} = Enum.split(parts, -1)
    state = %{state | buffer: Enum.join(rest, "\n")}

    Enum.reduce_while(complete, {:continue, state}, fn line, {:continue, st} ->
      trimmed = String.trim(line)

      if trimmed == "" do
        {:cont, {:continue, st}}
      else
        case Jason.decode(trimmed) do
          {:ok, %{"type" => "ready"}} ->
            {:cont, {:continue, st}}

          {:ok, %{"type" => "call", "id" => id, "name" => name} = msg} ->
            case handle_tool_call(st, id, name, Map.get(msg, "args", %{})) do
              {:continue, st2} -> {:cont, {:continue, st2}}
              {:error, reason} -> {:halt, {:error, reason}}
            end

          {:ok, %{"type" => "done", "output" => output}} ->
            {:halt, {:done, %{output: to_string(output || ""), tool_calls: st.tool_calls}}}

          {:ok, %{"type" => "error", "error" => error}} ->
            {:halt, {:error, "Script error: " <> to_string(error)}}

          _ ->
            # Non-JSON output (node warnings, stderr) is kept as diagnostic log.
            {:cont, {:continue, %{st | raw_log: st.raw_log <> trimmed <> "\n"}}}
        end
      end
    end)
  end

  defp handle_tool_call(state, id, name, args) do
    cond do
      state.tool_calls >= state.ctx.max_tool_calls ->
        send_result(
          state.port,
          id,
          false,
          "Maximum tool calls (#{state.ctx.max_tool_calls}) exceeded"
        )

        {:error, "Script exceeded the maximum of #{state.ctx.max_tool_calls} tool calls"}

      name in @blocked_tools ->
        send_result(state.port, id, false, "Tool '#{name}' cannot be called from a script")
        {:continue, %{state | tool_calls: state.tool_calls + 1}}

      not is_map(args) ->
        send_result(state.port, id, false, "Tool arguments must be an object")
        {:continue, %{state | tool_calls: state.tool_calls + 1}}

      true ->
        args = stringify_map(args)

        result =
          try do
            state.ctx.executor.(name, args)
          rescue
            e -> {:error, "Tool execution error: " <> Exception.message(e)}
          catch
            kind, reason -> {:error, "Tool execution error: #{inspect({kind, reason})}"}
          end

        {ok?, value} =
          case result do
            {:ok, v} -> {true, format_value(v)}
            {:ok, v, _meta} -> {true, format_value(v)}
            {:error, reason} -> {false, format_value(reason)}
            other -> {true, format_value(other)}
          end

        value = truncate_tool_result(value)
        send_result(state.port, id, ok?, value)
        {:continue, %{state | tool_calls: state.tool_calls + 1}}
    end
  end

  defp send_result(port, id, ok?, value) do
    line = Jason.encode!(%{type: "result", id: id, ok: ok?, result: value}) <> "\n"

    try do
      Port.command(port, line)
    rescue
      ArgumentError -> :ok
    end

    :ok
  end

  defp truncate_tool_result(value) do
    if String.length(value) > @max_tool_result_chars do
      String.slice(value, 0, @max_tool_result_chars) <>
        "\n...[tool result truncated at #{@max_tool_result_chars} chars]"
    else
      value
    end
  end

  defp finish_ok(%{output: output, tool_calls: tool_calls}, state) do
    truncated = truncate_output(output, state.ctx.max_output_chars)

    {:ok,
     %{
       output: truncated.output,
       raw_output_chars: String.length(output),
       truncated?: truncated.truncated?,
       tool_calls: tool_calls,
       duration_ms: System.monotonic_time(:millisecond) - state.started_at
     }}
  end

  defp finish_error(reason, state) do
    suffix = if state.raw_log != "", do: " (" <> String.trim(state.raw_log) <> ")", else: ""
    {:error, reason <> suffix}
  end

  defp timeout_result(state) do
    close_port(state.port)
    {:error, "Script timed out after #{state.ctx.timeout_ms}ms"}
  end

  defp close_port(port) do
    Port.close(port)
  rescue
    ArgumentError -> :ok
  catch
    _, _ -> :ok
  end

  @doc "Truncate final output, keeping head and tail (middle omitted)."
  @spec truncate_output(String.t(), non_neg_integer()) :: %{
          output: String.t(),
          truncated?: boolean()
        }
  def truncate_output(output, max_chars) when is_binary(output) do
    len = String.length(output)

    if len <= max_chars do
      %{output: output, truncated?: false}
    else
      omitted = len - max_chars
      head_len = div(max_chars, 2)
      tail_len = max_chars - head_len
      marker = "\n...[truncated #{omitted} chars]...\n"

      head = String.slice(output, 0, head_len)
      tail = String.slice(output, len - tail_len, tail_len)
      %{output: head <> marker <> tail, truncated?: true}
    end
  end

  @doc """
  Tool catalog exposed to scripts: every registered tool except `script`
  itself, with truncated descriptions.
  """
  @spec default_catalog() :: [map()]
  def default_catalog do
    Registry.list_tools_direct()
    |> Enum.reject(fn tool -> tool.name in @blocked_tools end)
    |> Enum.map(fn tool ->
      %{
        name: tool.name,
        description: truncate_desc(tool.description),
        parameters: tool.parameters
      }
    end)
  end

  defp truncate_desc(desc) when is_binary(desc) do
    if String.length(desc) > 240, do: String.slice(desc, 0, 240) <> "...", else: desc
  end

  defp truncate_desc(_), do: ""

  @doc "Default tool executor: dispatch through the normal Registry pipeline."
  @spec default_execute(String.t(), map(), keyword()) :: {:ok, any()} | {:error, String.t()}
  def default_execute(name, args, opts) do
    args =
      case Keyword.get(opts, :session_id) do
        sid when is_binary(sid) and sid != "" -> Map.put(args, "__session_id__", sid)
        _ -> args
      end

    Registry.execute(name, args)
  end

  defp stringify_map(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {to_string(k), v} end)
  end

  defp format_value(value) when is_binary(value), do: value

  defp format_value(value) when is_map(value) or is_list(value) do
    case Jason.encode(value) do
      {:ok, json} -> json
      _ -> inspect(value)
    end
  end

  defp format_value(nil), do: ""
  defp format_value(value), do: to_string(value)
end
