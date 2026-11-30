defmodule OptimalSystemAgent.Agent.Safety.McpPathGuardTest do
  # Changes the working directory, so it cannot run beside other tests.
  use ExUnit.Case, async: false

  alias OptimalSystemAgent.Agent.Safety.DangerousCommands, as: DC

  # A chat working in the home folder sent canvas writes whose arguments hold no
  # path at all; the empty path expanded to the home folder and every write was
  # refused as "deleting a root/home path".
  setup do
    previous = File.cwd!()
    File.cd!(System.user_home!())
    on_exit(fn -> File.cd!(previous) end)
  end

  test "an mcp__ call with no path argument is not a delete of the working folder" do
    put_frame = %{
      name: "mcp__miosa_canvas__canvas_put_frame",
      arguments: %{
        "frame" => %{"id" => "frame_1", "html" => "<main><h1>Hi</h1></main>", "width" => 390}
      }
    }

    edit_layers = %{
      name: "mcp__miosa_canvas__canvas_edit_layers",
      arguments: %{
        "edit" => %{
          "frameId" => "frame_1",
          "mutationId" => "m1",
          "operations" => [
            %{"type" => "delete", "nodeId" => "n1"},
            %{"type" => "set_text", "nodeId" => "n2", "text" => "x"}
          ]
        }
      }
    }

    assert DC.blocked?(put_frame) == :ok
    assert DC.blocked?(edit_layers) == :ok
  end

  test "an mcp__ call whose first string is an ID is not read as a path" do
    assert DC.blocked?(%{name: "mcp__miosa_canvas__canvas_update", arguments: %{"title" => "."}}) ==
             :ok
  end

  test "an mcp__ delete that names the home folder is still refused" do
    assert {:blocked, _} =
             DC.blocked?(%{name: "mcp__fs__delete", arguments: %{"path" => System.user_home!()}})

    assert {:blocked, _} = DC.blocked?(%{name: "mcp__fs__delete", arguments: %{"target" => "~"}})
  end
end
