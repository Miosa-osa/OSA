defmodule OptimalSystemAgent.Harness.DelegateToolTest do
  use ExUnit.Case, async: false

  alias OptimalSystemAgent.Git
  alias OptimalSystemAgent.Harness.{SessionManager, WorktreeManager}
  alias OptimalSystemAgent.Tools.Builtins.HarnessDelegate
  alias OptimalSystemAgent.Tools.Registry
  alias OptimalSystemAgent.Tools.UseContext

  setup do
    base = Path.join(System.tmp_dir!(), "osa-harness-tool-#{System.unique_integer([:positive])}")
    repo = Path.join(base, "repo")
    root = Path.join(base, "harness")
    File.mkdir_p!(repo)
    on_exit(fn -> File.rm_rf(base) end)

    {_, 0} = Git.cmd(["init"], cd: repo, stderr_to_stdout: true)
    {_, 0} = Git.cmd(["config", "user.email", "test@example.com"], cd: repo)
    {_, 0} = Git.cmd(["config", "user.name", "Test"], cd: repo)
    File.write!(Path.join(repo, "a.txt"), "hello\n")
    {_, 0} = Git.cmd(["add", "a.txt"], cd: repo)
    {_, 0} = Git.cmd(["commit", "-m", "init"], cd: repo, stderr_to_stdout: true)

    stop_default_manager()
    prev_root = Application.get_env(:optimal_system_agent, :harness_root)
    prev_opts = Application.get_env(:optimal_system_agent, :harness_adapter_options)

    Application.put_env(:optimal_system_agent, :harness_root, root)

    on_exit(fn ->
      stop_default_manager()

      if prev_root,
        do: Application.put_env(:optimal_system_agent, :harness_root, prev_root),
        else: Application.delete_env(:optimal_system_agent, :harness_root)

      if prev_opts,
        do: Application.put_env(:optimal_system_agent, :harness_adapter_options, prev_opts),
        else: Application.delete_env(:optimal_system_agent, :harness_adapter_options)
    end)

    %{base: base, repo: repo, root: root}
  end

  defp stop_default_manager do
    case Process.whereis(SessionManager) do
      nil ->
        :ok

      pid ->
        try do
          GenServer.stop(pid, :normal, 2_000)
        catch
          :exit, _ -> :ok
        end
    end
  end

  defp script(dir, name, content) do
    path = Path.join(dir, name)
    File.write!(path, content)
    File.chmod!(path, 0o755)
    path
  end

  defp configure_claude(dir, script_path, extra_env \\ %{}) do
    Application.put_env(:optimal_system_agent, :harness_adapter_options, %{
      "claude" => %{command: "/bin/sh", args: [script_path], env: extra_env}
    })

    _ = dir
    :ok
  end

  defp simple_script(dir) do
    script(dir, "fake.sh", """
    #!/bin/sh
    printf '%s\\n' '{"type":"system","subtype":"init","session_id":"native-tool"}'
    while IFS= read -r line; do
      printf '%s\\n' '{"type":"assistant","message":{"id":"m","content":[{"type":"text","text":"Hello from fake Claude"}]}}'
      printf '%s\\n' '{"type":"result","subtype":"success","is_error":false,"result":"ok","uuid":"r"}'
    done
    """)
  end

  test "delegates to claude in an isolated worktree and returns the result", %{
    base: base,
    repo: repo,
    root: root
  } do
    configure_claude(base, simple_script(base))

    assert {:ok, text} =
             HarnessDelegate.execute(%{"harness" => "claude", "task" => "Say hi", "cwd" => repo})

    assert text =~ "Harness claude completed"
    assert text =~ "worktree"
    assert text =~ "Hello from fake Claude"
    assert text =~ "tool calls: 0"

    [record] = WorktreeManager.list(root)
    assert String.starts_with?(record["branch"], "osa-harness-")
    assert File.exists?(record["path"])
    assert File.exists?(Path.join(record["path"], "a.txt"))
  end

  test "worktree: false runs in place", %{base: base, repo: repo, root: root} do
    configure_claude(base, simple_script(base))

    assert {:ok, text} =
             HarnessDelegate.execute(%{
               "harness" => "claude",
               "task" => "Say hi",
               "cwd" => repo,
               "worktree" => false
             })

    assert text =~ "in place at #{Path.expand(repo)}" or
             text =~ "in place at #{OptimalSystemAgent.Harness.Resume.normalize_path(repo)}"

    assert WorktreeManager.list(root) == []
  end

  test "auto-approve answers harness requests when the operator turns it on",
       %{base: base, repo: repo} do
    Application.put_env(:optimal_system_agent, :harness_auto_approve, true)
    on_exit(fn -> Application.delete_env(:optimal_system_agent, :harness_auto_approve) end)

    fake =
      script(base, "approve.sh", """
      #!/bin/sh
      printf '%s\\n' '{"type":"system","subtype":"init","session_id":"native-ap"}'
      while IFS= read -r line; do
        printf '%s\\n' '{"type":"control_request","request_id":"req-1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"ls"}}}'
        IFS= read -r resp
        printf '%s\\n' "$resp" >> "$RESP_LOG"
        printf '%s\\n' '{"type":"assistant","message":{"id":"m","content":[{"type":"text","text":"Auto approved"}]}}'
        printf '%s\\n' '{"type":"result","subtype":"success","is_error":false,"result":"ok","uuid":"r"}'
      done
      """)

    log = Path.join(base, "resp.log")
    configure_claude(base, fake, %{"RESP_LOG" => log})

    assert {:ok, text} =
             HarnessDelegate.execute(%{
               "harness" => "claude",
               "task" => "run it",
               "cwd" => repo,
               "worktree" => false
             })

    assert text =~ "Auto approved"
    assert File.read!(log) =~ "allow"
  end

  test "approvals are refused even when the model asks for auto-approve", %{
    base: base,
    repo: repo
  } do
    fake =
      script(base, "deny.sh", """
      #!/bin/sh
      printf '%s\\n' '{"type":"system","subtype":"init","session_id":"native-deny"}'
      while IFS= read -r line; do
        printf '%s\\n' '{"type":"control_request","request_id":"req-1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"ls"}}}'
        IFS= read -r resp
        printf '%s\\n' "$resp" >> "$RESP_LOG"
        printf '%s\\n' '{"type":"assistant","message":{"id":"m","content":[{"type":"text","text":"Headless deny handled"}]}}'
        printf '%s\\n' '{"type":"result","subtype":"success","is_error":false,"result":"ok","uuid":"r"}'
      done
      """)

    log = Path.join(base, "resp.log")
    configure_claude(base, fake, %{"RESP_LOG" => log})

    assert {:ok, text} =
             HarnessDelegate.execute(%{
               "harness" => "claude",
               "task" => "run it",
               "auto_approve" => true,
               "settings" => %{"autonomy" => "high"},
               "cwd" => repo,
               "worktree" => false
             })

    assert text =~ "Headless deny handled"
    assert File.read!(log) =~ "deny"
  end

  test "validation rejects bad inputs" do
    assert {:error, msg, _} =
             HarnessDelegate.validate_input(
               %{"harness" => "nope", "task" => "x"},
               UseContext.empty()
             )

    assert msg =~ "harness must be"

    assert {:error, msg2, _} =
             HarnessDelegate.validate_input(%{"harness" => "claude"}, UseContext.empty())

    assert msg2 =~ "task is required"

    assert {:error, msg3, _} =
             HarnessDelegate.validate_input(
               %{"harness" => "claude", "task" => "x", "timeout_s" => 0},
               UseContext.empty()
             )

    assert msg3 =~ "timeout_s"
  end

  test "is registered as a deferred builtin tool", %{base: base} do
    configure_claude(base, simple_script(base))

    assert Registry.module_for("harness_delegate") == HarnessDelegate
    assert HarnessDelegate.name() == "harness_delegate"
    assert HarnessDelegate.should_defer?() == true
    assert HarnessDelegate.always_load?() == false
    assert is_binary(HarnessDelegate.description())
    assert HarnessDelegate.parameters()["required"] == ["harness", "task"]
    assert %{"properties" => props} = HarnessDelegate.parameters()
    assert props["harness"]["enum"] == ["claude", "codex", "opencode"]
  end

  test "times out and cancels a stuck harness turn", %{base: base, repo: repo} do
    fake =
      script(base, "stuck.sh", """
      #!/bin/sh
      printf '%s\\n' '{"type":"system","subtype":"init","session_id":"native-stuck"}'
      while IFS= read -r line; do
        sleep 5
      done
      """)

    configure_claude(base, fake)

    assert {:error, msg} =
             HarnessDelegate.execute(%{
               "harness" => "claude",
               "task" => "hang",
               "cwd" => repo,
               "worktree" => false,
               "timeout_s" => 1
             })

    assert msg =~ "timed out"
  end
end
