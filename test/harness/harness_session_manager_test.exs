defmodule OptimalSystemAgent.Harness.SessionManagerTest do
  use ExUnit.Case, async: false

  alias OptimalSystemAgent.Harness.SessionManager

  setup do
    dir = Path.join(System.tmp_dir!(), "osa-harness-sm-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir}
  end

  defp script(dir, name, content) do
    path = Path.join(dir, name)
    File.write!(path, content)
    File.chmod!(path, 0o755)
    path
  end

  defp wait_until(fun, timeout \\ 3_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait(fun, deadline)
  end

  defp do_wait(fun, deadline) do
    if fun.() do
      true
    else
      if System.monotonic_time(:millisecond) >= deadline do
        false
      else
        Process.sleep(20)
        do_wait(fun, deadline)
      end
    end
  end

  defp simple_script(dir, name \\ "fake.sh") do
    script(dir, name, """
    #!/bin/sh
    printf '%s\\n' '{"type":"system","subtype":"init","session_id":"native-1"}'
    while IFS= read -r line; do
      printf '%s\\n' "$line" >> "$PROMPT_LOG"
      printf '%s\\n' '{"type":"assistant","message":{"id":"msg1","content":[{"type":"text","text":"Hello from fake Claude"}]}}'
      printf '%s\\n' '{"type":"result","subtype":"success","is_error":false,"result":"ok","uuid":"r1","usage":{"input_tokens":10,"output_tokens":5},"total_cost_usd":0.001}'
    done
    """)
  end

  defp approval_script(dir, name \\ "approval.sh") do
    script(dir, name, """
    #!/bin/sh
    printf '%s\\n' '{"type":"system","subtype":"init","session_id":"native-1"}'
    while IFS= read -r line; do
      printf '%s\\n' '{"type":"control_request","request_id":"req-1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"ls -la"}}}'
      IFS= read -r resp
      printf '%s\\n' "$resp" >> "$RESP_LOG"
      printf '%s\\n' '{"type":"assistant","message":{"id":"m","content":[{"type":"text","text":"Approved run done"}]}}'
      printf '%s\\n' '{"type":"result","subtype":"success","is_error":false,"result":"ok","uuid":"r"}'
    done
    """)
  end

  defp manager(dir, opts) do
    root = Path.join(dir, "harness")
    adapter_options = Keyword.get(opts, :adapter_options, %{})
    max = Keyword.get(opts, :max_concurrent, 4)

    {:ok, mgr} =
      SessionManager.start_link(root: root, max_concurrent: max, adapter_options: adapter_options)

    on_exit(fn -> if Process.alive?(mgr), do: GenServer.stop(mgr, :normal, 2_000) end)
    {mgr, root}
  end

  test "prompt runs a turn, journals events, and finishes", %{dir: dir} do
    fake = simple_script(dir)
    log = Path.join(dir, "prompt.log")

    {mgr, _root} =
      manager(dir,
        adapter_options: %{
          "claude" => %{command: "/bin/sh", args: [fake], env: %{"PROMPT_LOG" => log}}
        }
      )

    assert {:ok, session} =
             SessionManager.start_session(mgr, "chat-1",
               harness: "claude",
               cwd: dir,
               settings: %{}
             )

    assert session.session_id == "chat-1"
    assert session.harness == "claude"

    assert {:ok, turn} = SessionManager.prompt(mgr, "chat-1", "Say hi", [])
    assert turn.status == "running"

    assert wait_until(fn ->
             {:ok, st} = SessionManager.status(mgr, "chat-1")
             st["activeTurn"] == nil and st["status"] == "idle"
           end)

    {:ok, st} = SessionManager.status(mgr, "chat-1")
    assert st["nativeSessionId"] == "native-1"
    assert st["lastTurn"]["status"] == "completed"

    {:ok, events} = SessionManager.read(mgr, "chat-1", nil)
    types = Enum.map(events, & &1["event"]["type"])
    assert "session" in types
    assert "turn" in types
    assert "item" in types

    # Cursor advances monotonically.
    seqs = Enum.map(events, & &1["cursor"]["seq"])
    assert seqs == Enum.to_list(1..length(events))

    items = for %{"event" => %{"type" => "item", "item" => item}} <- events, do: item
    assert Enum.any?(items, &(&1["kind"] == "user_message" and &1["text"] == "Say hi"))

    assert Enum.any?(
             items,
             &(&1["kind"] == "agent_message" and &1["text"] == "Hello from fake Claude")
           )

    assert File.read!(log) =~ "Say hi"

    # Second turn reuses the session.
    assert {:ok, _} = SessionManager.prompt(mgr, "chat-1", "Again", [])

    assert wait_until(fn ->
             match?({:ok, %{"activeTurn" => nil}}, SessionManager.status(mgr, "chat-1"))
           end)
  end

  test "one session per chat and a concurrency cap", %{dir: dir} do
    fake = simple_script(dir)

    {mgr, _root} =
      manager(dir,
        max_concurrent: 1,
        adapter_options: %{"claude" => %{command: "/bin/sh", args: [fake]}}
      )

    assert {:ok, _} = SessionManager.start_session(mgr, "chat-1", harness: "claude", cwd: dir)

    assert {:error, reason} =
             SessionManager.start_session(mgr, "chat-1", harness: "claude", cwd: dir)

    assert reason =~ "already has a harness session"

    assert {:error, cap} =
             SessionManager.start_session(mgr, "chat-2", harness: "claude", cwd: dir)

    assert cap =~ "max concurrent"

    assert :ok = SessionManager.close_session(mgr, "chat-1")
    assert {:ok, _} = SessionManager.start_session(mgr, "chat-2", harness: "claude", cwd: dir)
  end

  test "rejects a prompt while a turn is running and while waiting for approval", %{dir: dir} do
    slow =
      script(dir, "slow.sh", """
      #!/bin/sh
      printf '%s\\n' '{"type":"system","subtype":"init","session_id":"native-s"}'
      while IFS= read -r line; do
        sleep 0.4
        printf '%s\\n' '{"type":"assistant","message":{"id":"m","content":[{"type":"text","text":"slow done"}]}}'
        printf '%s\\n' '{"type":"result","subtype":"success","is_error":false,"result":"ok","uuid":"r"}'
      done
      """)

    {mgr, _root} =
      manager(dir, adapter_options: %{"claude" => %{command: "/bin/sh", args: [slow]}})

    {:ok, _} = SessionManager.start_session(mgr, "chat-slow", harness: "claude", cwd: dir)
    {:ok, _} = SessionManager.prompt(mgr, "chat-slow", "go", [])
    assert {:error, reason} = SessionManager.prompt(mgr, "chat-slow", "again", [])
    assert reason =~ "already running"

    assert wait_until(fn ->
             match?({:ok, %{"activeTurn" => nil}}, SessionManager.status(mgr, "chat-slow"))
           end)

    approval = approval_script(dir)
    resp_log = Path.join(dir, "resp.log")

    {mgr2, _} =
      manager(Path.join(dir, "m2"),
        adapter_options: %{
          "claude" => %{command: "/bin/sh", args: [approval], env: %{"RESP_LOG" => resp_log}}
        }
      )

    {:ok, _} = SessionManager.start_session(mgr2, "chat-ap", harness: "claude", cwd: dir)
    {:ok, _} = SessionManager.prompt(mgr2, "chat-ap", "run", [])

    assert wait_until(fn ->
             {:ok, st} = SessionManager.status(mgr2, "chat-ap")
             st["pendingApprovals"] != []
           end)

    {:ok, st} = SessionManager.status(mgr2, "chat-ap")
    assert st["status"] == "waiting"

    assert {:error, reason2} = SessionManager.prompt(mgr2, "chat-ap", "next", [])
    assert reason2 =~ "waiting for an approval"

    assert :ok = SessionManager.cancel(mgr2, "chat-ap")
  end

  test "records an approval request and completes after the person approves", %{dir: dir} do
    fake = approval_script(dir)
    resp_log = Path.join(dir, "resp.log")

    {mgr, _root} =
      manager(dir,
        adapter_options: %{
          "claude" => %{command: "/bin/sh", args: [fake], env: %{"RESP_LOG" => resp_log}}
        }
      )

    {:ok, _} = SessionManager.start_session(mgr, "chat-a", harness: "claude", cwd: dir)
    {:ok, _} = SessionManager.prompt(mgr, "chat-a", "run it", [])

    assert wait_until(fn ->
             {:ok, st} = SessionManager.status(mgr, "chat-a")
             st["pendingApprovals"] != []
           end)

    {:ok, st} = SessionManager.status(mgr, "chat-a")
    assert st["status"] == "waiting"
    [approval_id] = st["pendingApprovals"]

    {:ok, events} = SessionManager.read(mgr, "chat-a", nil)

    assert Enum.any?(events, fn e ->
             match?(
               %{
                 "event" => %{
                   "type" => "item",
                   "item" => %{
                     "kind" => "approval_request",
                     "id" => ^approval_id,
                     "approval" => %{"status" => "pending", "summary" => "Ran ls -la"}
                   }
                 }
               },
               e
             )
           end)

    assert {:ok, item} = SessionManager.respond(mgr, "chat-a", approval_id, "approve", "go ahead")
    assert item["approval"]["status"] == "approved"
    assert item["approval"]["decision"]["outcome"] == "approve"

    assert wait_until(fn ->
             {:ok, st} = SessionManager.status(mgr, "chat-a")
             st["activeTurn"] == nil and st["status"] == "idle"
           end)

    assert File.read!(resp_log) =~ "control_response"
    assert File.read!(resp_log) =~ "allow"

    {:ok, events} = SessionManager.read(mgr, "chat-a", nil)

    assert Enum.any?(events, fn e ->
             match?(
               %{
                 "event" => %{
                   "type" => "item",
                   "item" => %{
                     "kind" => "approval_request",
                     "approval" => %{"status" => "approved"}
                   }
                 }
               },
               e
             )
           end)

    assert Enum.any?(events, fn e ->
             match?(
               %{
                 "event" => %{
                   "type" => "item",
                   "item" => %{"kind" => "agent_message", "text" => "Approved run done"}
                 }
               },
               e
             )
           end)
  end

  test "replays pending approvals across a restart and continues the turn", %{dir: dir} do
    marker = Path.join(dir, "asked")
    resp_log = Path.join(dir, "resp.log")

    fake =
      script(dir, "replay.sh", """
      #!/bin/sh
      printf '%s\\n' '{"type":"system","subtype":"init","session_id":"native-r"}'
      while IFS= read -r line; do
        if [ -f "#{marker}" ]; then
          printf '%s\\n' '{"type":"assistant","message":{"id":"m2","content":[{"type":"text","text":"Continued after approval"}]}}'
          printf '%s\\n' '{"type":"result","subtype":"success","is_error":false,"result":"ok","uuid":"r2"}'
        else
          touch "#{marker}"
          printf '%s\\n' '{"type":"control_request","request_id":"req-1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"ls"}}}'
          IFS= read -r resp
          printf '%s\\n' "$resp" >> "#{resp_log}"
          printf '%s\\n' '{"type":"assistant","message":{"id":"m1","content":[{"type":"text","text":"First run"}]}}'
          printf '%s\\n' '{"type":"result","subtype":"success","is_error":false,"result":"ok","uuid":"r1"}'
        fi
      done
      """)

    root = Path.join(dir, "harness")
    adapter_options = %{"claude" => %{command: "/bin/sh", args: [fake]}}

    {:ok, mgr1} = SessionManager.start_link(root: root, adapter_options: adapter_options)
    {:ok, _} = SessionManager.start_session(mgr1, "chat-r", harness: "claude", cwd: dir)
    {:ok, _} = SessionManager.prompt(mgr1, "chat-r", "run it", [])

    assert wait_until(fn ->
             {:ok, st} = SessionManager.status(mgr1, "chat-r")
             st["pendingApprovals"] != []
           end)

    {:ok, st} = SessionManager.status(mgr1, "chat-r")
    [approval_id] = st["pendingApprovals"]
    GenServer.stop(mgr1, :normal)

    # Restart: pending approval comes back from the journal.
    {:ok, mgr2} = SessionManager.start_link(root: root, adapter_options: adapter_options)
    on_exit(fn -> if Process.alive?(mgr2), do: GenServer.stop(mgr2, :normal, 2_000) end)

    {:ok, session} = SessionManager.start_session(mgr2, "chat-r", harness: "claude", cwd: dir)
    assert session.status == "waiting"
    {:ok, st2} = SessionManager.status(mgr2, "chat-r")
    assert st2["pendingApprovals"] == [approval_id]

    assert {:ok, _item} = SessionManager.respond(mgr2, "chat-r", approval_id, "approve", "ok")

    assert wait_until(fn ->
             {:ok, s} = SessionManager.status(mgr2, "chat-r")
             s["activeTurn"] == nil and s["status"] == "idle"
           end)

    {:ok, events} = SessionManager.read(mgr2, "chat-r", nil)

    assert Enum.any?(events, fn e ->
             match?(
               %{
                 "event" => %{
                   "type" => "item",
                   "item" => %{
                     "kind" => "approval_request",
                     "approval" => %{"status" => "approved"}
                   }
                 }
               },
               e
             )
           end)

    assert Enum.any?(events, fn e ->
             match?(
               %{
                 "event" => %{
                   "type" => "item",
                   "item" => %{"kind" => "agent_message", "text" => "Continued after approval"}
                 }
               },
               e
             )
           end)

    assert Enum.any?(events, fn e ->
             case e do
               %{
                 "event" => %{
                   "type" => "turn",
                   "turn" => %{"turnId" => turn_id, "status" => "completed"}
                 }
               }
               when is_binary(turn_id) ->
                 String.ends_with?(turn_id, "-resume")

               _ ->
                 false
             end
           end)
  end

  test "cancel resolves pending approvals, marks the turn cancelled, and interrupts", %{dir: dir} do
    fake = approval_script(dir)
    resp_log = Path.join(dir, "resp.log")

    {mgr, _root} =
      manager(dir,
        adapter_options: %{
          "claude" => %{command: "/bin/sh", args: [fake], env: %{"RESP_LOG" => resp_log}}
        }
      )

    {:ok, _} = SessionManager.start_session(mgr, "chat-c", harness: "claude", cwd: dir)
    {:ok, _} = SessionManager.prompt(mgr, "chat-c", "run", [])

    assert wait_until(fn ->
             {:ok, st} = SessionManager.status(mgr, "chat-c")
             st["pendingApprovals"] != []
           end)

    assert :ok = SessionManager.cancel(mgr, "chat-c")
    {:ok, st} = SessionManager.status(mgr, "chat-c")
    assert st["pendingApprovals"] == []
    assert st["status"] == "idle"
    assert st["lastTurn"]["status"] == "cancelled"

    {:ok, events} = SessionManager.read(mgr, "chat-c", nil)

    assert Enum.any?(events, fn e ->
             match?(
               %{
                 "event" => %{
                   "type" => "item",
                   "item" => %{
                     "kind" => "approval_request",
                     "approval" => %{"status" => "canceled"}
                   }
                 }
               },
               e
             )
           end)

    assert Enum.any?(events, fn e ->
             match?(%{"event" => %{"type" => "turn", "turn" => %{"status" => "cancelled"}}}, e)
           end)
  end

  test "resumes the native session with --resume, or seeds a fresh session when the file is missing",
       %{dir: dir} do
    args_log = Path.join(dir, "args.log")
    prompt_log = Path.join(dir, "prompt.log")

    exe =
      script(dir, "fake_exe", """
      #!/bin/sh
      printf '%s\\n' "$@" >> "$ARGS_LOG"
      printf '%s\\n' '{"type":"system","subtype":"init","session_id":"native-77"}'
      while IFS= read -r line; do
        printf '%s\\n' "$line" >> "$PROMPT_LOG"
        printf '%s\\n' '{"type":"assistant","message":{"id":"m","content":[{"type":"text","text":"ok"}]}}'
        printf '%s\\n' '{"type":"result","subtype":"success","is_error":false,"result":"ok","uuid":"r"}'
      done
      """)

    root = Path.join(dir, "harness")

    env = %{"ARGS_LOG" => args_log, "PROMPT_LOG" => prompt_log}

    adapter_options = fn exists? ->
      %{"claude" => %{command: exe, env: env, session_exists: fn _id, _cwd -> exists? end}}
    end

    # First manager: one turn stores native-77 in the journal.
    {:ok, mgr1} = SessionManager.start_link(root: root, adapter_options: adapter_options.(true))
    {:ok, _} = SessionManager.start_session(mgr1, "chat-resume", harness: "claude", cwd: dir)
    {:ok, _} = SessionManager.prompt(mgr1, "chat-resume", "first", [])

    assert wait_until(fn ->
             match?({:ok, %{"activeTurn" => nil}}, SessionManager.status(mgr1, "chat-resume"))
           end)

    GenServer.stop(mgr1, :normal)

    File.write!(args_log, "")
    File.write!(prompt_log, "")

    # Resume allowed: second manager passes --resume and the bare prompt.
    {:ok, mgr2} = SessionManager.start_link(root: root, adapter_options: adapter_options.(true))
    on_exit(fn -> if Process.alive?(mgr2), do: GenServer.stop(mgr2, :normal, 2_000) end)
    {:ok, _} = SessionManager.start_session(mgr2, "chat-resume", harness: "claude", cwd: dir)
    {:ok, _} = SessionManager.prompt(mgr2, "chat-resume", "second", [])

    assert wait_until(fn ->
             match?({:ok, %{"activeTurn" => nil}}, SessionManager.status(mgr2, "chat-resume"))
           end)

    assert File.read!(args_log) =~ "--resume\nnative-77"
    prompts = File.read!(prompt_log)
    assert prompts =~ "\"content\":\"second\""
    refute prompts =~ "continues an earlier conversation"

    # Fresh session when the native session file is gone: seeded prompt + notice.
    File.write!(args_log, "")
    File.write!(prompt_log, "")

    {:ok, mgr3} = SessionManager.start_link(root: root, adapter_options: adapter_options.(false))
    on_exit(fn -> if Process.alive?(mgr3), do: GenServer.stop(mgr3, :normal, 2_000) end)
    {:ok, _} = SessionManager.start_session(mgr3, "chat-fresh", harness: "claude", cwd: dir)
    {:ok, _} = SessionManager.prompt(mgr3, "chat-fresh", "first", [])

    assert wait_until(fn ->
             match?({:ok, %{"activeTurn" => nil}}, SessionManager.status(mgr3, "chat-fresh"))
           end)

    GenServer.stop(mgr3, :normal)

    {:ok, mgr4} = SessionManager.start_link(root: root, adapter_options: adapter_options.(false))
    on_exit(fn -> if Process.alive?(mgr4), do: GenServer.stop(mgr4, :normal, 2_000) end)
    {:ok, _} = SessionManager.start_session(mgr4, "chat-fresh", harness: "claude", cwd: dir)
    {:ok, _} = SessionManager.prompt(mgr4, "chat-fresh", "second", [])

    assert wait_until(fn ->
             match?({:ok, %{"activeTurn" => nil}}, SessionManager.status(mgr4, "chat-fresh"))
           end)

    refute File.read!(args_log) =~ "--resume"
    assert File.read!(prompt_log) =~ "This continues an earlier conversation"
    assert File.read!(prompt_log) =~ "second"

    {:ok, events} = SessionManager.read(mgr4, "chat-fresh", nil)

    assert Enum.any?(events, fn e ->
             case e do
               %{"event" => %{"type" => "item", "item" => %{"kind" => "notice", "text" => text}}}
               when is_binary(text) ->
                 text =~ "fresh harness session"

               _ ->
                 false
             end
           end)
  end

  test "status/read/list APIs", %{dir: dir} do
    fake = simple_script(dir)

    {mgr, _root} =
      manager(dir,
        adapter_options: %{
          "claude" => %{
            command: "/bin/sh",
            args: [fake],
            env: %{"PROMPT_LOG" => Path.join(dir, "p.log")}
          }
        }
      )

    assert {:ok, _} = SessionManager.start_session(mgr, "chat-api", harness: "claude", cwd: dir)
    assert [{_, %{"sessionId" => "chat-api"}}] = SessionManager.list(mgr)
    assert {:ok, %{"sessionId" => "chat-api"}} = SessionManager.status(mgr, "chat-api")
    assert {:ok, events} = SessionManager.read(mgr, "chat-api", nil)
    assert length(events) == 1
    assert {:ok, []} = SessionManager.read(mgr, "chat-api", %{"epoch" => 1, "seq" => 1})
    assert {:error, _} = SessionManager.status(mgr, "missing")
  end
end
