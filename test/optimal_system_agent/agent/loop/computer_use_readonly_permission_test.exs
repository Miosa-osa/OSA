defmodule OptimalSystemAgent.Agent.Loop.ComputerUseReadonlyPermissionTest do
  @moduledoc """
  Perception actions on `computer_use` are read-only and must not prompt.

  The loop's read-only tier check is name-based, so `computer_use` used to fall
  through to the default `:ask` decision for every call — including `screenshot`
  and `get_tree`. On an unattended (headless) session that meant the agent could
  not even LOOK at the screen without an approval round trip or a fail-closed
  block. The tool already declares per-input `read_only?/2`; the loop now
  consults it.
  """
  use ExUnit.Case, async: false

  alias OptimalSystemAgent.Agent.Attendance
  alias OptimalSystemAgent.Agent.Loop
  alias OptimalSystemAgent.Agent.Loop.ToolExecutor

  setup do
    prior =
      Application.get_env(:optimal_system_agent, :non_interactive_permission_bypass, false)

    Application.put_env(:optimal_system_agent, :non_interactive_permission_bypass, false)

    sid = "cu-ro-#{System.unique_integer([:positive])}"
    Attendance.put_channel(sid, :headless)

    on_exit(fn ->
      Application.put_env(:optimal_system_agent, :non_interactive_permission_bypass, prior)
    end)

    {:ok, sid: sid}
  end

  defp state(sid, overrides \\ []) do
    struct(Loop, [session_id: sid, channel: :headless, permission_mode: :ask] ++ overrides)
  end

  defp tool(name, args),
    do: %{id: "tc-#{System.unique_integer([:positive])}", name: name, arguments: args}

  describe "read-only computer_use actions" do
    test "screenshot is allowed without prompting on an unattended session", %{sid: sid} do
      assert :allow =
               ToolExecutor.approve_tool_call(
                 tool("computer_use", %{"action" => "screenshot"}),
                 state(sid)
               )
    end

    test "get_tree is allowed without prompting", %{sid: sid} do
      assert :allow =
               ToolExecutor.approve_tool_call(
                 tool("computer_use", %{"action" => "get_tree"}),
                 state(sid)
               )
    end

    test "wait is allowed without prompting", %{sid: sid} do
      assert :allow =
               ToolExecutor.approve_tool_call(
                 tool("computer_use", %{"action" => "wait", "seconds" => 1}),
                 state(sid)
               )
    end
  end

  describe "mutating computer_use actions" do
    test "click still reaches the permission gate", %{sid: sid} do
      assert {:blocked, msg} =
               ToolExecutor.approve_tool_call(
                 tool("computer_use", %{"action" => "click", "x" => 10, "y" => 10}),
                 state(sid)
               )

      assert msg =~ "fail closed"
    end

    test "type still reaches the permission gate", %{sid: sid} do
      assert {:blocked, _} =
               ToolExecutor.approve_tool_call(
                 tool("computer_use", %{"action" => "type", "text" => "hello"}),
                 state(sid)
               )
    end

    test "a missing action is not treated as read-only", %{sid: sid} do
      assert {:blocked, _} =
               ToolExecutor.approve_tool_call(tool("computer_use", %{}), state(sid))
    end
  end
end
