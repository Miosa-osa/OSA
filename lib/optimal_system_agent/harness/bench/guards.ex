defmodule OptimalSystemAgent.Harness.Bench.Guards do
  @moduledoc """
  CI guards for the computer-use static prefix and per-action latency.

    * `prefix_report/0` — approximate token count of the `computer_use` prompt
      plus tool schema/description (the part of every request that is resent
      on every call). Guarded against `guards.prefix_tokens_max` in
      `docs/bench/cu-bench-baseline.json`.
    * `measure_action_latency/1` — runs each computer-use action through
      `ComputerUse.Server` on the deterministic stub adapter and reports
      p50/p95/max. Guarded against `guards.action_latency_p95_ms_max` and
      `guards.action_latency_max_ms_max`.
  """

  alias OptimalSystemAgent.Harness.Bench.CuBench
  alias OptimalSystemAgent.Tools.Builtins.ComputerUse.{Prompt, Server, Tool}

  @png_1x1 Base.decode64!(
             "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII="
           )

  @stub_tree [
    %{
      role: "button",
      name: "Export",
      x: 1180,
      y: 72,
      width: 88,
      height: 32,
      actions: ["AXPress"]
    },
    %{role: "button", name: "Settings", x: 120, y: 80, width: 64, height: 28},
    %{role: "statictext", name: "Ready", x: 20, y: 20, width: 100, height: 20},
    %{role: "textfield", name: "Message", x: 300, y: 700, width: 400, height: 32}
  ]

  @actions [
    {"get_tree", %{}},
    {"find", %{"text" => "Export"}},
    {"screenshot", %{}},
    {"click", %{"x" => 10, "y" => 20}},
    {"type", %{"text" => "hello"}},
    {"key", %{"text" => "enter"}},
    {"scroll", %{"direction" => "down", "amount" => 2}},
    {"act",
     %{
       "steps" => [
         %{"action" => "click", "x" => 10, "y" => 20},
         %{"action" => "type", "text" => "hi"}
       ]
     }},
    {"wait_for", %{"text" => "Ready", "timeout_ms" => 500, "poll_ms" => 25}},
    {"settle", %{"quiet_ms" => 50, "poll_ms" => 25, "timeout_ms" => 500}}
  ]

  @doc "Static-prefix size report (chars and approximate tokens, 4 chars/token)."
  @spec prefix_report() :: map()
  def prefix_report do
    prompt = Prompt.render()
    description = Tool.description()
    schema = Jason.encode!(Tool.parameters())

    prompt_chars = String.length(prompt)
    description_chars = String.length(description)
    schema_chars = String.length(schema)
    total_chars = prompt_chars + description_chars + schema_chars

    %{
      prompt_chars: prompt_chars,
      description_chars: description_chars,
      schema_chars: schema_chars,
      total_chars: total_chars,
      approx_tokens: div(total_chars + 3, 4)
    }
  end

  @doc """
  Measure per-action latency (ms) for every computer-use action on the stub
  adapter. Returns `%{per_action: %{action => ms}, p50: ms, p95: ms, max: ms,
  samples: n}`.
  """
  @spec measure_action_latency(keyword()) :: map()
  def measure_action_latency(opts \\ []) do
    repeats = Keyword.get(opts, :repeats, 3)
    tmp = Path.join(System.tmp_dir!(), "osa-cu-guard-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    screenshot_path = Path.join(tmp, "screen.png")
    File.write!(screenshot_path, @png_1x1)

    table = :ets.new(:osa_cu_guard, [:public, :set])
    :ets.insert(table, {:seq, 0})
    prev = Application.get_env(:optimal_system_agent, :cu_bench_mock)

    Application.put_env(:optimal_system_agent, :cu_bench_mock, %{
      ets: table,
      tree: @stub_tree,
      screenshot_path: screenshot_path
    })

    try do
      {:ok, server} =
        Server.start(
          adapter: CuBench.MockAdapter,
          platform: :linux_x11,
          session_id: "cu-guard-#{System.unique_integer([:positive])}",
          idle_timeout_ms: 60_000
        )

      # Warm the server/table once so the first action doesn't pay process-start cost.
      _ = Server.execute(server, "get_tree", %{})

      per_action =
        Map.new(@actions, fn {action, params} ->
          samples =
            for _ <- 1..repeats do
              {us, _result} = :timer.tc(fn -> Server.execute(server, action, params) end)
              us / 1000
            end

          {action, Float.round(median(samples), 3)}
        end)

      stop_server(server)
      values = Map.values(per_action) |> Enum.sort()

      %{
        per_action: per_action,
        p50: Float.round(percentile(values, 50), 3),
        p95: Float.round(percentile(values, 95), 3),
        max: Float.round(List.last(values), 3),
        samples: repeats
      }
    after
      if prev == nil do
        Application.delete_env(:optimal_system_agent, :cu_bench_mock)
      else
        Application.put_env(:optimal_system_agent, :cu_bench_mock, prev)
      end

      :ets.delete(table)
      File.rm_rf(tmp)
    end
  end

  @doc """
  Evaluate both guards against a baseline's `"guards"` map (or explicit map).
  Returns `{ok?, [%{name, pass, detail}]}`.
  """
  @spec check(map(), map(), map()) :: {boolean(), [map()]}
  def check(prefix, latency, guards) when is_map(guards) do
    prefix_max = guards["prefix_tokens_max"] || guards[:prefix_tokens_max] || 2_500
    p95_max = guards["action_latency_p95_ms_max"] || guards[:action_latency_p95_ms_max] || 50.0
    max_max = guards["action_latency_max_ms_max"] || guards[:action_latency_max_ms_max] || 250.0

    checks = [
      %{
        name: "prefix_tokens",
        pass: prefix.approx_tokens <= prefix_max,
        detail: "~#{prefix.approx_tokens} tokens (cap #{prefix_max}, #{prefix.total_chars} chars)"
      },
      %{
        name: "action_latency_p95",
        pass: latency.p95 <= p95_max,
        detail: "p95=#{latency.p95}ms (cap #{p95_max}ms)"
      },
      %{
        name: "action_latency_max",
        pass: latency.max <= max_max,
        detail: "max=#{latency.max}ms (cap #{max_max}ms)"
      }
    ]

    {Enum.all?(checks, & &1.pass), checks}
  end

  @doc "Run both guards and return `{ok?, report}`."
  def run(guards \\ %{}) do
    prefix = prefix_report()
    latency = measure_action_latency()
    {ok, checks} = check(prefix, latency, guards)
    {ok, %{prefix: prefix, latency: latency, checks: checks}}
  end

  defp median([]), do: 0.0

  defp median(values) do
    sorted = Enum.sort(values)
    len = length(sorted)
    mid = div(len, 2)

    if rem(len, 2) == 1 do
      Enum.at(sorted, mid)
    else
      (Enum.at(sorted, mid - 1) + Enum.at(sorted, mid)) / 2
    end
  end

  defp percentile([], _p), do: 0.0

  defp percentile(sorted, p) do
    idx = max(ceil(p / 100 * length(sorted)) - 1, 0)
    Enum.at(sorted, min(idx, length(sorted) - 1))
  end

  defp stop_server(server) do
    if Process.alive?(server), do: GenServer.stop(server, :normal, 2_000)
  catch
    :exit, _ -> :ok
  end
end
