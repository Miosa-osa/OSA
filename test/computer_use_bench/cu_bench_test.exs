defmodule OptimalSystemAgent.ComputerUseBench.CuBenchTest do
  use ExUnit.Case, async: false

  alias OptimalSystemAgent.Bench.Report
  alias OptimalSystemAgent.Harness.Bench.{CLI, CuBench, Guards, Suite}

  setup_all do
    {:ok, doc} = CuBench.run()
    %{doc: doc}
  end

  describe "CU bench task set" do
    test "loads the shipped tasks following osabench conventions" do
      tasks = CuBench.load_tasks(Path.join(CuBench.default_root(), "tasks"))
      assert length(tasks) == 6

      for task <- tasks do
        assert is_binary(task.id)
        assert task.id =~ ~r/^[a-z0-9][a-z0-9-]*$/
        assert task.category == "computer-use"
        assert is_binary(task.prompt) and task.prompt != ""
        assert is_list(task.steps) and task.steps != []
        assert is_map(task.expect)
        assert Map.has_key?(task, :failure_mode)
      end
    end

    test "all tasks pass and record the required metrics", %{doc: doc} do
      assert doc.schema == "osa-bench/1"
      assert length(doc.tasks) == 6
      assert doc.cu_summary.tasks == 6
      assert doc.cu_summary.passed == 6
      assert doc.cu_summary.success_rate == 1.0

      for row <- doc.tasks do
        assert row.pass == true
        assert row.success == true
        assert is_integer(row.wall_ms) and row.wall_ms >= 0
        assert is_integer(row.llm_calls) and row.llm_calls >= 2
        assert is_integer(row.tool_calls) and row.tool_calls == row.par_tool_calls
        assert is_integer(row.screenshot_bytes) and row.screenshot_bytes >= 0
        assert is_list(row.prompts) and row.prompts == [task_prompt(row)]
        assert row.prompt_chars == String.length(task_prompt(row))
        assert is_list(row.actions) and row.actions != []
      end
    end

    test "screenshot bytes and policy gate are measured per task", %{doc: doc} do
      rows = Map.new(doc.tasks, &{&1.id, &1})

      assert rows["cu-screenshot-click"].screenshot_bytes == 136
      assert rows["cu-screenshot-click"].screenshots == 2
      assert rows["cu-screenshot-click"].tool_calls == 3

      policy = rows["cu-policy-gate"]
      assert policy.pass
      assert policy.error =~ "Approval required"
      assert policy.tool_calls == 2

      assert doc.cu_summary.total_screenshot_bytes == 136
      assert doc.cu_summary.total_llm_calls == 21
      assert doc.cu_summary.total_tool_calls == 15
    end

    test "only filter runs a subset" do
      {:ok, doc} = CuBench.run(only: ["cu-find-and-click"])
      assert [row] = doc.tasks
      assert row.id == "cu-find-and-click"
      assert row.pass
    end

    test "result document round-trips through Bench.Report", %{doc: doc} do
      dir =
        Path.join(System.tmp_dir!(), "osa-cu-bench-report-#{System.unique_integer([:positive])}")

      on_exit(fn -> File.rm_rf(dir) end)
      path = Path.join(dir, "cu.json")

      Report.write!(path, doc)
      assert {:ok, read} = Report.read(path)
      assert length(read["tasks"]) == 6
      assert read["cu_summary"]["passed"] == 6
    end

    test "failing expectation marks the task failed" do
      task = %{
        id: "cu-negative",
        title: "Negative control",
        category: "computer-use",
        prompt: "Click Export.",
        tree: [%{role: "button", name: "Export", x: 10, y: 10, width: 50, height: 20}],
        steps: [[{"computer_use", %{"action" => "get_tree"}}], {:answer, "Done."}],
        expect: %{answer_matches: ~r/never/i, tool_calls: 1}
      }

      row = CuBench.run_task(task)
      refute row.pass
      refute row.success
      assert Enum.any?(row.checks, &(not &1.pass and &1.name == "answer_matches"))
    end
  end

  describe "CI guards" do
    test "prefix token count stays under the baseline guard" do
      {:ok, baseline} = Suite.load_baseline()
      prefix = Guards.prefix_report()
      cap = baseline["guards"]["prefix_tokens_max"]

      assert prefix.approx_tokens == div(prefix.total_chars + 3, 4)

      assert prefix.approx_tokens <= cap,
             "prefix ~#{prefix.approx_tokens} tokens exceeds cap #{cap}"

      assert prefix.prompt_chars > 0 and prefix.schema_chars > 0
    end

    test "per-action latency on the stub adapter stays under the guard" do
      {:ok, baseline} = Suite.load_baseline()
      guards = baseline["guards"]
      latency = Guards.measure_action_latency(repeats: 2)

      assert map_size(latency.per_action) == 10
      assert Enum.all?(Map.values(latency.per_action), &(&1 >= 0))
      assert latency.p50 <= guards["action_latency_p95_ms_max"]
      assert latency.p95 <= guards["action_latency_p95_ms_max"]
      assert latency.max <= guards["action_latency_max_ms_max"]
    end

    test "guards fail loudly when a cap is exceeded" do
      prefix = Guards.prefix_report()
      latency = %{p50: 1.0, p95: 10.0, max: 20.0}

      {ok, checks} =
        Guards.check(prefix, latency, %{
          "prefix_tokens_max" => 1,
          "action_latency_p95_ms_max" => 1.0
        })

      refute ok
      assert Enum.count(checks, &(not &1.pass)) == 2

      {ok2, _} =
        Guards.check(prefix, latency, %{
          "prefix_tokens_max" => 10_000,
          "action_latency_p95_ms_max" => 100.0
        })

      assert ok2
    end

    test "CLI --cu runs the CU bench and guards" do
      {ok, lines} = CLI.run(["--cu"])
      text = Enum.join(lines, "\n")
      assert ok
      assert text =~ "CU bench (mock adapter, deterministic)"
      assert text =~ "6/6 tasks passed"
      assert text =~ "guards: OK"
      assert text =~ "guard prefix_tokens: OK"
    end
  end

  defp task_prompt(row) do
    task =
      CuBench.load_tasks(Path.join(CuBench.default_root(), "tasks"))
      |> Enum.find(&(&1.id == row.id))

    task.prompt
  end
end
