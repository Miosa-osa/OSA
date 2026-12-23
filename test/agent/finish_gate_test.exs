defmodule OptimalSystemAgent.Agent.FinishGateTest do
  use ExUnit.Case, async: false

  alias OptimalSystemAgent.Agent.FinishGate
  alias OptimalSystemAgent.Agent.Loop.VerificationEvidence

  defp task(id, status, extra \\ %{}) do
    Map.merge(%{id: id, title: "Task #{id}", status: status, blocked_by: []}, extra)
  end

  describe "checklist check" do
    test "all completed items + evidence verifies" do
      tasks = [task("t1", :completed), task("t2", :completed)]

      assert {:verified, report} =
               FinishGate.verify("s1",
                 tasks: tasks,
                 evidence: [%{tool: "file_write", success: true}]
               )

      assert report.verified
      assert report.reasons == []

      checklist = Enum.find(report.checks, &(&1.name == :checklist))
      assert checklist.status == :pass
      assert checklist.detail =~ "2 item(s) complete"
    end

    test "pending or in-progress items block verification" do
      tasks = [task("t1", :completed), task("t2", :in_progress), task("t3", :pending)]

      assert {:unverified, reasons, report} =
               FinishGate.verify("s2", tasks: tasks, evidence: [%{success: true}])

      assert Enum.any?(reasons, &(&1 =~ "t2"))
      assert Enum.any?(reasons, &(&1 =~ "t3"))
      refute report.verified
    end

    test "failed items carry their reason" do
      tasks = [task("t1", :failed, %{reason: "assertion failed"})]

      assert {:unverified, reasons, _} =
               FinishGate.verify("s3", tasks: tasks, evidence: [%{success: true}])

      assert Enum.any?(reasons, &(&1 =~ "failed" and &1 =~ "assertion failed"))
    end

    test "blocked status and unfinished blocked_by dependencies block verification" do
      tasks = [
        task("t1", :completed),
        task("t2", :pending, %{blocked_by: ["t1", "t3"]}),
        task("t3", :pending)
      ]

      assert {:unverified, reasons, _} =
               FinishGate.verify("s4", tasks: tasks, evidence: [%{success: true}])

      assert Enum.any?(reasons, &(&1 =~ "t2" and &1 =~ "blocked by unfinished"))
      assert Enum.any?(reasons, &(&1 =~ "t3"))

      tasks_blocked = [task("t9", :blocked)]

      assert {:unverified, reasons, _} =
               FinishGate.verify("s5", tasks: tasks_blocked, evidence: [%{success: true}])

      assert Enum.any?(reasons, &(&1 =~ "blocked"))
    end

    test "string-keyed tasks and statuses are normalized" do
      tasks = [
        %{"id" => "a", "title" => "Write file", "status" => "completed"},
        %{"id" => "b", "title" => "Run tests", "status" => "done"}
      ]

      assert {:verified, _} =
               FinishGate.verify("s6", tasks: tasks, evidence: [%{success: true}])
    end

    test "no checklist is a skip, not a failure" do
      assert {:verified, report} =
               FinishGate.verify("s7", tasks: [], evidence: [%{success: true}])

      checklist = Enum.find(report.checks, &(&1.name == :checklist))
      assert checklist.status == :skip
    end
  end

  describe "evidence check" do
    test "a checklist with no tool results is unverified" do
      assert {:unverified, reasons, _} =
               FinishGate.verify("s8", tasks: [task("t1", :completed)], evidence: [])

      assert Enum.any?(reasons, &(&1 =~ "no tool results"))
    end

    test "all failed tool results are unverified" do
      evidence = [%{success: false}, %{tool: "shell_execute", result: "Error: boom"}]

      assert {:unverified, reasons, _} =
               FinishGate.verify("s9", tasks: [], evidence: evidence)

      assert Enum.any?(reasons, &(&1 =~ "no successful tool result"))
    end

    test "recognizes raw tool result strings and result maps" do
      ok = ["Done.", %{result: "ok"}]
      bad = ["Error: failed", "Blocked: nope", %{result: "Error: nope"}]

      assert {:verified, _} = FinishGate.verify("s10", tasks: [], evidence: ok)
      assert {:unverified, _, _} = FinishGate.verify("s11", tasks: [], evidence: bad)
    end

    test "no checklist and no evidence skips evidence" do
      assert {:verified, report} = FinishGate.verify("s12", tasks: [], evidence: [])
      evidence = Enum.find(report.checks, &(&1.name == :evidence))
      assert evidence.status == :skip
    end

    test "require_evidence: false turns empty evidence into a skip" do
      assert {:verified, report} =
               FinishGate.verify("s13",
                 tasks: [task("t1", :completed)],
                 evidence: [],
                 require_evidence: false
               )

      evidence = Enum.find(report.checks, &(&1.name == :evidence))
      assert evidence.status == :skip
    end

    test "reads the session VerificationEvidence ledger by default" do
      sid = "finish_gate_ledger_#{:erlang.unique_integer([:positive])}"
      VerificationEvidence.reset(sid)

      on_exit(fn -> VerificationEvidence.reset(sid) end)

      assert {:unverified, reasons, _} =
               FinishGate.verify(sid, tasks: [task("t1", :completed)])

      assert Enum.any?(reasons, &(&1 =~ "no tool results"))

      VerificationEvidence.record(sid, %{
        tool: "file_write",
        args: %{"path" => "/tmp/finish_gate.txt"},
        success: true
      })

      assert {:verified, report} = FinishGate.verify(sid, tasks: [task("t1", :completed)])
      evidence = Enum.find(report.checks, &(&1.name == :evidence))
      assert evidence.status == :pass
    end
  end

  describe "optional screenshot re-check" do
    test "callback pass verifies; callback failure unverifies" do
      base = [tasks: [task("t1", :completed)], evidence: [%{success: true}]]

      assert {:verified, report} =
               FinishGate.verify(
                 "s14",
                 base ++ [screenshot_check: fn -> {:ok, :fresh_frame} end]
               )

      screenshot = Enum.find(report.checks, &(&1.name == :screenshot))
      assert screenshot.status == :pass

      assert {:unverified, reasons, _} =
               FinishGate.verify(
                 "s15",
                 base ++ [screenshot_check: fn -> {:error, "screen unchanged"} end]
               )

      assert Enum.any?(reasons, &(&1 =~ "screen unchanged"))
    end

    test "callback arity 1 receives partial report and {:skip, _} skips" do
      parent = self()

      assert {:verified, report} =
               FinishGate.verify("s16",
                 tasks: [],
                 evidence: [%{success: true}],
                 screenshot_check: fn partial ->
                   send(parent, {:partial, partial})
                   {:skip, "no UI involved"}
                 end
               )

      assert_receive {:partial, %{session_id: "s16", checks: checks}}
      assert Enum.any?(checks, &(&1.name == :checklist))

      screenshot = Enum.find(report.checks, &(&1.name == :screenshot))
      assert screenshot.status == :skip
    end

    test "callback raising is a failure, not a crash" do
      assert {:unverified, reasons, _} =
               FinishGate.verify("s17",
                 tasks: [],
                 evidence: [%{success: true}],
                 screenshot_check: fn -> raise "boom" end
               )

      assert Enum.any?(reasons, &(&1 =~ "screenshot check raised"))
    end

    test "screenshot_path checks file existence and non-empty size" do
      path =
        Path.join(System.tmp_dir!(), "finish_gate_#{:erlang.unique_integer([:positive])}.png")

      File.write!(path, <<137, 80, 78, 71>>)
      on_exit(fn -> File.rm(path) end)

      assert {:verified, _} =
               FinishGate.verify("s18",
                 tasks: [],
                 evidence: [%{success: true}],
                 screenshot_path: path
               )

      assert {:unverified, reasons, _} =
               FinishGate.verify("s19",
                 tasks: [],
                 evidence: [%{success: true}],
                 screenshot_path: path <> ".missing"
               )

      assert Enum.any?(reasons, &(&1 =~ "not readable"))

      empty =
        Path.join(
          System.tmp_dir!(),
          "finish_gate_empty_#{:erlang.unique_integer([:positive])}.png"
        )

      File.write!(empty, "")
      on_exit(fn -> File.rm(empty) end)

      assert {:unverified, reasons, _} =
               FinishGate.verify("s20",
                 tasks: [],
                 evidence: [%{success: true}],
                 screenshot_path: empty
               )

      assert Enum.any?(reasons, &(&1 =~ "empty"))
    end

    test "require_screenshot demands a successful screenshot in evidence" do
      evidence = [%{tool: "file_write", success: true}]

      assert {:unverified, reasons, _} =
               FinishGate.verify("s21",
                 tasks: [],
                 evidence: evidence,
                 require_screenshot: true
               )

      assert Enum.any?(reasons, &(&1 =~ "no successful screenshot"))

      with_shot = [
        %{tool: "computer_use", args: %{"action" => "screenshot"}, success: true}
      ]

      assert {:verified, _} =
               FinishGate.verify("s22",
                 tasks: [],
                 evidence: with_shot,
                 require_screenshot: true
               )
    end
  end

  describe "helpers" do
    test "verified?/2 returns a boolean" do
      assert FinishGate.verified?("s23",
               tasks: [task("t1", :completed)],
               evidence: [%{success: true}]
             )

      refute FinishGate.verified?("s24",
               tasks: [task("t1", :pending)],
               evidence: [%{success: true}]
             )
    end

    test "format_report renders every check status" do
      {:unverified, _reasons, report} =
        FinishGate.verify("s25",
          tasks: [task("t1", :pending)],
          evidence: [%{success: true}],
          screenshot_check: fn -> {:error, "blurry"} end
        )

      text = FinishGate.format_report(report)
      assert text =~ "UNVERIFIED"
      assert text =~ "[FAIL] checklist"
      assert text =~ "[PASS] evidence"
      assert text =~ "[FAIL] screenshot"
    end
  end
end
