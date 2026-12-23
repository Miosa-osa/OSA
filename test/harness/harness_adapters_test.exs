defmodule OptimalSystemAgent.Harness.AdaptersTest do
  use ExUnit.Case, async: false

  alias OptimalSystemAgent.Harness.{AdapterHost, Protocol}
  alias OptimalSystemAgent.Harness.Adapters.{Claude, Codex, OpenCode}
  alias OptimalSystemAgent.Harness.Adapters.Claude.Normalize, as: ClaudeNormalize
  alias OptimalSystemAgent.Harness.Adapters.Codex.{Normalize, Rpc}
  alias OptimalSystemAgent.Harness.Adapters.OpenCode.Normalize, as: OCNormalize
  alias OptimalSystemAgent.Harness.Adapters.OpenCode.Sse

  setup do
    dir =
      Path.join(System.tmp_dir!(), "osa-harness-adapters-#{System.unique_integer([:positive])}")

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

  # ── Claude normalization ──────────────────────────────────────────────

  describe "Claude normalize" do
    test "describe_tool maps built-in and MCP tools" do
      assert ClaudeNormalize.describe_tool("Bash", %{"command" => "ls"}) == {"Ran", "ls"}
      assert ClaudeNormalize.describe_tool("Edit", %{"file_path" => "/a"}) == {"Edited", "/a"}
      assert ClaudeNormalize.describe_tool("mcp__canvas__draw", %{}) == {"draw", "canvas"}
    end

    test "streams text blocks, tool calls, todos, plans and usage" do
      state = ClaudeNormalize.new(now: fn -> 1_000 end)

      {events, state} =
        ClaudeNormalize.handle(state, %{
          "type" => "system",
          "subtype" => "init",
          "session_id" => "s-1"
        })

      assert [%{type: :native_session, native_session_id: "s-1"}] = events

      {events, state} =
        ClaudeNormalize.handle(state, %{
          "type" => "stream_event",
          "event" => %{"type" => "message_start", "message" => %{"id" => "m1"}}
        })

      assert events == []

      {events, state} =
        ClaudeNormalize.handle(state, %{
          "type" => "stream_event",
          "event" => %{
            "type" => "content_block_start",
            "index" => 0,
            "content_block" => %{"type" => "text"}
          }
        })

      assert [%{type: :item, item: %{"kind" => "agent_message", "streaming" => true}}] = events

      {events, state} =
        ClaudeNormalize.handle(state, %{
          "type" => "stream_event",
          "event" => %{
            "type" => "content_block_delta",
            "index" => 0,
            "delta" => %{"type" => "text_delta", "text" => "Hello "}
          }
        })

      assert [%{type: :delta, item_id: "m1:0", text: "Hello "}] = events

      {events, state} =
        ClaudeNormalize.handle(state, %{
          "type" => "stream_event",
          "event" => %{"type" => "content_block_stop", "index" => 0}
        })

      assert [
               %{
                 type: :item,
                 item: %{"kind" => "agent_message", "text" => "Hello ", "streaming" => false}
               }
             ] = events

      {events, state} =
        ClaudeNormalize.handle(state, %{
          "type" => "assistant",
          "message" => %{
            "id" => "m2",
            "content" => [
              %{
                "type" => "tool_use",
                "id" => "tu1",
                "name" => "Bash",
                "input" => %{"command" => "ls -la"}
              }
            ]
          }
        })

      assert [
               %{
                 type: :item,
                 item: %{
                   "kind" => "tool_call",
                   "id" => "tu1",
                   "verb" => "Ran",
                   "status" => "running"
                 }
               }
             ] = events

      {events, state} =
        ClaudeNormalize.handle(state, %{
          "type" => "user",
          "message" => %{
            "role" => "user",
            "content" => [
              %{
                "type" => "tool_result",
                "tool_use_id" => "tu1",
                "content" => [%{"type" => "text", "text" => "a.txt"}]
              }
            ]
          }
        })

      assert [
               %{
                 type: :item,
                 item: %{"kind" => "tool_call", "status" => "done", "durationMs" => 0} = tool
               }
             ] = events

      assert [%{"type" => "terminal", "command" => "ls -la", "output" => "a.txt"}] =
               tool["content"]

      {events, state} =
        ClaudeNormalize.handle(state, %{
          "type" => "assistant",
          "message" => %{
            "id" => "m3",
            "content" => [
              %{
                "type" => "tool_use",
                "id" => "tu2",
                "name" => "TodoWrite",
                "input" => %{"todos" => [%{"content" => "Step one", "status" => "in_progress"}]}
              },
              %{
                "type" => "tool_use",
                "id" => "tu3",
                "name" => "ExitPlanMode",
                "input" => %{"plan" => "# Plan"}
              }
            ]
          }
        })

      assert [
               %{
                 type: :item,
                 item: %{
                   "kind" => "todo_list",
                   "entries" => [%{"title" => "Step one", "status" => "in-progress"}]
                 }
               },
               %{type: :item, item: %{"kind" => "plan", "markdown" => "# Plan"}}
             ] = events

      {events, _state} =
        ClaudeNormalize.handle(state, %{
          "type" => "result",
          "subtype" => "success",
          "uuid" => "r1",
          "usage" => %{"input_tokens" => 10, "cache_read_input_tokens" => 5, "output_tokens" => 2},
          "total_cost_usd" => 0.01
        })

      assert [
               %{
                 type: :item,
                 item: %{
                   "kind" => "notice",
                   "text" => "Context usage",
                   "contextReading" => reading
                 }
               }
             ] = events

      assert reading["inputTokens"] == 15
      assert reading["outputTokens"] == 2
      assert reading["costUsd"] == 0.01

      {stopped, _state} = ClaudeNormalize.stop_open_tools(state)
      assert is_list(stopped)
    end
  end

  # ── Claude adapter (fake CLI) ─────────────────────────────────────────

  describe "Claude adapter" do
    test "runs one turn against a fake stream-json CLI and reports items", %{dir: dir} do
      fake =
        script(dir, "fake_claude.sh", """
        #!/bin/sh
        printf '%s\\n' '{"type":"system","subtype":"init","session_id":"native-1"}'
        while IFS= read -r line; do
          printf '%s\\n' '{"type":"assistant","message":{"id":"msg1","content":[{"type":"text","text":"Hello from fake Claude"}]}}'
          printf '%s\\n' '{"type":"result","subtype":"success","is_error":false,"result":"ok","uuid":"r1","usage":{"input_tokens":10,"output_tokens":5},"total_cost_usd":0.001}'
        done
        """)

      {:ok, pid} =
        Claude.open(
          %{session_id: "c1", cwd: dir, command: "/bin/sh", args: [fake], settings: %{}},
          self()
        )

      on_exit(fn -> Claude.close(pid) end)

      task = Task.async(fn -> Claude.prompt(pid, %{turn_id: "t1", text: "Say hi"}) end)

      assert_receive {:harness_event, ^pid,
                      %{type: :native_session, native_session_id: "native-1"}},
                     2_000

      assert_receive {:harness_event, ^pid,
                      %{
                        type: :item,
                        item: %{"kind" => "agent_message", "text" => "Hello from fake Claude"}
                      }},
                     2_000

      assert_receive {:harness_event, ^pid,
                      %{type: :item, item: %{"kind" => "notice", "text" => "Context usage"}}},
                     2_000

      assert %{status: :completed, error: nil} = Task.await(task, 5_000)
    end

    test "passes default args including --resume and --model", %{dir: dir} do
      log = Path.join(dir, "args.log")

      exe =
        script(dir, "fake_claude_exe", """
        #!/bin/sh
        printf '%s\\n' "$@" > "$ARGS_LOG"
        printf '%s\\n' '{"type":"system","subtype":"init","session_id":"native-9"}'
        while IFS= read -r line; do
          printf '%s\\n' '{"type":"assistant","message":{"id":"m","content":[{"type":"text","text":"ok"}]}}'
          printf '%s\\n' '{"type":"result","subtype":"success","is_error":false,"result":"ok","uuid":"r"}'
        done
        """)

      {:ok, pid} =
        Claude.open(
          %{
            session_id: "c2",
            cwd: dir,
            command: exe,
            env: %{"ARGS_LOG" => log},
            resume: "native-9",
            model: "sonnet",
            settings: %{}
          },
          self()
        )

      on_exit(fn -> Claude.close(pid) end)
      task = Task.async(fn -> Claude.prompt(pid, %{turn_id: "t1", text: "hi"}) end)
      assert %{status: :completed} = Task.await(task, 5_000)

      args = File.read!(log)
      assert args =~ "--output-format\nstream-json"
      assert args =~ "--input-format\nstream-json"
      assert args =~ "--resume\nnative-9"
      assert args =~ "--model\nsonnet"
    end

    test "routes can_use_tool through the host approval flow", %{dir: dir} do
      resp_log = Path.join(dir, "resp.log")

      fake =
        script(dir, "fake_approval.sh", """
        #!/bin/sh
        printf '%s\\n' '{"type":"system","subtype":"init","session_id":"native-a"}'
        IFS= read -r line
        printf '%s\\n' '{"type":"control_request","request_id":"req-1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"ls -la"}}}'
        IFS= read -r resp
        printf '%s\\n' "$resp" > "$RESP_LOG"
        printf '%s\\n' '{"type":"assistant","message":{"id":"m","content":[{"type":"text","text":"Approved run done"}]}}'
        printf '%s\\n' '{"type":"result","subtype":"success","is_error":false,"result":"ok","uuid":"r"}'
        """)

      {:ok, pid} =
        Claude.open(
          %{
            session_id: "c3",
            cwd: dir,
            command: "/bin/sh",
            args: [fake],
            env: %{"RESP_LOG" => resp_log},
            settings: %{}
          },
          self()
        )

      on_exit(fn -> Claude.close(pid) end)
      task = Task.async(fn -> Claude.prompt(pid, %{turn_id: "t1", text: "run it"}) end)

      assert_receive {:harness_event, ^pid, %{type: :native_session}}, 2_000

      assert_receive {:harness_approval_request, ^pid, ref, request}, 2_000
      assert request.tool_name == "Bash"
      assert request.summary == "Ran ls -la"
      assert request.input_preview =~ "ls -la"

      AdapterHost.answer(pid, ref, %{"decision" => "approve"})

      assert_receive {:harness_event, ^pid,
                      %{
                        type: :item,
                        item: %{"kind" => "agent_message", "text" => "Approved run done"}
                      }},
                     2_000

      assert %{status: :completed} = Task.await(task, 5_000)

      response = Jason.decode!(String.trim(File.read!(resp_log)))
      assert response["type"] == "control_response"
      assert get_in(response, ["response", "response", "behavior"]) == "allow"

      assert get_in(response, ["response", "response", "updatedInput"]) == %{
               "command" => "ls -la"
             }
    end

    test "interrupt cancels a running turn", %{dir: dir} do
      fake =
        script(dir, "fake_interrupt.sh", """
        #!/bin/sh
        printf '%s\\n' '{"type":"system","subtype":"init","session_id":"native-i"}'
        while IFS= read -r line; do
          case "$line" in
            *interrupt*) printf '%s\\n' '{"type":"result","subtype":"success","is_error":false,"result":"ok","uuid":"r"}'; exit 0;;
            *) sleep 0.2;;
          esac
        done
        """)

      {:ok, pid} =
        Claude.open(
          %{session_id: "c4", cwd: dir, command: "/bin/sh", args: [fake], settings: %{}},
          self()
        )

      on_exit(fn -> Claude.close(pid) end)

      task = Task.async(fn -> Claude.prompt(pid, %{turn_id: "t1", text: "wait"}) end)
      Process.sleep(150)
      assert :ok = Claude.interrupt(pid)
      assert %{status: :cancelled, error: nil} = Task.await(task, 5_000)
    end
  end

  # ── Codex ─────────────────────────────────────────────────────────────

  describe "Codex rpc and normalize" do
    test "encodes and parses requests, notifications and responses" do
      line = Rpc.encode_request(1, "initialize", %{"clientInfo" => %{"name" => "osa"}})
      decoded = Jason.decode!(line)
      refute Map.has_key?(decoded, "jsonrpc")
      assert {:request, 1, "initialize", _} = Rpc.parse_line(line)

      assert {:notification, "initialized", nil} =
               Rpc.parse_line(Rpc.encode_notification("initialized"))

      assert {:response, 3, %{"ok" => true}} =
               Rpc.parse_line(Rpc.encode_response(3, %{"ok" => true}))

      assert {:response_error, 4, %{"code" => -1, "message" => "nope"}} =
               Rpc.parse_line(Rpc.encode_error(4, -1, "nope"))

      assert Rpc.parse_line("not json") == :ignore
      assert Rpc.parse_line("{}") == :ignore
    end

    test "streams agent messages, tool calls and outcomes" do
      state = Normalize.begin_turn(Normalize.new(), "turn-1")

      {events, state} =
        Normalize.notification(state, "item/started", %{
          "item" => %{"type" => "agentMessage", "id" => "i1", "text" => ""}
        })

      assert events == []

      {events, state} =
        Normalize.notification(state, "item/agentMessage/delta", %{
          "itemId" => "i1",
          "delta" => "Hello"
        })

      assert [
               %{
                 type: :item,
                 item: %{"kind" => "agent_message", "id" => "turn-1/i1", "streaming" => true}
               },
               %{type: :delta, item_id: "turn-1/i1", text: "Hello"}
             ] = events

      {events, state} =
        Normalize.notification(state, "item/completed", %{
          "item" => %{"type" => "agentMessage", "id" => "i1", "text" => "Hello world"}
        })

      assert [
               %{
                 type: :item,
                 item: %{"kind" => "agent_message", "text" => "Hello world", "streaming" => false}
               }
             ] = events

      {events, state} =
        Normalize.notification(state, "item/completed", %{
          "item" => %{
            "type" => "commandExecution",
            "id" => "c1",
            "command" => "mix test",
            "status" => "completed",
            "aggregatedOutput" => "ok",
            "exitCode" => 0,
            "durationMs" => 12
          }
        })

      assert [
               %{
                 type: :item,
                 item:
                   %{
                     "kind" => "tool_call",
                     "id" => "turn-1/c1",
                     "verb" => "Run",
                     "target" => "mix test",
                     "status" => "done",
                     "durationMs" => 12
                   } = tool
               }
             ] = events

      assert [%{"type" => "terminal", "command" => "mix test", "output" => "ok", "exitCode" => 0}] =
               tool["content"]

      {events, state} =
        Normalize.notification(state, "item/completed", %{
          "item" => %{
            "type" => "fileChange",
            "id" => "f1",
            "status" => "completed",
            "changes" => [
              %{"path" => "lib/a.ex", "kind" => %{"type" => "update"}, "diff" => "+1"}
            ]
          }
        })

      assert [
               %{
                 type: :item,
                 item: %{"kind" => "tool_call", "verb" => "Edit", "target" => "lib/a.ex"}
               }
             ] = events

      assert %{summary: "Edit lib/a.ex"} =
               Normalize.approval_request(
                 "item/fileChange/requestApproval",
                 %{"itemId" => "f1"},
                 state
               )

      {events, _state} =
        Normalize.notification(state, "thread/tokenUsage/updated", %{
          "tokenUsage" => %{
            "last" => %{"inputTokens" => 100, "outputTokens" => 20},
            "modelContextWindow" => 200_000
          }
        })

      assert [
               %{
                 type: :item,
                 item: %{
                   "kind" => "notice",
                   "contextReading" => %{"inputTokens" => 100, "windowTokens" => 200_000}
                 }
               }
             ] = events

      assert Normalize.outcome(%{"status" => "completed"}) == %{status: :completed, error: nil}
      assert Normalize.outcome(%{"status" => "interrupted"}) == %{status: :cancelled, error: nil}

      assert %{status: :failed, error: "boom"} =
               Normalize.outcome(%{
                 "status" => "failed",
                 "error" => %{"message" => "boom", "additionalDetails" => nil}
               })
    end
  end

  describe "Codex adapter" do
    test "runs initialize -> thread/start -> turn/start against a fake app-server", %{dir: dir} do
      fake =
        script(dir, "fake_codex.sh", """
        #!/bin/sh
        n=0
        while IFS= read -r line; do
          n=$((n+1))
          case $n in
            1) printf '%s\\n' '{"id":1,"result":{"userAgent":"fake-codex","codexHome":"/tmp","platformFamily":"unix","platformOs":"macos"}}' ;;
            2) ;;
            3) printf '%s\\n' '{"id":2,"result":{"thread":{"id":"thread-1"},"model":"gpt-5","reasoningEffort":null}}' ;;
            4) printf '%s\\n' '{"id":3,"result":{"turn":{"id":"codex-turn-1"}}}'
               printf '%s\\n' '{"method":"turn/started","params":{"threadId":"thread-1","turn":{"id":"codex-turn-1","status":"inProgress","error":null,"startedAt":null,"completedAt":null}}}'
               printf '%s\\n' '{"method":"item/started","params":{"threadId":"thread-1","turnId":"codex-turn-1","item":{"type":"agentMessage","id":"item-1","text":"Hello from fake Codex"}}}'
               printf '%s\\n' '{"method":"item/completed","params":{"threadId":"thread-1","turnId":"codex-turn-1","item":{"type":"agentMessage","id":"item-1","text":"Hello from fake Codex"}}}'
               printf '%s\\n' '{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"codex-turn-1","status":"completed","error":null,"startedAt":null,"completedAt":null}}}'
               ;;
          esac
        done
        """)

      {:ok, pid} =
        Codex.open(
          %{session_id: "cx1", cwd: dir, command: "/bin/sh", args: [fake], settings: %{}},
          self()
        )

      on_exit(fn -> Codex.close(pid) end)

      task = Task.async(fn -> Codex.prompt(pid, %{turn_id: "t1", text: "Say hi"}) end)

      assert_receive {:harness_event, ^pid,
                      %{type: :native_session, native_session_id: "thread-1"}},
                     2_000

      assert_receive {:harness_event, ^pid,
                      %{
                        type: :item,
                        item: %{"kind" => "agent_message", "text" => "Hello from fake Codex"}
                      }},
                     2_000

      assert %{status: :completed, error: nil} = Task.await(task, 5_000)
    end

    test "handles command approval server requests", %{dir: dir} do
      resp_log = Path.join(dir, "codex_resp.log")

      fake =
        script(dir, "fake_codex_approval.sh", """
        #!/bin/sh
        n=0
        while IFS= read -r line; do
          n=$((n+1))
          case $n in
            1) printf '%s\\n' '{"id":1,"result":{"userAgent":"fake-codex","codexHome":"/tmp","platformFamily":"unix","platformOs":"macos"}}' ;;
            2) ;;
            3) printf '%s\\n' '{"id":2,"result":{"thread":{"id":"thread-2"},"model":"gpt-5","reasoningEffort":null}}' ;;
            4) printf '%s\\n' '{"id":3,"result":{"turn":{"id":"codex-turn-2"}}}'
               printf '%s\\n' '{"id":99,"method":"item/commandExecution/requestApproval","params":{"threadId":"thread-2","turnId":"codex-turn-2","itemId":"cmd1","command":"rm -rf build","cwd":"/tmp"}}'
               ;;
            5) printf '%s\\n' "$line" > "$RESP_LOG"
               printf '%s\\n' '{"method":"item/completed","params":{"threadId":"thread-2","turnId":"codex-turn-2","item":{"type":"agentMessage","id":"i1","text":"done"}}}'
               printf '%s\\n' '{"method":"turn/completed","params":{"threadId":"thread-2","turn":{"id":"codex-turn-2","status":"completed","error":null,"startedAt":null,"completedAt":null}}}'
               ;;
          esac
        done
        """)

      {:ok, pid} =
        codex_open(
          Codex,
          %{
            session_id: "cx2",
            cwd: dir,
            command: "/bin/sh",
            args: [fake],
            env: %{"RESP_LOG" => resp_log},
            settings: %{}
          },
          self()
        )

      on_exit(fn -> Codex.close(pid) end)

      task = Task.async(fn -> Codex.prompt(pid, %{turn_id: "t1", text: "clean"}) end)

      assert_receive {:harness_approval_request, ^pid, ref, request}, 2_000
      assert request.tool_name == "commandExecution"
      assert request.summary == "Run rm -rf build"
      assert request.input_preview =~ "rm -rf build"

      AdapterHost.answer(pid, ref, %{"decision" => "approve"})
      assert %{status: :completed} = Task.await(task, 5_000)

      response = Jason.decode!(String.trim(File.read!(resp_log)))
      assert response["id"] == 99
      assert response["result"] == %{"decision" => "accept"}
    end
  end

  defp codex_open(mod, opts, host), do: mod.open(opts, host)

  # ── OpenCode ──────────────────────────────────────────────────────────

  defmodule FakeClient do
    @behaviour OptimalSystemAgent.Harness.Adapters.OpenCode.Client

    def start(opts) do
      table = opts[:table]
      :ets.insert(table, {:script, opts[:script] || %{}})
      {:ok, %{table: table}}
    end

    def subscribe(%{table: table}, pid) do
      :ets.insert(table, {:subscriber, pid})
      :ok
    end

    def request(%{table: table}, method, path, body) do
      seq = :ets.update_counter(table, :seq, {2, 1}, {:seq, 0})
      :ets.insert(table, {{:req, seq}, {method, path, body}})
      script = lookup(table, :script) || %{}

      cond do
        method == "POST" and path == "/session" ->
          {:ok, %{"id" => Map.get(script, :session_id, "oc-session-1")}}

        method == "GET" and String.starts_with?(path, "/session/") ->
          if Map.get(script, :resume_ok, true),
            do: {:ok, %{"id" => String.replace_prefix(path, "/session/", "")}},
            else: {:error, "not found"}

        method == "POST" and String.ends_with?(path, "/prompt_async") ->
          events = Map.get(script, :events, [])

          spawn(fn ->
            Process.sleep(10)
            sub = lookup(table, :subscriber)
            Enum.each(events, fn ev -> send(sub, {:opencode_event, ev}) end)
          end)

          {:ok, %{}}

        method == "POST" and String.contains?(path, "/permission/") ->
          events = Map.get(script, :after_permission_events, [])

          if events != [] do
            spawn(fn ->
              Process.sleep(10)
              sub = lookup(table, :subscriber)
              Enum.each(events, fn ev -> send(sub, {:opencode_event, ev}) end)
            end)
          end

          {:ok, %{}}

        method == "POST" and String.ends_with?(path, "/abort") ->
          events = Map.get(script, :abort_events, [])

          if events != [] do
            spawn(fn ->
              Process.sleep(10)
              sub = lookup(table, :subscriber)
              Enum.each(events, fn ev -> send(sub, {:opencode_event, ev}) end)
            end)
          end

          {:ok, %{}}

        true ->
          {:ok, %{}}
      end
    end

    def close(_), do: :ok
    def session_exists?(_, _), do: true

    defp lookup(table, key) do
      case :ets.lookup(table, key) do
        [{^key, v}] -> v
        _ -> nil
      end
    end
  end

  describe "OpenCode sse and normalize" do
    test "SSE parser joins multi-line data and handles split chunks" do
      event1 =
        Jason.encode!(%{
          "type" => "message.updated",
          "properties" => %{"info" => %{"id" => "m1", "role" => "assistant"}}
        })

      event2 = Jason.encode!(%{"type" => "session.idle", "properties" => %{"sessionID" => "s1"}})
      chunk1 = "data: " <> event1 <> "\n\ndata: " <> String.slice(event2, 0, 10)
      chunk2 = String.slice(event2, 10..-1//1) <> "\n\n"

      {events1, buffer} = Sse.push("", chunk1)
      assert [%{"type" => "message.updated"}] = events1
      {events2, _} = Sse.push(buffer, chunk2)
      assert [%{"type" => "session.idle", "properties" => %{"sessionID" => "s1"}}] = events2

      assert length(Sse.parse_all("data: not-json\n\ndata: " <> event2 <> "\n\n")) == 1
    end

    test "normalizes text, reasoning, tool calls, todos and usage" do
      state = OCNormalize.begin_turn(OCNormalize.new(), "turn-1")

      {events, state} =
        OCNormalize.event(state, %{
          "type" => "message.updated",
          "properties" => %{"info" => %{"id" => "m1", "role" => "assistant"}}
        })

      assert events == []

      part = %{
        "id" => "p1",
        "messageID" => "m1",
        "sessionID" => "s1",
        "type" => "text",
        "text" => "Hello"
      }

      {events, state} =
        OCNormalize.event(state, %{
          "type" => "message.part.updated",
          "properties" => %{"part" => part}
        })

      assert [
               %{
                 type: :item,
                 item: %{
                   "kind" => "agent_message",
                   "id" => "p1",
                   "text" => "Hello",
                   "streaming" => true
                 }
               }
             ] = events

      {events, state} =
        OCNormalize.event(state, %{
          "type" => "message.part.updated",
          "properties" => %{
            "part" => part |> Map.put("text", "Hello!") |> Map.put("time", %{"end" => 5}),
            "delta" => "!"
          }
        })

      assert [
               %{
                 type: :item,
                 item: %{
                   "kind" => "agent_message",
                   "id" => "p1",
                   "text" => "Hello!",
                   "streaming" => false
                 }
               }
             ] = events

      {events, _state} =
        OCNormalize.event(state, %{
          "type" => "message.part.updated",
          "properties" => %{
            "part" => %{
              "id" => "t1",
              "messageID" => "m1",
              "sessionID" => "s1",
              "type" => "tool",
              "tool" => "bash",
              "state" => %{
                "status" => "completed",
                "input" => %{"command" => "ls"},
                "output" => "a.txt",
                "metadata" => %{"exit" => 0},
                "time" => %{"start" => 1, "end" => 4}
              }
            }
          }
        })

      assert [
               %{
                 type: :item,
                 item:
                   %{
                     "kind" => "tool_call",
                     "id" => "t1",
                     "verb" => "Run",
                     "target" => "ls",
                     "status" => "done",
                     "durationMs" => 3
                   } = tool
               }
             ] = events

      assert [%{"type" => "terminal", "command" => "ls", "output" => "a.txt", "exitCode" => 0}] =
               tool["content"]

      {events, _state} =
        OCNormalize.event(state, %{
          "type" => "todo.updated",
          "properties" => %{
            "todos" => [%{"id" => "1", "content" => "Do it", "status" => "in_progress"}]
          }
        })

      assert [
               %{
                 type: :item,
                 item: %{
                   "kind" => "todo_list",
                   "entries" => [%{"id" => "1", "title" => "Do it", "status" => "in-progress"}]
                 }
               }
             ] = events

      request = %{"id" => "perm1", "permission" => "bash", "patterns" => ["rm -rf build"]}

      assert %{tool_name: "bash", summary: "Run rm -rf build"} =
               OCNormalize.approval_request(request)
    end
  end

  describe "OpenCode adapter" do
    defp oc_table(script) do
      table = :ets.new(:fake_opencode, [:public, :set])
      :ets.insert(table, {:seq, 0})

      on_exit(fn ->
        try do
          :ets.delete(table)
        rescue
          _ -> :ok
        end
      end)

      {table, script}
    end

    defp requests(table) do
      :ets.tab2list(table)
      |> Enum.filter(fn {k, _} -> match?({:req, _}, k) end)
      |> Enum.sort_by(fn {{:req, seq}, _} -> seq end)
      |> Enum.map(fn {_, req} -> req end)
    end

    test "runs a turn, emits normalized items, and sends prompt_async", %{dir: dir} do
      events = [
        %{
          "type" => "message.updated",
          "properties" => %{
            "info" => %{"id" => "m1", "role" => "assistant", "sessionID" => "oc-session-1"}
          }
        },
        %{
          "type" => "message.part.updated",
          "properties" => %{
            "part" => %{
              "id" => "p1",
              "messageID" => "m1",
              "sessionID" => "oc-session-1",
              "type" => "text",
              "text" => "Hello from fake OpenCode"
            }
          }
        },
        %{"type" => "session.idle", "properties" => %{"sessionID" => "oc-session-1"}}
      ]

      {table, script} = oc_table(%{session_id: "oc-session-1", events: events})

      {:ok, pid} =
        OpenCode.open(
          %{
            session_id: "c1",
            cwd: dir,
            client: FakeClient,
            client_options: %{table: table, script: script},
            settings: %{}
          },
          self()
        )

      on_exit(fn -> OpenCode.close(pid) end)

      assert_receive {:harness_event, ^pid,
                      %{type: :native_session, native_session_id: "oc-session-1"}},
                     2_000

      task = Task.async(fn -> OpenCode.prompt(pid, %{turn_id: "t1", text: "Say hi"}) end)

      assert_receive {:harness_event, ^pid,
                      %{
                        type: :item,
                        item: %{"kind" => "agent_message", "text" => "Hello from fake OpenCode"}
                      }},
                     2_000

      assert %{status: :completed, error: nil} = Task.await(task, 5_000)

      reqs = requests(table)
      assert {"POST", "/session", _} = hd(reqs)

      assert Enum.any?(reqs, fn
               {"POST", "/session/oc-session-1/prompt_async",
                %{"parts" => [%{"type" => "text", "text" => "Say hi"}], "agent" => "build"}} ->
                 true

               _ ->
                 false
             end)
    end

    test "resumes an existing OpenCode session when GET /session/:id succeeds", %{dir: dir} do
      {table, script} =
        oc_table(%{
          session_id: "new-id",
          resume_ok: true,
          events: [%{"type" => "session.idle", "properties" => %{"sessionID" => "oc-existing"}}]
        })

      {:ok, pid} =
        OpenCode.open(
          %{
            session_id: "c2",
            cwd: dir,
            resume: "oc-existing",
            client: FakeClient,
            client_options: %{table: table, script: script},
            settings: %{}
          },
          self()
        )

      on_exit(fn -> OpenCode.close(pid) end)

      assert_receive {:harness_event, ^pid,
                      %{type: :native_session, native_session_id: "oc-existing"}},
                     2_000

      refute Enum.any?(requests(table), fn {m, p, _} -> m == "POST" and p == "/session" end)
    end

    test "routes permission.asked through the host and replies once", %{dir: dir} do
      events = [
        %{
          "type" => "permission.asked",
          "properties" => %{
            "id" => "perm1",
            "sessionID" => "oc-session-1",
            "permission" => "bash",
            "patterns" => ["rm -rf build"]
          }
        }
      ]

      after_events = [
        %{
          "type" => "message.part.updated",
          "properties" => %{
            "part" => %{
              "id" => "p1",
              "messageID" => "m1",
              "sessionID" => "oc-session-1",
              "type" => "text",
              "text" => "Approved and done",
              "time" => %{"end" => 1}
            }
          }
        },
        %{"type" => "session.idle", "properties" => %{"sessionID" => "oc-session-1"}}
      ]

      {table, script} =
        oc_table(%{
          session_id: "oc-session-1",
          events: events,
          after_permission_events: after_events
        })

      {:ok, pid} =
        OpenCode.open(
          %{
            session_id: "c3",
            cwd: dir,
            client: FakeClient,
            client_options: %{table: table, script: script},
            settings: %{}
          },
          self()
        )

      on_exit(fn -> OpenCode.close(pid) end)
      assert_receive {:harness_event, ^pid, %{type: :native_session}}, 2_000

      task = Task.async(fn -> OpenCode.prompt(pid, %{turn_id: "t1", text: "clean"}) end)

      assert_receive {:harness_approval_request, ^pid, ref, request}, 2_000
      assert request.tool_name == "bash"
      assert request.summary == "Run rm -rf build"
      AdapterHost.answer(pid, ref, %{"decision" => "approve"})

      assert_receive {:harness_event, ^pid,
                      %{
                        type: :item,
                        item: %{"kind" => "agent_message", "text" => "Approved and done"}
                      }},
                     2_000

      assert %{status: :completed} = Task.await(task, 5_000)

      assert Enum.any?(requests(table), fn
               {"POST", "/permission/perm1/reply", %{"reply" => "once"}} -> true
               _ -> false
             end)
    end

    test "interrupt cancels a running turn", %{dir: dir} do
      abort_events = [
        %{
          "type" => "session.error",
          "properties" => %{
            "sessionID" => "oc-session-1",
            "error" => %{"name" => "MessageAbortedError"}
          }
        },
        %{"type" => "session.idle", "properties" => %{"sessionID" => "oc-session-1"}}
      ]

      {table, script} =
        oc_table(%{session_id: "oc-session-1", events: [], abort_events: abort_events})

      {:ok, pid} =
        OpenCode.open(
          %{
            session_id: "c4",
            cwd: dir,
            client: FakeClient,
            client_options: %{table: table, script: script},
            settings: %{}
          },
          self()
        )

      on_exit(fn -> OpenCode.close(pid) end)
      assert_receive {:harness_event, ^pid, %{type: :native_session}}, 2_000

      task = Task.async(fn -> OpenCode.prompt(pid, %{turn_id: "t1", text: "wait"}) end)
      Process.sleep(100)
      assert :ok = OpenCode.interrupt(pid)
      assert %{status: :cancelled, error: nil} = Task.await(task, 5_000)

      assert Enum.any?(requests(table), fn {m, p, _} ->
               m == "POST" and p == "/session/oc-session-1/abort"
             end)
    end
  end

  test "Protocol adapter_event_to_journal converts events" do
    assert {:ok, %{"type" => "item", "turnId" => "t"}} =
             Protocol.adapter_event_to_journal(
               %{type: :item, item: %{"kind" => "agent_message"}},
               "t"
             )

    assert {:ok, %{"type" => "delta"}} =
             Protocol.adapter_event_to_journal(%{type: :delta, item_id: "a", text: "x"}, "t")

    assert {:native_session, nil} =
             Protocol.adapter_event_to_journal(%{type: :native_session}, "t")
  end
end
