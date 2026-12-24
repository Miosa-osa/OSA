defmodule OptimalSystemAgent.Tools.Builtins.ComputerUse.ServerBatchWaitTest do
  @moduledoc """
  Coverage for the computer_use server upgrades:
    * get_tree temporal diff (first full, later diffs)
    * act batching with stop-at-first-failure
    * wait_for / settle condition waits
    * screenshot normalization + coordinate mapping to logical points
  """
  use ExUnit.Case, async: false

  alias OptimalSystemAgent.Tools.Builtins.ComputerUse.Server

  @table :cu_batch_test

  defmodule MockAdapter do
    @behaviour OptimalSystemAgent.Tools.Builtins.ComputerUse.Adapter

    @table :cu_batch_test

    def available?, do: true

    def screenshot(_opts) do
      {:ok, :ets.lookup_element(@table, :screenshot_path, 2)}
    end

    def screen_info, do: {:ok, %{width: 2000, height: 1000, scale: 2.0}}

    def click(x, y) do
      case :ets.lookup(@table, :test_pid) do
        [{:test_pid, pid}] -> send(pid, {:click, x, y})
        _ -> :ok
      end

      :ok
    end

    def double_click(_x, _y), do: :ok
    def type_text("boom"), do: {:error, "type failed"}
    def type_text("timeout"), do: {:error, "command timed out"}
    def type_text(_text), do: :ok
    def key_press(_combo), do: :ok
    def scroll(_dir, _amount), do: :ok
    def move_mouse(_x, _y), do: :ok
    def drag(_fx, _fy, _tx, _ty), do: :ok

    def get_tree do
      seq = :ets.lookup_element(@table, :trees, 2)
      n = :ets.update_counter(@table, :tree_calls, {2, 1}, {:tree_calls, 0})
      {:ok, Enum.at(seq, min(n - 1, length(seq) - 1))}
    end

    def wait(_seconds), do: :ok
  end

  @tree_a [
    %{
      role: "button",
      name: "Save",
      x: 500,
      y: 300,
      width: 80,
      height: 30,
      pid: 42,
      actions: ["AXPress"]
    },
    %{role: "textfield", name: "Email", x: 200, y: 150, width: 200, height: 25}
  ]

  @tree_b [
    %{
      role: "button",
      name: "Save",
      x: 500,
      y: 300,
      width: 80,
      height: 30,
      pid: 42,
      actions: ["AXPress"]
    },
    %{role: "textfield", name: "Email", x: 200, y: 150, width: 200, height: 25},
    %{
      role: "button",
      name: "Done",
      x: 700,
      y: 400,
      width: 60,
      height: 30,
      pid: 42,
      actions: ["AXPress"]
    }
  ]

  setup do
    :ets.new(@table, [:named_table, :public, :set])
    :ets.insert(@table, {:test_pid, self()})

    png =
      Base.decode64!(
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII="
      )

    path = Path.join(System.tmp_dir!(), "osa_cu_test_#{System.unique_integer([:positive])}.png")
    File.write!(path, png)
    :ets.insert(@table, {:screenshot_path, path})

    on_exit(fn ->
      if :ets.whereis(@table) != :undefined, do: :ets.delete(@table)
      File.rm(path)
      File.rm(Path.rootname(path) <> ".jpg")
    end)

    :ok
  end

  defp start_server(trees) do
    :ets.insert(@table, {:trees, trees})
    :ets.insert(@table, {:tree_calls, 0})

    {:ok, pid} =
      Server.start_link(adapter: MockAdapter, platform: :macos, session_id: "batch-test")

    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    pid
  end

  describe "get_tree diff" do
    test "first call is full, later call after a mutation returns only the diff" do
      pid = start_server([@tree_a, @tree_b])

      {:ok, first} = Server.execute(pid, "get_tree", %{})
      assert first =~ "[e0] button \"Save\""
      assert first =~ "[e1] textfield \"Email\""

      # a mutating action invalidates the cached tree, keeps the refs
      assert {:ok, _} = Server.execute(pid, "click", %{"x" => 10, "y" => 10})

      {:ok, second} = Server.execute(pid, "get_tree", %{})
      assert second =~ "Changes since the last snapshot"
      assert second =~ "+ [e2] button \"Done\""
      refute second =~ "textfield \"Email\""
    end

    test "no change reports so explicitly" do
      pid = start_server([@tree_a, @tree_a])

      {:ok, _} = Server.execute(pid, "get_tree", %{})
      assert {:ok, _} = Server.execute(pid, "click", %{"x" => 10, "y" => 10})

      {:ok, second} = Server.execute(pid, "get_tree", %{})
      assert second =~ "No changes since the last snapshot"
    end

    test "full: true returns the whole tree again" do
      pid = start_server([@tree_a, @tree_b])

      {:ok, _} = Server.execute(pid, "get_tree", %{})
      assert {:ok, _} = Server.execute(pid, "click", %{"x" => 10, "y" => 10})

      {:ok, second} = Server.execute(pid, "get_tree", %{"full" => true})
      refute second =~ "Changes since"
      assert second =~ "textfield" or second =~ "textfield \"Email\""
      assert second =~ "button \"Done\""
    end

    test "compact drops non-interactive elements and caps size" do
      static = %{
        role: "statictext",
        name: "A long paragraph of text",
        x: 0,
        y: 0,
        width: 10,
        height: 10
      }

      pid = start_server([[static | @tree_a]])

      {:ok, compact} = Server.execute(pid, "get_tree", %{"compact" => true})
      refute compact =~ "A long paragraph of text"
      assert compact =~ "button \"Save\""
    end
  end

  describe "act batching" do
    test "runs steps in order and returns a summary" do
      pid = start_server([@tree_a])

      {:ok, text} =
        Server.execute(pid, "act", %{
          "steps" => [
            %{"action" => "click", "x" => 5, "y" => 6},
            %{"action" => "type", "text" => "hello"}
          ]
        })

      assert text =~ "1. click:"
      assert text =~ "2. type: Typed 5 bytes"
      assert_received {:click, 5, 6}
    end

    test "stops at the first failure and marks remaining steps not executed" do
      pid = start_server([@tree_a])

      {:error, text} =
        Server.execute(pid, "act", %{
          "steps" => [
            %{"action" => "click", "x" => 5, "y" => 6},
            %{"action" => "type", "text" => "boom"},
            %{"action" => "click", "x" => 99, "y" => 99}
          ]
        })

      assert text =~ "2. type: ERROR: type failed"
      assert text =~ "Not executed: 1 remaining step(s) after step 2 failed."
      assert_received {:click, 5, 6}
      refute_received {:click, 99, 99}
    end
  end

  describe "wait_for" do
    test "returns as soon as the condition appears" do
      pid = start_server([@tree_a, @tree_a, @tree_b])

      {:ok, text} =
        Server.execute(pid, "wait_for", %{
          "text" => "Done",
          "timeout_ms" => 2_000,
          "poll_ms" => 50
        })

      assert text =~ "Condition met after"
    end

    test "times out when the condition never appears" do
      pid = start_server([@tree_a])

      {:error, text} =
        Server.execute(pid, "wait_for", %{"text" => "Never", "timeout_ms" => 150, "poll_ms" => 50})

      assert text =~ "wait_for timed out"
    end

    test "gone: true waits for the text to disappear" do
      tree_without_email = [
        %{
          role: "button",
          name: "Done",
          x: 700,
          y: 400,
          width: 60,
          height: 30,
          pid: 42,
          actions: ["AXPress"]
        }
      ]

      pid = start_server([@tree_a, tree_without_email])

      {:ok, text} =
        Server.execute(pid, "wait_for", %{
          "text" => "Email",
          "gone" => true,
          "timeout_ms" => 1_000,
          "poll_ms" => 25
        })

      assert text =~ "Condition met after"
    end
  end

  describe "settle" do
    test "returns once the tree is stable for the quiet window" do
      pid = start_server([@tree_a])

      {:ok, text} =
        Server.execute(pid, "settle", %{"quiet_ms" => 80, "poll_ms" => 25, "timeout_ms" => 1_000})

      assert text =~ "Settled after"
    end
  end

  describe "guard rails" do
    test "repeating the same action reflects at 2 and halts at 4" do
      pid = start_server([@tree_a])

      {:ok, _} = Server.execute(pid, "click", %{"x" => 5, "y" => 5})
      {:ok, second} = Server.execute(pid, "click", %{"x" => 5, "y" => 5})
      assert second =~ "Trajectory reflection"

      {:ok, _} = Server.execute(pid, "click", %{"x" => 5, "y" => 5})

      assert {:error, "DOOM_LOOP_HALTED: " <> _} =
               Server.execute(pid, "click", %{"x" => 5, "y" => 5})
    end

    test "an uncertain mutating failure requires an observation before the next mutation" do
      pid = start_server([@tree_a])

      assert {:error, "command timed out"} = Server.execute(pid, "type", %{"text" => "timeout"})

      assert {:error, "UNCERTAIN_ACTION_REQUIRES_OBSERVE: " <> _} =
               Server.execute(pid, "click", %{"x" => 5, "y" => 5})

      # a perception action clears the flag
      assert {:ok, _} = Server.execute(pid, "get_tree", %{})
      assert {:ok, _} = Server.execute(pid, "click", %{"x" => 5, "y" => 5})
    end

    test "read-only actions never trigger the doom-loop guard" do
      pid = start_server([@tree_a])

      for _ <- 1..5 do
        assert {:ok, _} = Server.execute(pid, "get_tree", %{"force_refresh" => true})
      end
    end
  end

  describe "policy gate" do
    test "clicking a Pay button asks for confirmation; confirmed: true proceeds" do
      tree = [
        %{
          role: "button",
          name: "Pay now",
          x: 100,
          y: 100,
          width: 80,
          height: 30,
          pid: 42,
          actions: ["AXPress"]
        }
      ]

      pid = start_server([tree])
      {:ok, _} = Server.execute(pid, "get_tree", %{})

      assert {:error, "Approval required: " <> _} =
               Server.execute(pid, "click", %{"target" => "e0"})

      refute_received {:click, _, _}

      assert {:ok, _} = Server.execute(pid, "click", %{"target" => "e0", "confirmed" => true})
      assert_received {:click, 140, 115}
    end

    test "typing a secret is blocked" do
      pid = start_server([@tree_a])

      assert {:error, "Blocked: " <> _} =
               Server.execute(pid, "type", %{"text" => "sk-abcdefghijklmnopqrstuvwx"})
    end

    test "act steps also pass through the policy gate" do
      tree = [
        %{
          role: "button",
          name: "Delete",
          x: 100,
          y: 100,
          width: 80,
          height: 30,
          pid: 42,
          actions: ["AXPress"]
        }
      ]

      pid = start_server([tree])
      {:ok, _} = Server.execute(pid, "get_tree", %{})

      assert {:error, text} =
               Server.execute(pid, "act", %{
                 "steps" => [%{"action" => "click", "target" => "e0"}]
               })

      assert text =~ "Approval required"
    end
  end

  describe "find" do
    test "finds a matching element and returns its ref" do
      pid = start_server([@tree_a])
      {:ok, text} = Server.execute(pid, "find", %{"text" => "save"})
      assert text =~ "[e0] button \"Save\""
      assert text =~ "score=1.0"
    end

    test "role filter excludes other roles" do
      pid = start_server([@tree_a])
      {:ok, text} = Server.execute(pid, "find", %{"text" => "Save", "role" => "link"})
      assert text =~ "No elements matched"
    end
  end

  describe "screenshot normalization and coordinate mapping" do
    test "screenshot is resized to logical points, JPEG encoded, and model coords map back" do
      pid = start_server([@tree_a])

      {:ok, {:image, %{media_type: mt, data: data, path: path}}} =
        Server.execute(pid, "screenshot", %{})

      assert mt == "image/jpeg"
      assert is_binary(data) and byte_size(data) > 0
      assert String.ends_with?(path, ".jpg")
      assert File.regular?(path)

      state = :sys.get_state(pid)
      sx = state.coord_scale.x
      sy = state.coord_scale.y

      # 2000x1000 logical, capped to 1568/1.15MP -> ~1517x758, factor ~1.32
      assert sx > 1.0 and sx < 1.5
      assert sy > 1.0 and sy < 1.5

      assert {:ok, _} = Server.execute(pid, "click", %{"x" => 758, "y" => 379})
      assert_received {:click, cx, cy}
      assert cx == round(758 * sx)
      assert cy == round(379 * sy)
    end

    test "raw: true skips normalization" do
      pid = start_server([@tree_a])

      {:ok, {:image, %{media_type: mt, path: path}}} =
        Server.execute(pid, "screenshot", %{"raw" => true})

      assert mt == "image/png"
      assert String.ends_with?(path, ".png")
    end
  end
end
