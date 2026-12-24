defmodule OptimalSystemAgent.Harness.Bench.CuBench do
  @moduledoc """
  Deterministic computer-use task suite in the `mix osa.bench` conventions.

  Tasks live under `bench/osabench/cu/tasks/*.exs` and follow the same map
  shape as the coding tasks (id, title, category, failure_mode, prompt, plus
  scripted `steps` and an `expect` map). Each task runs through the real
  `ComputerUse.Server` with a mock adapter (no real screen, no real model),
  and every row records wall_ms, llm_calls, tool_calls, screenshot_bytes,
  prompts and success. Results serialize with `Bench.Report` (`osa-bench/1`).

      mix run --no-start -e 'OptimalSystemAgent.Harness.Bench.CuBench.main([])'
      scripts/osa-cu-bench --cu
  """

  alias OptimalSystemAgent.Bench.Report
  alias OptimalSystemAgent.Tools.Builtins.ComputerUse.Server

  # 1x1 transparent PNG — a valid image so screenshot paths read back cleanly.
  @png_1x1 Base.decode64!(
             "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII="
           )

  defmodule MockAdapter do
    @moduledoc "Deterministic in-memory computer-use adapter backed by an ETS table."
    @behaviour OptimalSystemAgent.Tools.Builtins.ComputerUse.Adapter

    def available?, do: true

    def screenshot(_opts) do
      record(:screenshot)
      {:ok, config().screenshot_path}
    end

    def get_tree do
      record(:get_tree)
      {:ok, config().tree}
    end

    def snapshot(_params), do: get_tree()

    def click(x, y) do
      record(:click, %{x: x, y: y})
      :ok
    end

    def double_click(x, y) do
      record(:double_click, %{x: x, y: y})
      :ok
    end

    def type_text(text) do
      record(:type, %{length: String.length(to_string(text))})
      :ok
    end

    def key_press(combo) do
      record(:key, %{combo: to_string(combo)})
      :ok
    end

    def scroll(direction, amount) do
      record(:scroll, %{direction: direction, amount: amount})
      :ok
    end

    def move_mouse(x, y) do
      record(:move_mouse, %{x: x, y: y})
      :ok
    end

    def drag(fx, fy, tx, ty) do
      record(:drag, %{from: {fx, fy}, to: {tx, ty}})
      :ok
    end

    def perform_element(element, :press, _value) do
      record(:ax_press, %{name: Map.get(element, :name)})
      :ok
    end

    def wait(seconds) do
      record(:wait, %{seconds: seconds})
      :ok
    end

    defp config do
      Application.get_env(:optimal_system_agent, :cu_bench_mock)
    end

    defp record(action, meta \\ %{}) do
      case config() do
        %{ets: table} ->
          seq = :ets.update_counter(table, :seq, {2, 1}, {:seq, 0})
          :ets.insert(table, {{:call, seq}, {action, meta}})

        _ ->
          :ok
      end
    rescue
      _ -> :ok
    end
  end

  # The actual behaviour module (kept as a module attribute assignment below so
  # the `@behaviour` above cannot drift silently).
  @doc "The adapter module used by every CU bench task."
  def adapter, do: MockAdapter

  # ── Task loading ──────────────────────────────────────────────────────

  @doc "Default task root (`bench/osabench/cu`)."
  def default_root, do: Path.join(File.cwd!(), "bench/osabench/cu")

  @doc "Load and validate every `*.exs` task under `dir/tasks`."
  @spec load_tasks(Path.t()) :: [map()]
  def load_tasks(dir) do
    dir
    |> Path.join("*.exs")
    |> Path.wildcard()
    |> Enum.sort()
    |> Enum.map(fn file ->
      {map, _binding} = Code.eval_file(file)

      unless is_map(map) and is_binary(map[:id]) and is_binary(map[:prompt]) and
               is_list(map[:steps]) and map[:steps] != [] and is_map(map[:expect]) do
        raise "invalid CU bench task #{file}: needs id, prompt, non-empty steps and expect"
      end

      Map.put(map, :file, file)
    end)
  end

  # ── Running ───────────────────────────────────────────────────────────

  @doc """
  Run the CU task set and return a `Bench.Report` document (`osa-bench/1`).

  Options: `:root`, `:only` (ids), `:keep` (keep screenshot temp dirs).
  """
  @spec run(keyword()) :: {:ok, map()} | {:error, String.t()}
  def run(opts \\ []) do
    root = Keyword.get(opts, :root, default_root())
    tasks_dir = Path.join(root, "tasks")

    if not File.dir?(tasks_dir) do
      {:error, "no CU bench tasks directory at #{tasks_dir}"}
    else
      tasks = load_tasks(tasks_dir)
      only = Keyword.get(opts, :only, [])
      tasks = if only == [], do: tasks, else: Enum.filter(tasks, &(&1.id in only))

      if tasks == [] do
        {:error, "no CU bench task matched the filters"}
      else
        started = DateTime.utc_now()
        rows = Enum.map(tasks, &run_task(&1, opts))

        meta = %{
          run_id: run_id(),
          started_at: DateTime.to_iso8601(started),
          finished_at: DateTime.utc_now() |> DateTime.to_iso8601(),
          osa_version: osa_version(),
          runner: "in_process",
          provider: "mock-adapter",
          model: "scripted",
          control: nil,
          repeat: 1
        }

        doc =
          Report.document(meta, rows)
          |> Map.put(:cu_summary, summary(rows))

        {:ok, doc}
      end
    end
  end

  @doc "Run one task map and return its scored row."
  @spec run_task(map(), keyword()) :: map()
  def run_task(task, opts \\ []) do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "osa-cu-bench-#{task.id}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp)
    screenshot_path = Path.join(tmp, "screen.png")
    File.write!(screenshot_path, @png_1x1)

    table = :ets.new(:osa_cu_bench, [:public, :set])
    :ets.insert(table, {:seq, 0})
    prev = Application.get_env(:optimal_system_agent, :cu_bench_mock)

    Application.put_env(:optimal_system_agent, :cu_bench_mock, %{
      ets: table,
      tree: task[:tree] || [],
      screenshot_path: screenshot_path
    })

    started = System.monotonic_time(:millisecond)

    try do
      {:ok, server} =
        Server.start(
          adapter: MockAdapter,
          platform: :linux_x11,
          session_id: "cu-bench-#{task.id}-#{System.unique_integer([:positive])}",
          idle_timeout_ms: 60_000
        )

      state = %{
        llm_calls: 0,
        tool_calls: 0,
        screenshot_bytes: 0,
        screenshots: 0,
        prompts: [task.prompt],
        actions: [],
        errors: [],
        answer: nil
      }

      state = execute_steps(task.steps, server, state)
      stop_server(server)

      wall_ms = System.monotonic_time(:millisecond) - started
      {pass, checks} = evaluate_expect(task.expect, state)

      %{
        id: task.id,
        title: Map.get(task, :title),
        category: Map.get(task, :category, "computer-use"),
        attempt: 1,
        pass: pass,
        success: pass,
        status: if(pass, do: "done", else: "failed"),
        wall_ms: wall_ms,
        llm_calls: state.llm_calls,
        tool_calls: state.tool_calls,
        screenshot_bytes: state.screenshot_bytes,
        screenshots: state.screenshots,
        prompts: state.prompts,
        prompt_chars: state.prompts |> Enum.map(&String.length/1) |> Enum.sum(),
        par_tool_calls: par_tool_calls(task.steps),
        actions: Enum.reverse(state.actions),
        checks: checks,
        error: error_summary(state.errors),
        answer: state.answer
      }
    after
      if prev == nil do
        Application.delete_env(:optimal_system_agent, :cu_bench_mock)
      else
        Application.put_env(:optimal_system_agent, :cu_bench_mock, prev)
      end

      :ets.delete(table)
      unless Keyword.get(opts, :keep, false), do: File.rm_rf(tmp)
    end
  end

  defp execute_steps([], _server, state), do: state

  defp execute_steps([step | rest], server, state) do
    state = %{state | llm_calls: state.llm_calls + 1}

    case step do
      {:answer, text} ->
        %{state | answer: text}

      calls when is_list(calls) ->
        state = Enum.reduce(calls, state, fn call, acc -> execute_call(call, server, acc) end)
        execute_steps(rest, server, state)
    end
  end

  defp execute_call({"computer_use", params}, server, state) when is_map(params) do
    action = to_string(params["action"] || "")

    result =
      try do
        Server.execute(server, action, params)
      catch
        :exit, reason -> {:error, "server exit: #{inspect(reason)}"}
      end

    state = %{
      state
      | tool_calls: state.tool_calls + 1,
        actions: [action | state.actions]
    }

    case result do
      {:ok, {:image, %{data: b64}}} ->
        bytes =
          try do
            byte_size(Base.decode64!(b64))
          rescue
            _ -> 0
          end

        %{
          state
          | screenshot_bytes: state.screenshot_bytes + bytes,
            screenshots: state.screenshots + 1
        }

      {:ok, _} ->
        state

      {:error, reason} ->
        %{state | errors: state.errors ++ [%{action: action, reason: to_string(reason)}]}

      other ->
        %{state | errors: state.errors ++ [%{action: action, reason: inspect(other)}]}
    end
  end

  defp execute_call({name, _params}, _server, state) do
    %{
      state
      | errors:
          state.errors ++ [%{action: to_string(name), reason: "unsupported tool in CU bench"}]
    }
  end

  defp stop_server(server) do
    if Process.alive?(server), do: GenServer.stop(server, :normal, 2_000)
  catch
    :exit, _ -> :ok
  end

  defp par_tool_calls(steps) do
    Enum.reduce(steps, 0, fn
      calls, acc when is_list(calls) -> acc + length(calls)
      _, acc -> acc
    end)
  end

  # ── Checks ────────────────────────────────────────────────────────────

  defp evaluate_expect(expect, state) do
    checks =
      Enum.map(expect, fn {key, expected} ->
        {pass, detail} = check(key, expected, state)
        %{name: to_string(key), pass: pass, detail: detail}
      end)

    {Enum.all?(checks, & &1.pass), checks}
  end

  defp check(:answer_matches, regex, state) do
    ok = is_binary(state.answer) and Regex.match?(regex, state.answer)
    {ok, "answer=#{inspect(state.answer)}"}
  end

  defp check(:answer_lacks, text, state) do
    ok = is_binary(state.answer) and not String.contains?(state.answer, text)
    {ok, "answer=#{inspect(state.answer)}"}
  end

  defp check(:tool_calls, n, state),
    do: {state.tool_calls == n, "tool_calls=#{state.tool_calls} expected=#{n}"}

  defp check(:min_tool_calls, n, state),
    do: {state.tool_calls >= n, "tool_calls=#{state.tool_calls} min=#{n}"}

  defp check(:actions, expected, state) do
    got = Enum.reverse(state.actions)
    {got == expected, "actions=#{inspect(got)} expected=#{inspect(expected)}"}
  end

  defp check(:screenshots, n, state),
    do: {state.screenshots == n, "screenshots=#{state.screenshots} expected=#{n}"}

  defp check(:min_screenshots, n, state),
    do: {state.screenshots >= n, "screenshots=#{state.screenshots} min=#{n}"}

  defp check(:screenshot_bytes_at_least, n, state),
    do: {state.screenshot_bytes >= n, "screenshot_bytes=#{state.screenshot_bytes} min=#{n}"}

  defp check(:no_errors, true, state),
    do: {state.errors == [], "errors=#{inspect(state.errors)}"}

  defp check(:errors_include, text, state) do
    ok = Enum.any?(state.errors, &String.contains?(&1.reason, text))
    {ok, "errors=#{inspect(state.errors)}"}
  end

  defp check(other, expected, state),
    do:
      {false,
       "unknown check #{inspect(other)}=#{inspect(expected)} state=#{inspect(Map.take(state, [:tool_calls, :errors]))}"}

  defp error_summary([]), do: nil

  defp error_summary(errors) do
    errors |> Enum.map(fn e -> "#{e.action}: #{e.reason}" end) |> Enum.join("; ")
  end

  # ── Report helpers ────────────────────────────────────────────────────

  @doc "Compact totals across a CU bench run's rows."
  def summary(rows) do
    passed = Enum.count(rows, &(&1.pass == true))
    total = length(rows)

    %{
      tasks: total,
      passed: passed,
      success_rate: if(total == 0, do: 0.0, else: Float.round(passed / total, 4)),
      total_wall_ms: rows |> Enum.map(& &1.wall_ms) |> Enum.sum(),
      total_llm_calls: rows |> Enum.map(& &1.llm_calls) |> Enum.sum(),
      total_tool_calls: rows |> Enum.map(& &1.tool_calls) |> Enum.sum(),
      total_screenshot_bytes: rows |> Enum.map(& &1.screenshot_bytes) |> Enum.sum(),
      total_prompts: rows |> Enum.map(& &1.prompt_chars) |> Enum.sum()
    }
  end

  @doc "Human-readable table for a CU bench run's rows."
  def table(rows) do
    header =
      String.pad_trailing("task", 24) <>
        String.pad_trailing("ok", 6) <>
        String.pad_leading("wall", 8) <>
        String.pad_leading("llm", 5) <>
        String.pad_leading("tools", 6) <>
        String.pad_leading("shots", 6) <>
        String.pad_leading("bytes", 8) <>
        String.pad_leading("prompts", 8)

    lines =
      Enum.map(rows, fn r ->
        String.pad_trailing(r.id, 24) <>
          String.pad_trailing(if(r.pass, do: "pass", else: "FAIL"), 6) <>
          String.pad_leading(to_string(r.wall_ms), 8) <>
          String.pad_leading(to_string(r.llm_calls), 5) <>
          String.pad_leading(to_string(r.tool_calls), 6) <>
          String.pad_leading(to_string(r.screenshots), 6) <>
          String.pad_leading(to_string(r.screenshot_bytes), 8) <>
          String.pad_leading(to_string(r.prompt_chars), 8)
      end)

    s = summary(rows)

    footer =
      "#{s.passed}/#{s.tasks} tasks passed · wall #{s.total_wall_ms}ms · #{s.total_llm_calls} llm calls · " <>
        "#{s.total_tool_calls} tool calls · #{s.total_screenshot_bytes} screenshot bytes · #{s.total_prompts} prompt chars"

    Enum.join([header | lines] ++ ["", footer], "\n")
  end

  @doc "Run the CU bench, print the table and halt 0/1 (used by scripts)."
  def main(argv \\ []) do
    {ok, lines} = run_cli(argv)
    Enum.each(lines, &IO.puts/1)
    System.halt(if ok, do: 0, else: 1)
  end

  @doc "Run the CU bench and return `{ok?, lines}`."
  def run_cli(argv \\ []) do
    {opts, _args, invalid} =
      OptionParser.parse(argv, strict: [only: :string, root: :string, out: :string])

    if invalid != [] do
      {false, ["unknown option(s): #{Enum.map_join(invalid, ", ", &elem(&1, 0))}"]}
    else
      run_opts =
        [root: opts[:root]]
        |> Enum.reject(fn {_k, v} -> is_nil(v) end)
        |> Keyword.put(:only, split(opts[:only]))

      case run(run_opts) do
        {:ok, doc} ->
          if opts[:out], do: Report.write!(opts[:out], doc)
          {doc.cu_summary.passed == doc.cu_summary.tasks, [table(doc.tasks)]}

        {:error, reason} ->
          {false, [reason]}
      end
    end
  end

  defp split(nil), do: []
  defp split(s), do: s |> String.split(",", trim: true) |> Enum.map(&String.trim/1)

  defp run_id do
    stamp = DateTime.utc_now() |> Calendar.strftime("%Y%m%d-%H%M%S")
    "#{stamp}-#{:crypto.strong_rand_bytes(2) |> Base.encode16(case: :lower)}"
  end

  defp osa_version do
    case :application.get_key(:optimal_system_agent, :vsn) do
      {:ok, vsn} -> to_string(vsn)
      _ -> nil
    end
  end
end
