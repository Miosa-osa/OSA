defmodule OptimalSystemAgent.ComputerUseBench.MacosLiveTest do
  @moduledoc """
  The 7-task macOSWorld-style execution suite. Deterministic tasks are covered
  by `skybench_test.exs`; the live host tasks here are gated on macOS +
  `OSA_CU_LIVE=1` and are reported as skipped otherwise.
  """
  use ExUnit.Case, async: false

  alias OptimalSystemAgent.Harness.Bench.Suite

  if Suite.live_available?() do
    @tag timeout: 120_000
    test "7-task live macOS execution suite passes" do
      r = Suite.run_live_exec(live: true)
      assert r.total == 7

      assert r.passed == 7,
             "task failures: #{inspect(Enum.reject(r.tasks, &(&1.status == :pass)))}"

      assert r.ok
    end
  else
    @moduletag skip: "set OSA_CU_LIVE=1 on macOS to run the live host tasks"
    test "7-task live macOS execution suite (gated)" do
      assert true
    end
  end
end
