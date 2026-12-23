defmodule OptimalSystemAgent.Tools.Builtins.ExecCommandTest do
  use ExUnit.Case, async: false

  alias OptimalSystemAgent.Tools.Builtins.ExecCommand.{Manager, Session, Tool}
  alias OptimalSystemAgent.Tools.UseContext

  setup do
    dir = Path.join(System.tmp_dir!(), "osa-exec-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    ctx = %UseContext{
      session_id: "exec-test-#{System.unique_integer([:positive])}",
      permission_tier: :full
    }

    on_exit(fn ->
      # Kill any sessions left by this test.
      for %{id: id} <- Manager.list(), do: Manager.kill(id, "test cleanup")
      File.rm_rf(dir)
    end)

    {:ok, dir: dir, ctx: ctx}
  end

  defp kill_all_sessions do
    for %{id: id} <- Manager.list(), do: Manager.kill(id, "test cleanup")
    :ok
  end

  describe "Manager + Session" do
    test "start runs a short command and returns its output and exit code", %{dir: dir} do
      assert {:ok, id, result} =
               Manager.start("printf 'hello\\n'",
                 cwd: dir,
                 yield_time_ms: 1_000,
                 max_output_tokens: 1_000
               )

      assert is_binary(id)
      assert result.session_id == id
      assert result.output =~ "hello"
      assert result.exit_code == 0
      refute result.running
      assert result.original_token_count > 0
      assert is_number(result.wall_time_seconds)
      assert {:ok, _} = Manager.kill(id, "done")
    end

    test "supports an interactive write/read round trip", %{dir: dir} do
      command = ~S(echo ready; read line; echo "got:$line")

      assert {:ok, id, first} =
               Manager.start(command, cwd: dir, yield_time_ms: 300, max_output_tokens: 1_000)

      assert first.output =~ "ready"
      assert first.running

      assert {:ok, pid} = Manager.lookup(id)
      second = Session.write(pid, "abc\n", 1_500, 1_000)
      assert second.output =~ "got:abc"
      assert second.exit_code == 0
      refute second.running
      Manager.kill(id, "done")
    end

    test "poll returns empty output while a command is still running", %{dir: dir} do
      assert {:ok, id, first} =
               Manager.start("sleep 5", cwd: dir, yield_time_ms: 100, max_output_tokens: 1_000)

      assert first.running
      assert first.output == ""

      assert {:ok, pid} = Manager.lookup(id)
      polled = Session.read(pid, 100, 1_000)
      assert polled.running
      assert polled.output == ""

      Manager.kill(id, "done")
    end

    test "yields before a slow command produces output and returns it on the next read", %{
      dir: dir
    } do
      assert {:ok, id, first} =
               Manager.start("sleep 0.4; echo late",
                 cwd: dir,
                 yield_time_ms: 100,
                 max_output_tokens: 1_000
               )

      assert first.running
      assert first.output == ""

      assert {:ok, pid} = Manager.lookup(id)
      second = Session.read(pid, 2_000, 1_000)
      assert second.output =~ "late"
      assert second.exit_code == 0
      Manager.kill(id, "done")
    end

    test "kill terminates a running process and removes the session", %{dir: dir} do
      assert {:ok, id, _} =
               Manager.start("sleep 30", cwd: dir, yield_time_ms: 100, max_output_tokens: 1_000)

      assert {:ok, result} = Manager.kill(id, "test")
      assert result.killed == true
      assert {:error, :not_found} = Manager.lookup(id)
      assert {:error, :not_found} = Manager.kill(id, "again")
    end

    test "child gets a deterministic scrubbed environment", %{dir: dir, ctx: ctx} do
      System.put_env("OSA_EXEC_TEST_SECRET", "leaked")
      on_exit(fn -> System.delete_env("OSA_EXEC_TEST_SECRET") end)

      assert {:ok, output} =
               Tool.execute(
                 %{"command" => "echo \"$PAGER:$NO_COLOR:$OSA_EXEC_TEST_SECRET\""},
                 ctx
               )

      assert output =~ "cat:1:"
      refute output =~ "leaked"
    end

    test "output cap truncates head/tail and reports original token count", %{dir: dir} do
      command = "head -c 2000 /dev/zero | tr '\\0' 'A'"

      assert {:ok, id, result} =
               Manager.start(command, cwd: dir, yield_time_ms: 1_000, max_output_tokens: 100)

      assert result.output =~ "[omitted"
      assert result.original_token_count >= 400
      assert result.exit_code == 0
      Manager.kill(id, "done")
    end

    test "enforces the max session cap (configurable)", %{dir: dir} do
      kill_all_sessions()
      previous = Application.get_env(:optimal_system_agent, :exec_command_max_sessions)
      Application.put_env(:optimal_system_agent, :exec_command_max_sessions, 2)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:optimal_system_agent, :exec_command_max_sessions, previous),
          else: Application.delete_env(:optimal_system_agent, :exec_command_max_sessions)
      end)

      {:ok, id1, _} =
        Manager.start("sleep 30", cwd: dir, yield_time_ms: 50, max_output_tokens: 100)

      {:ok, id2, _} =
        Manager.start("sleep 30", cwd: dir, yield_time_ms: 50, max_output_tokens: 100)

      assert {:error, msg} =
               Manager.start("sleep 30", cwd: dir, yield_time_ms: 50, max_output_tokens: 100)

      assert msg =~ "Too many exec_command sessions"
      Manager.kill(id1, "done")
      Manager.kill(id2, "done")
    end
  end

  describe "Session.cap_output/2" do
    test "returns short text untouched" do
      assert Session.cap_output("short", 100) == "short"
    end

    test "head/tail truncates long text" do
      out = Session.cap_output(String.duplicate("x", 1000), 100)
      assert out =~ "[omitted 900 chars]"
      assert String.starts_with?(out, "xxxxxxxxxx")
      assert String.ends_with?(out, "xxxxxxxxxx")
    end
  end

  describe "Tool" do
    test "declarations and schema" do
      assert Tool.name() == "exec_command"
      assert "write_stdin" in Tool.aliases()
      assert Tool.should_defer?() == false
      assert Tool.always_load?() == false
      assert Tool.parameters()["properties"]["action"]["enum"] == ~w(start read write kill)
      assert Tool.description() =~ "64 sessions"
    end

    test "validate_input infers action and enforces required fields" do
      assert {:ok, %{"action" => "start"}} =
               Tool.validate_input(%{"command" => "echo hi"}, UseContext.empty())

      assert {:ok, %{"action" => "write"}} =
               Tool.validate_input(
                 %{"session_id" => "exec-1", "chars" => "x\n"},
                 UseContext.empty()
               )

      assert {:ok, %{"action" => "read"}} =
               Tool.validate_input(%{"session_id" => "exec-1"}, UseContext.empty())

      assert {:ok, %{"action" => "read"}} =
               Tool.validate_input(%{"session_id" => "exec-1", "chars" => ""}, UseContext.empty())

      assert {:error, msg, _} = Tool.validate_input(%{}, UseContext.empty())
      assert msg =~ "command"

      assert {:error, msg2, _} = Tool.validate_input(%{"action" => "read"}, UseContext.empty())
      assert msg2 =~ "session_id"

      assert {:error, msg3, _} =
               Tool.validate_input(
                 %{"action" => "write", "session_id" => "exec-1"},
                 UseContext.empty()
               )

      assert msg3 =~ "chars"

      assert {:error, _, _} = Tool.validate_input(%{"action" => "bogus"}, UseContext.empty())
    end

    test "blocks dangerous commands at permission time" do
      assert {:deny, "Blocked:" <> _} =
               Tool.check_permissions(
                 %{"action" => "start", "command" => "rm -rf /"},
                 UseContext.empty()
               )

      assert {:allow, _} =
               Tool.check_permissions(
                 %{"action" => "start", "command" => "echo hi"},
                 UseContext.empty()
               )
    end

    test "start/read/write/kill through the tool", %{dir: dir, ctx: ctx} do
      command = ~S(echo ready; read line; echo "got:$line")

      assert {:ok, start_out} =
               Tool.execute(
                 %{
                   "action" => "start",
                   "command" => command,
                   "workdir" => dir,
                   "yield_time_ms" => 300
                 },
                 ctx
               )

      assert start_out =~ "Chunk ID:"
      assert start_out =~ "Wall time:"
      assert start_out =~ "Process running with session ID exec-"
      assert start_out =~ "Original token count:"
      assert start_out =~ "Output:"
      assert start_out =~ "ready"

      [_, sid] = Regex.run(~r/Process running with session ID (\S+)/, start_out)

      assert {:ok, write_out} =
               Tool.execute(
                 %{"session_id" => sid, "chars" => "abc\n", "yield_time_ms" => 1_500},
                 ctx
               )

      assert write_out =~ "got:abc"
      assert write_out =~ "Process exited with code 0"

      assert {:ok, kill_out} = Tool.execute(%{"action" => "kill", "session_id" => sid}, ctx)
      assert kill_out =~ "Process killed"
    end

    test "read polls a running session and kill stops it", %{dir: dir, ctx: ctx} do
      assert {:ok, start_out} =
               Tool.execute(
                 %{"command" => "sleep 30", "workdir" => dir, "yield_time_ms" => 100},
                 ctx
               )

      [_, sid] = Regex.run(~r/Process running with session ID (\S+)/, start_out)

      assert {:ok, poll_out} =
               Tool.execute(
                 %{"action" => "read", "session_id" => sid, "yield_time_ms" => 100},
                 ctx
               )

      assert poll_out =~ "Process running with session ID #{sid}"
      assert poll_out =~ "Output:"

      assert {:ok, kill_out} = Tool.execute(%{"action" => "kill", "session_id" => sid}, ctx)
      assert kill_out =~ "Process killed"

      assert {:error, "Unknown session_id: " <> _} =
               Tool.execute(%{"action" => "read", "session_id" => sid}, ctx)
    end

    test "unknown session errors cleanly", %{ctx: ctx} do
      assert {:error, "Unknown session_id: exec-missing"} =
               Tool.execute(%{"action" => "read", "session_id" => "exec-missing"}, ctx)
    end

    test "rejects missing workdir", %{ctx: ctx} do
      assert {:error, "workdir does not exist:" <> _} =
               Tool.execute(
                 %{"command" => "echo hi", "workdir" => "/no/such/dir/osa"},
                 ctx
               )
    end

    test "resolve_yield_ms defaults and clamps" do
      assert Tool.resolve_yield_ms("start", nil) == 10_000
      assert Tool.resolve_yield_ms("start", 1) == 250
      assert Tool.resolve_yield_ms("start", 99_999) == 30_000
      assert Tool.resolve_yield_ms("read", nil) == 5_000
      assert Tool.resolve_yield_ms("read", 999_999) == 300_000
      assert Tool.resolve_yield_ms("write", nil) == 250
      assert Tool.resolve_yield_ms("write", 50) == 250
    end

    test "format_result renders running, exited and killed states" do
      running = %{
        session_id: "exec-1",
        chunk_id: 2,
        output: "hi",
        original_token_count: 1,
        wall_time_seconds: 0.12345,
        exit_code: nil,
        running: true,
        killed: false
      }

      text = Tool.format_result(running)
      assert text =~ "Chunk ID: 2"
      assert text =~ "Wall time: 0.1235 seconds"
      assert text =~ "Process running with session ID exec-1"
      assert text =~ "Original token count: 1"
      assert text =~ "Output:\nhi"

      exited = Map.merge(running, %{exit_code: 0, running: false})
      assert Tool.format_result(exited) =~ "Process exited with code 0"

      killed = Map.merge(running, %{killed: true})
      assert Tool.format_result(killed) =~ "Process killed (session ID exec-1)"
    end
  end
end
