defmodule OptimalSystemAgent.Agent.Loop.CompactionPrecomputeTest do
  @moduledoc """
  SP-8: background precomputed compaction + post-compaction reload manifest.
  """
  use ExUnit.Case, async: false

  alias OptimalSystemAgent.Agent.Loop.{
    CompactionReload,
    CompactionThresholds,
    ProactiveCompaction
  }

  setup do
    for table <- [:osa_compactor_state, :osa_files_read] do
      if :ets.whereis(table) == :undefined do
        :ets.new(table, [:named_table, :public, :set])
      end
    end

    sid = "precompute-#{System.unique_integer([:positive])}"
    ProactiveCompaction.clear_precompute(sid)
    ProactiveCompaction.reset_failures(sid)

    keys = [
      :compaction_precompute_ratio,
      :proactive_compaction_precompute,
      :compaction_precompute_ttl_ms
    ]

    prev = Enum.map(keys, &{&1, Application.get_env(:optimal_system_agent, &1)})

    on_exit(fn ->
      ProactiveCompaction.clear_precompute(sid)
      ProactiveCompaction.reset_failures(sid)

      Enum.each(prev, fn
        {k, nil} -> Application.delete_env(:optimal_system_agent, k)
        {k, v} -> Application.put_env(:optimal_system_agent, k, v)
      end)
    end)

    # Shipped default is off; these cases exercise the opt-in.
    Application.put_env(:optimal_system_agent, :proactive_compaction_precompute, true)

    {:ok, sid: sid}
  end

  defp state(tokens, sid \\ nil),
    do: %{last_input_tokens: tokens, messages: [], session_id: sid}

  defp filler, do: String.duplicate("lorem ipsum dolor sit amet consectetur ", 60)

  defp long_conversation(turns) do
    Enum.flat_map(1..turns, fn i ->
      [
        %{role: "user", content: "turn #{i}: #{filler()}"},
        %{role: "assistant", content: "reply #{i}: #{filler()}"}
      ]
    end)
  end

  defp wait_for_candidate(state, timeout_ms \\ 2_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait(state, deadline)
  end

  defp do_wait(state, deadline) do
    case ProactiveCompaction.take_precomputed(state) do
      {:ok, result} ->
        result

      :miss ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(10)
          do_wait(state, deadline)
        else
          flunk("background precompute did not produce a candidate in time")
        end
    end
  end

  describe "should_precompute?/2 high-water mark" do
    test "fires at 70% of compact_at and not below it" do
      cw = 200_000
      compact_at = CompactionThresholds.compact_at(cw)
      high_water = ProactiveCompaction.precompute_at(cw)

      assert high_water == trunc(compact_at * 0.70)
      refute ProactiveCompaction.should_precompute?(state(high_water - 1), cw)
      assert ProactiveCompaction.should_precompute?(state(high_water), cw)
      refute ProactiveCompaction.should_precompute?(state(compact_at), cw)
    end

    test "the ratio is configurable" do
      Application.put_env(:optimal_system_agent, :compaction_precompute_ratio, 0.5)
      cw = 200_000

      assert ProactiveCompaction.precompute_at(cw) ==
               trunc(CompactionThresholds.compact_at(cw) * 0.5)

      refute ProactiveCompaction.should_precompute?(state(80_000), cw)
      assert ProactiveCompaction.should_precompute?(state(84_000), cw)
    end

    test "is off unless configured" do
      Application.delete_env(:optimal_system_agent, :proactive_compaction_precompute)
      refute ProactiveCompaction.should_precompute?(state(130_000), 200_000)
    end

    test "can be disabled by config" do
      Application.put_env(:optimal_system_agent, :proactive_compaction_precompute, false)
      refute ProactiveCompaction.should_precompute?(state(130_000), 200_000)
    end

    test "stops trying after the failure budget is spent", %{sid: sid} do
      cw = 200_000
      assert ProactiveCompaction.should_precompute?(state(130_000, sid), cw)

      ProactiveCompaction.record_precompute_failure(sid)
      assert ProactiveCompaction.should_precompute?(state(130_000, sid), cw)

      ProactiveCompaction.record_precompute_failure(sid)
      refute ProactiveCompaction.should_precompute?(state(130_000, sid), cw)

      ProactiveCompaction.clear_precompute(sid)
      assert ProactiveCompaction.should_precompute?(state(130_000, sid), cw)
    end
  end

  describe "background precompute end to end" do
    test "candidate is built asynchronously and applied at the next threshold crossing", %{
      sid: sid
    } do
      messages = long_conversation(40)
      st = %{session_id: sid, messages: messages, last_input_tokens: 130_000}

      assert :ok =
               ProactiveCompaction.start_precompute_async(st,
                 context_window: 200_000,
                 known_tokens: 130_000
               )

      # A second call while one is in flight / a candidate exists is skipped.
      assert :skipped =
               ProactiveCompaction.start_precompute_async(st,
                 context_window: 200_000,
                 known_tokens: 130_000
               )

      result = wait_for_candidate(st)

      assert result.changed? == true
      assert length(result.messages) < length(messages)

      [first | _] = result.messages
      assert first.role == "user"
      assert first.content =~ "[Compact boundary]"
    end

    test "messages appended while precompute ran are kept verbatim on the tail", %{sid: sid} do
      messages = long_conversation(40)
      st = %{session_id: sid, messages: messages, last_input_tokens: 130_000}

      assert :ok =
               ProactiveCompaction.start_precompute_async(st,
                 context_window: 200_000,
                 known_tokens: 130_000
               )

      # Wait until the candidate is ready without consuming it: poll the
      # public predicate that flips false once a candidate exists.
      wait_until(fn -> ProactiveCompaction.precompute_ready?(sid) end)

      new_msg = %{role: "user", content: "a brand-new message appended after precompute"}
      st2 = %{st | messages: messages ++ [new_msg]}

      assert {:ok, result} = ProactiveCompaction.take_precomputed(st2)
      assert List.last(result.messages) == new_msg
      assert hd(result.messages).content =~ "[Compact boundary]"
    end

    test "a changed prefix invalidates the candidate", %{sid: sid} do
      messages = long_conversation(40)
      st = %{session_id: sid, messages: messages, last_input_tokens: 130_000}

      assert :ok =
               ProactiveCompaction.start_precompute_async(st,
                 context_window: 200_000,
                 known_tokens: 130_000
               )

      wait_until(fn -> ProactiveCompaction.precompute_ready?(sid) end)

      mutated = [%{role: "user", content: "EDITED HEAD"}] ++ tl(messages)
      assert ProactiveCompaction.take_precomputed(%{st | messages: mutated}) == :miss
    end

    test "an expired candidate is discarded", %{sid: sid} do
      messages = long_conversation(40)
      st = %{session_id: sid, messages: messages, last_input_tokens: 130_000}

      assert :ok =
               ProactiveCompaction.start_precompute_async(st,
                 context_window: 200_000,
                 known_tokens: 130_000
               )

      wait_until(fn -> ProactiveCompaction.precompute_ready?(sid) end)
      Application.put_env(:optimal_system_agent, :compaction_precompute_ttl_ms, 1)
      Process.sleep(5)

      assert ProactiveCompaction.take_precomputed(st) == :miss
    end

    test "take_precomputed returns :miss when nothing was precomputed", %{sid: sid} do
      st = %{session_id: sid, messages: long_conversation(4), last_input_tokens: 130_000}
      assert ProactiveCompaction.take_precomputed(st) == :miss
    end
  end

  describe "post-compaction reload manifest" do
    test "names recent files from the session ledger", %{sid: sid} do
      path = "/tmp/osa-reload-#{System.unique_integer([:positive])}.ex"
      :ets.insert(:osa_files_read, {{sid, path}, true})

      assert %{role: "system", content: content} = CompactionReload.build_manifest_message(sid)
      assert content =~ "Post-compaction reload manifest"
      assert content =~ "Recent Files"
      assert content =~ path
    end

    test "names instructions from the working directory ancestors" do
      dir = Path.join(System.tmp_dir!(), "osa-reload-proj-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      instruction = Path.join(dir, "AGENTS.md")
      File.write!(instruction, "# project rules\n")
      cwd = File.cwd!()

      try do
        File.cd!(dir)
        assert %{content: content} = CompactionReload.build_manifest_message("no-session")
        assert content =~ "Instructions"
        assert content =~ instruction
      after
        File.cd!(cwd)
        File.rm_rf(dir)
      end
    end

    test "includes open plan items and returns nil with nothing to list", %{sid: sid} do
      assert CompactionReload.build_manifest_message("empty-#{sid}") == nil

      {:ok, _task} = OptimalSystemAgent.Agent.Tasks.add_task(sid, "Wire the parser")
      assert %{content: content} = CompactionReload.build_manifest_message(sid)
      assert content =~ "Open Plan"
      assert content =~ "Wire the parser"

      OptimalSystemAgent.Agent.Tasks.clear_tasks(sid)
    end

    test "the reload manifest is injected into a folded conversation", %{sid: sid} do
      path = "/tmp/osa-reload-compact-#{System.unique_integer([:positive])}.ex"
      :ets.insert(:osa_files_read, {{sid, path}, true})

      messages = long_conversation(10)
      compacted = ProactiveCompaction.compact(messages, sid)

      assert compacted != messages

      assert Enum.any?(
               compacted,
               &(to_string(Map.get(&1, :content, "")) =~ "Post-compaction reload manifest")
             )

      assert Enum.any?(compacted, &(to_string(Map.get(&1, :content, "")) =~ path))
    end
  end

  defp wait_until(fun, timeout_ms \\ 2_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_until(fun, deadline)
  end

  defp do_wait_until(fun, deadline) do
    if fun.() do
      :ok
    else
      if System.monotonic_time(:millisecond) < deadline do
        Process.sleep(10)
        do_wait_until(fun, deadline)
      else
        flunk("condition not met in time")
      end
    end
  end
end
