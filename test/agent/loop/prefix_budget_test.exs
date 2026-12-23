defmodule OptimalSystemAgent.Agent.Loop.PrefixBudgetTest do
  @moduledoc """
  CI guard on the static prefix token count (docs/BENCHMARKS.md) plus cache
  token metrics in the request trace / turn trace.
  """
  use ExUnit.Case, async: false

  alias OptimalSystemAgent.Agent.Loop.{ContextTrace, PrefixBudget}
  alias OptimalSystemAgent.Agent.TurnTrace

  describe "PrefixBudget" do
    test "documented baseline matches docs/BENCHMARKS.md" do
      docs = File.read!(Path.expand("../../../docs/BENCHMARKS.md", __DIR__))
      baseline = PrefixBudget.documented_baseline()

      assert baseline.tool_schemas == 7_259
      assert baseline.static_base == 6_340
      assert baseline.world_state == 2_865
      assert baseline.volatile_tail == 1_215
      assert baseline.total == 17_679

      for n <- ["7,259", "6,340", "2,865", "1,215"] do
        assert docs =~ n,
               "docs/BENCHMARKS.md no longer records #{n} — update PrefixBudget baseline"
      end
    end

    test "the measured static prefix stays within its budgets" do
      measurement = PrefixBudget.measure()

      assert measurement.static_base_full > 0
      assert measurement.tool_schemas > 0
      assert measurement.tool_count > 0
      assert measurement.total_prefix == measurement.system_total + measurement.tool_schemas

      violations = PrefixBudget.violations(measurement)
      assert violations == [], "prefix budget exceeded: #{inspect(violations)}"
      assert PrefixBudget.within_budget?(measurement)
    end

    test "violations are reported when a component exceeds its budget" do
      bad = Map.put(PrefixBudget.measure(), :tool_schemas, 999_999)
      refute PrefixBudget.within_budget?(bad)
      assert [{:tool_schemas, 999_999, _}] = PrefixBudget.violations(bad)
    end
  end

  describe "cache token metrics in traces" do
    setup do
      trace_file =
        Path.join(System.tmp_dir!(), "osa_trace_#{System.unique_integer([:positive])}.jsonl")

      prev_enabled = System.get_env("OSA_CONTEXT_TRACE")
      prev_file = System.get_env("OSA_CONTEXT_TRACE_FILE")
      System.put_env("OSA_CONTEXT_TRACE", "1")
      System.put_env("OSA_CONTEXT_TRACE_FILE", trace_file)

      on_exit(fn ->
        if prev_enabled,
          do: System.put_env("OSA_CONTEXT_TRACE", prev_enabled),
          else: System.delete_env("OSA_CONTEXT_TRACE")

        if prev_file,
          do: System.put_env("OSA_CONTEXT_TRACE_FILE", prev_file),
          else: System.delete_env("OSA_CONTEXT_TRACE_FILE")

        File.rm(trace_file)
      end)

      {:ok, trace_file: trace_file}
    end

    test "ContextTrace.usage records cache read/write tokens and hit rate", %{trace_file: file} do
      sid = "trace-cache-#{System.unique_integer([:positive])}"

      :ok =
        ContextTrace.usage(sid, %{
          input_tokens: 1_000,
          output_tokens: 100,
          cache_read_input_tokens: 8_000,
          cache_creation_input_tokens: 1_000
        })

      [line] = file |> File.read!() |> String.split("\n", trim: true)
      rec = Jason.decode!(line)

      assert rec["cache"]["read_tokens"] == 8_000
      assert rec["cache"]["write_tokens"] == 1_000
      assert rec["cache"]["input_tokens"] == 1_000
      assert_in_delta rec["cache"]["hit_rate"], 0.8, 0.0001
    end

    test "ContextTrace.dump carries the session's cache attribution status", %{trace_file: file} do
      sid = "trace-dump-#{System.unique_integer([:positive])}"

      :ok =
        ContextTrace.dump(sid, [%{role: "user", content: "hi"}], model: "m", provider: :anthropic)

      [line] = file |> File.read!() |> String.split("\n", trim: true)
      rec = Jason.decode!(line)

      assert is_map(rec["cache"])
      assert Map.has_key?(rec["cache"], "hit_rate")
      assert Map.has_key?(rec["cache"], "requests")
    end

    test "TurnTrace.record_llm reads the provider cache token keys" do
      sid = "turn-cache-#{System.unique_integer([:positive])}"
      TurnTrace.begin_turn(sid, %{model: "m", provider: :anthropic, prompt: "hi"})

      TurnTrace.record_llm(sid, %{
        duration_ms: 10,
        usage: %{
          input_tokens: 500,
          output_tokens: 50,
          cache_read_input_tokens: 4_000,
          cache_creation_input_tokens: 600
        },
        ok: true
      })

      assert %{llm: %{cache_read_tokens: 4_000, cache_write_tokens: 600}} = TurnTrace.latest(sid)
      TurnTrace.clear(sid)
    end
  end
end
