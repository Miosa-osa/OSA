defmodule OptimalSystemAgent.Harness.Bench.CLI do
  @moduledoc """
  Runner for the OSA computer-use benchmark suites (`scripts/osa-cu-bench`).

  Exits non-zero when any suite fails or regresses below
  `docs/bench/cu-bench-baseline.json`.

      scripts/osa-cu-bench             # deterministic suites + baseline gate
      scripts/osa-cu-bench --live      # also run the macOS host tasks
      scripts/osa-cu-bench --save      # rewrite the baseline JSON
  """

  alias OptimalSystemAgent.Harness.Bench.{CuBench, Guards, Suite}

  @switches [live: :boolean, save: :boolean, baseline: :string, json: :boolean, cu: :boolean]

  @doc "Entry point used by the script; halts the VM with 0 (pass) or 1 (fail)."
  def main(argv \\ []) do
    {ok, lines} = run(argv)
    Enum.each(lines, &IO.puts/1)
    System.halt(if ok, do: 0, else: 1)
  end

  @doc "Run the suites, compare with the baseline, and return `{ok?, output_lines}`."
  def run(argv \\ []) do
    {opts, _args, invalid} = OptionParser.parse(argv, strict: @switches)

    if invalid != [] do
      {false, ["unknown option(s): #{Enum.map_join(invalid, ", ", &elem(&1, 0))}"]}
    else
      result = Suite.run_all(live: opts[:live] == true)
      baseline_path = opts[:baseline] || Suite.baseline_path()

      {baseline_ok, baseline_note} =
        if opts[:save] do
          Suite.baseline_document(result)
          |> Jason.encode_to_iodata!(pretty: true)
          |> then(fn data -> File.write!(baseline_path, [data, "\n"]) end)

          {true, "saved baseline -> #{baseline_path}"}
        else
          case Suite.load_baseline(baseline_path) do
            {:ok, baseline} ->
              case Suite.compare_to_baseline(result, baseline) do
                :ok -> {true, "baseline: OK (#{baseline_path})"}
                {:error, reason} -> {false, "baseline: FAIL — #{reason}"}
              end

            {:error, reason} ->
              {false, "baseline: #{reason}"}
          end
        end

      {cu_ok, cu_lines, cu_extra} =
        maybe_run_cu(opts[:cu] == true, opts[:baseline] || Suite.baseline_path())

      ok = result.ok and baseline_ok and cu_ok

      lines =
        if opts[:json] do
          result_to_map(result)
          |> Map.merge(%{
            "ok" => ok,
            "baseline_ok" => baseline_ok,
            "baseline" => baseline_note
          })
          |> Map.merge(cu_extra)
          |> Jason.encode!(pretty: true)
          |> List.wrap()
        else
          scoreboard(result) ++ [baseline_note] ++ cu_lines
        end

      {ok, lines}
    end
  end

  defp maybe_run_cu(false, _baseline_path), do: {true, [], %{}}

  defp maybe_run_cu(true, baseline_path) do
    baseline =
      case Suite.load_baseline(baseline_path) do
        {:ok, b} -> b
        _ -> %{}
      end

    guards_cfg = baseline["guards"] || %{}

    case CuBench.run() do
      {:ok, doc} ->
        {guards_ok, guard_report} = Guards.run(guards_cfg)
        expected = baseline["cu_bench"] || %{}

        base_ok =
          doc.cu_summary.passed >= (expected["passed"] || 0) and
            doc.cu_summary.tasks >= (expected["tasks"] || 0)

        cu_ok = doc.cu_summary.passed == doc.cu_summary.tasks and guards_ok and base_ok

        guard_lines =
          Enum.map(guard_report.checks, fn c ->
            "  guard #{c.name}: #{if c.pass, do: "OK", else: "FAIL"} — #{c.detail}"
          end)

        lines =
          [
            "",
            "CU bench (mock adapter, deterministic):",
            CuBench.table(doc.tasks),
            "guards: #{if guards_ok and base_ok, do: "OK", else: "FAIL"}"
          ] ++ guard_lines

        extra = %{
          "cu_bench" => %{
            "tasks" => doc.cu_summary.tasks,
            "passed" => doc.cu_summary.passed,
            "total_llm_calls" => doc.cu_summary.total_llm_calls,
            "total_tool_calls" => doc.cu_summary.total_tool_calls,
            "total_screenshot_bytes" => doc.cu_summary.total_screenshot_bytes,
            "total_prompt_chars" => doc.cu_summary.total_prompts
          },
          "guards" => %{
            "ok" => guards_ok,
            "prefix" => guard_report.prefix,
            "latency" => guard_report.latency,
            "checks" => guard_report.checks
          }
        }

        {cu_ok, lines, extra}

      {:error, reason} ->
        {false, ["", "CU bench: FAIL — #{reason}"], %{"cu_bench" => %{"error" => reason}}}
    end
  end

  defp scoreboard(result) do
    header = [
      "OSA Computer-Use Bench (SkyBench port)",
      " # | Suite                   | Score  | Status | Accuracy | p50 (ms) | Wall",
      "---+-------------------------+--------+--------+----------+----------+-----"
    ]

    rows =
      result.suites
      |> Enum.with_index(1)
      |> Enum.map(fn {suite, idx} ->
        status = if suite.ok, do: "PASS", else: "FAIL"
        p50 = Map.get(suite, :p50_ms)

        "#{String.pad_leading(to_string(idx), 2)} | #{String.pad_trailing(suite.suite, 23)} | " <>
          "#{String.pad_leading("#{suite.passed}/#{suite.total}", 6)} | " <>
          "#{String.pad_trailing(status, 6)} | " <>
          "#{String.pad_leading("#{suite.accuracy_pct}%", 8)} | " <>
          "#{String.pad_leading(if(is_number(p50), do: :erlang.float_to_binary(p50 * 1.0, decimals: 2), else: "-"), 8)} |"
      end)

    details =
      Enum.flat_map(result.suites, fn suite ->
        suite_details(suite)
      end)

    footer = [
      "TOTAL: #{result.passed_cases}/#{result.total_cases} cases (#{result.overall_pct}%) in #{result.wall_ms} ms — #{if result.ok, do: "PASS", else: "FAIL"}"
    ]

    header ++ rows ++ details ++ footer
  end

  defp suite_details(%{suite: "macos_exec"} = suite) do
    [
      "",
      "macos_exec tasks#{if suite.live, do: " (live)", else: " (live tasks skipped)"}:"
      | Enum.map(suite.tasks, fn t ->
          "  #{String.pad_leading(to_string(t.id), 2)} #{String.pad_trailing(t.name, 28)} " <>
            "#{String.pad_trailing(to_string(t.status), 7)} #{t.detail}"
        end)
    ]
  end

  defp suite_details(suite) do
    misses =
      suite
      |> Map.get(:by_category, %{})
      |> Enum.flat_map(fn {cat, stats} ->
        Enum.map(stats.misses, fn miss -> "    MISS [#{cat}] #{miss}" end)
      end)

    if misses == [], do: [], else: ["", "#{suite.suite} misses:" | misses]
  end

  defp result_to_map(result) do
    %{
      "ok" => result.ok,
      "passed_cases" => result.passed_cases,
      "total_cases" => result.total_cases,
      "overall_pct" => result.overall_pct,
      "wall_ms" => result.wall_ms,
      "suites" =>
        Enum.map(result.suites, fn suite ->
          suite
          |> Map.new(fn {k, v} -> {to_string(k), v} end)
        end)
    }
  end
end
