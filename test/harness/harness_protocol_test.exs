defmodule OptimalSystemAgent.Harness.ProtocolTest do
  use ExUnit.Case, async: true

  alias OptimalSystemAgent.Harness.{Journal, Protocol, Redact, Resume}
  alias OptimalSystemAgent.Harness.Protocol.{Cursor, Session, Turn}

  describe "protocol structs" do
    test "cursor and turn round-trip through JSON maps" do
      cursor = Cursor.new(2, 7)
      assert Cursor.to_map(cursor) == %{"epoch" => 2, "seq" => 7}
      assert Cursor.from_map(%{"epoch" => 2, "seq" => 7}) == cursor
      assert Cursor.from_map("bad") == nil

      turn = %Turn{turn_id: "t1", status: "completed", started_at: 10, ended_at: 20, error: nil}
      map = Turn.to_map(turn)

      assert map == %{
               "turnId" => "t1",
               "status" => "completed",
               "startedAt" => 10,
               "endedAt" => 20,
               "error" => nil
             }

      assert Turn.from_map(map).status == "completed"
    end

    test "session maps to the runner wire shape and back" do
      session = %Session{
        session_id: "chat-1",
        harness: "claude",
        model: "sonnet",
        workspace_path: "/repo",
        worktree_path: "/repo-wt",
        branch: "feat",
        settings: %{"autonomy" => "low"},
        status: "idle",
        cursor: Cursor.new(1, 3),
        native_session_id: "native-1",
        created_at: 1,
        updated_at: 2
      }

      map = Session.to_map(session)
      assert map["sessionId"] == "chat-1"
      assert map["harness"] == "claude"
      assert map["cursor"] == %{"epoch" => 1, "seq" => 3}
      assert map["nativeSessionId"] == "native-1"
      assert map["branch"] == "feat"

      assert %Session{session_id: "chat-1", native_session_id: "native-1"} = Session.from_map(map)
    end

    test "envelopes validate and item constructors produce AgentItem-like maps" do
      env =
        Protocol.envelope(
          "chat",
          Cursor.new(1, 1),
          Protocol.turn_event(%Turn{turn_id: "t", status: "running", started_at: 1}),
          100
        )

      assert Protocol.valid_envelope?(env)
      refute Protocol.valid_envelope?(%{env | "v" => 2})

      assert Protocol.user_message("u1", "hi", 5)["kind"] == "user_message"
      assert Protocol.agent_message("a1", "yo", true)["streaming"] == true
      assert Protocol.tool_call("t1", "Ran", "ls", "done")["content"] == []

      assert Protocol.approval_request(
               "ap1",
               "t1",
               Protocol.approval("ap1", "t1", "Bash", "Run ls", "ls")
             )["approval"]["status"] == "pending"

      assert Protocol.notice("n1", "Context usage", %{"inputTokens" => 1})["contextReading"][
               "inputTokens"
             ] == 1

      assert Protocol.tool_content_diff("a", "old", "new")["type"] == "diff"
      assert Protocol.tool_content_terminal("ls", "out", 0, false)["exitCode"] == 0
    end
  end

  describe "redaction" do
    test "scrubs provider keys, tokens, private keys, JWTs and URL credentials" do
      samples = [
        {"sk-ant-abcdefghijklmnop1234", "sk-ant-"},
        {"sk-proj-abcdefghijklmnopqrstuvwx", "sk-proj-"},
        {"ghp_abcdefghijklmnopqrstuvwxyz0123456789", "ghp_"},
        {"github_pat_abcdefghijklmnopqrstuvwxyz", "github_pat_"},
        {"AKIAIOSFODNN7EXAMPLE", "AKIA"},
        {"AIzaSyA12345678901234567890123456789012", "AIza"},
        {"npm_abcdefghijklmnopqrstuvwx", "npm_"},
        {"Bearer abcdefghijklmnopqrstuvwxyz", "Bearer abcdefghijklmnop"},
        {"https://user:hunter2@example.com/db", "hunter2"},
        {"eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.abcdefghijk", "eyJhbGci"},
        {"-----BEGIN RSA PRIVATE KEY-----\nMIIEow\n-----END RSA PRIVATE KEY-----", "MIIEow"}
      ]

      for {input, secret} <- samples do
        redacted = Redact.redact_text(input)
        refute String.contains?(redacted, secret), "leaked #{secret} from #{input}"
        assert String.contains?(redacted, "[REDACTED]")
      end

      assert Redact.redact_text("nothing secret here") == "nothing secret here"
    end

    test "redact walks nested maps and lists without touching keys" do
      value = %{
        "api_key" => "sk-proj-abcdefghijklmnopqrstuvwx",
        "list" => [%{"note" => "Bearer abcdefghijklmnopqrstuvwxyz"}]
      }

      redacted = Redact.redact(value)
      assert Map.has_key?(redacted, "api_key")
      refute inspect(redacted) =~ "abcdefghijklmnopqrstuvwx"
      assert inspect(redacted) =~ "[REDACTED]"
    end
  end

  describe "journal" do
    setup do
      dir = Path.join(System.tmp_dir!(), "osa-journal-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      %{journal_file: Path.join(dir, "sessions/chat-1.jsonl")}
    end

    test "appends redacted envelopes and reads from a cursor", %{journal_file: file} do
      {:ok, journal} = Journal.open(file, "chat-1", 1)
      assert Journal.cursor(journal) == Cursor.new(1, 0)

      {env1, journal} =
        Journal.append(
          journal,
          %{"type" => "reset", "reason" => "Bearer abcdefghijklmnopqrstuvwxyz"},
          100
        )

      {env2, journal} = Journal.append(journal, %{"type" => "reset", "reason" => "second"}, 200)

      assert env1["cursor"] == %{"epoch" => 1, "seq" => 1}
      assert env2["cursor"] == %{"epoch" => 1, "seq" => 2}
      refute env1["event"]["reason"] =~ "abcdefghijklmnop"
      assert env1["event"]["reason"] =~ "[REDACTED]"
      assert env1["v"] == 1

      assert [e1, e2] = Journal.read(journal)
      assert e1["cursor"]["seq"] == 1 and e2["cursor"]["seq"] == 2

      assert [only2] = Journal.read(journal, Cursor.new(1, 1))
      assert only2["cursor"]["seq"] == 2

      # A cursor from another epoch reads from the start.
      assert length(Journal.read(journal, Cursor.new(2, 5))) == 2

      # Re-opening resumes at the last cursor and drops a torn final line.
      File.write!(file, Jason.encode!(env1) <> "\n" <> "{\"torn\":")
      {:ok, reopened} = Journal.open(file, "chat-1", 1)
      assert Journal.cursor(reopened) == Cursor.new(1, 1)
      assert [^env1] = Journal.read(reopened)
    end

    test "a new file starts at the requested epoch", %{journal_file: file} do
      {:ok, journal} = Journal.open(file_path(file), "chat-2", 3)
      assert journal.epoch == 3
      assert journal.seq == 0
    end
  end

  defp file_path(file), do: String.replace(file, "chat-1", "chat-2")

  describe "resume rules" do
    @now 1_800_000_000_000

    defp facts(overrides \\ %{}) do
      Map.merge(
        %{
          native_session_id: "native-1",
          saved_cwd: "/tmp/work",
          cwd: "/tmp/work",
          session_file_exists: true,
          last_active_at: @now - 1_000,
          now: @now,
          last_turn_status: "completed",
          interrupted_by_runner: false,
          saved_account: "default",
          account: "default"
        },
        overrides
      )
    end

    test "resumes only when all five rules hold" do
      assert %{resume: true, reason: nil} = Resume.decide(facts())
      assert %{resume: true} = Resume.decide(facts(%{last_turn_status: nil}))

      assert %{resume: true} =
               Resume.decide(facts(%{last_turn_status: "running", interrupted_by_runner: true}))

      assert %{resume: false, reason: reason} = Resume.decide(facts(%{cwd: "/tmp/other"}))
      assert reason =~ "folder changed"

      assert %{resume: false, reason: reason2} = Resume.decide(facts(%{account: "other"}))
      assert reason2 =~ "account"

      assert %{resume: false, reason: reason3} =
               Resume.decide(facts(%{session_file_exists: false}))

      assert reason3 =~ "not on this computer"

      assert %{resume: false, reason: reason4} =
               Resume.decide(facts(%{last_active_at: @now - Resume.resume_max_age_ms() - 1}))

      assert reason4 =~ "30 days"

      assert %{resume: false, reason: reason5} =
               Resume.decide(facts(%{last_turn_status: "running"}))

      assert reason5 =~ "did not finish"
    end

    test "seeded_prompt carries the transcript and the new message" do
      transcript = [
        %{"kind" => "user_message", "text" => "fix the bug"},
        %{"kind" => "agent_message", "text" => "working on it"},
        %{"kind" => "tool_call", "verb" => "Ran", "target" => "mix test", "status" => "done"}
      ]

      prompt = Resume.seeded_prompt(transcript, "continue")
      assert prompt =~ "continues an earlier conversation"
      assert prompt =~ "User: fix the bug"
      assert prompt =~ "Assistant: working on it"
      assert prompt =~ "(Tool: Ran mix test, done)"
      assert prompt =~ "The new message:\n\ncontinue"

      assert Resume.seeded_prompt([], "hello") == "hello"
    end
  end
end
