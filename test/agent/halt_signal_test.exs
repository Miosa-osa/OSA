defmodule OptimalSystemAgent.Agent.HaltSignalTest do
  use ExUnit.Case, async: false

  alias OptimalSystemAgent.Agent.HaltSignal

  setup do
    HaltSignal.init_table()
    on_exit(fn -> Process.delete(:osa_halt) end)
    :ok
  end

  test "signal and take round-trip once per session" do
    sid = "halt-#{System.unique_integer([:positive])}"
    :ok = HaltSignal.signal(sid, :finished, %{summary: "done"})
    assert {_kind, %{summary: "done"}} = HaltSignal.take(sid)
    assert HaltSignal.take(sid) == nil
  end

  test "clear discards a pending halt" do
    sid = "halt-#{System.unique_integer([:positive])}"
    HaltSignal.signal(sid, :finished, %{summary: "done"})
    HaltSignal.clear(sid)
    assert HaltSignal.take(sid) == nil
  end

  test "ReactLoop.run consumes a halt and returns the summary without calling a model" do
    sid = "halt-loop-#{System.unique_integer([:positive])}"
    HaltSignal.signal(sid, :finished, %{summary: "Task finished cleanly."})

    state = %{iteration: 0, session_id: sid, messages: []}
    assert {"Task finished cleanly.", ^state} = OptimalSystemAgent.Agent.Loop.ReactLoop.run(state)
  end
end
