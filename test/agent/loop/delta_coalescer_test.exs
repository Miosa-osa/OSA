defmodule OptimalSystemAgent.Agent.Loop.DeltaCoalescerTest do
  @moduledoc """
  SP-11: per-delta streaming broadcasts are coalesced on a short timer while
  the internal accumulator stays exact.
  """
  use ExUnit.Case, async: false

  alias OptimalSystemAgent.Agent.Loop.DeltaCoalescer

  setup do
    prev = Application.get_env(:optimal_system_agent, :stream_delta_coalesce_ms)

    on_exit(fn ->
      case prev do
        nil -> Application.delete_env(:optimal_system_agent, :stream_delta_coalesce_ms)
        v -> Application.put_env(:optimal_system_agent, :stream_delta_coalesce_ms, v)
      end
    end)

    :ok
  end

  test "adjacent text deltas within the window arrive as one event" do
    session_id = "coalesce-#{System.unique_integer([:positive])}"
    Phoenix.PubSub.subscribe(OptimalSystemAgent.PubSub, "osa:session:#{session_id}")

    pid = DeltaCoalescer.start(session_id, "msg-1", interval_ms: 40)

    Enum.each(["hello", ", ", "world", "!"], fn chunk ->
      DeltaCoalescer.push(pid, :text, chunk)
    end)

    assert_receive {:osa_event, %{type: :streaming_token, text: text, message_id: "msg-1"}}, 500
    assert text == "hello, world!"
    refute_receive {:osa_event, %{type: :streaming_token}}, 60

    DeltaCoalescer.stop(pid)
  end

  test "flush/1 delivers synchronously without waiting for the timer" do
    session_id = "coalesce-flush-#{System.unique_integer([:positive])}"
    Phoenix.PubSub.subscribe(OptimalSystemAgent.PubSub, "osa:session:#{session_id}")

    pid = DeltaCoalescer.start(session_id, "msg-2", interval_ms: 60_000)
    DeltaCoalescer.push(pid, :text, "abc")
    DeltaCoalescer.push(pid, :text, "def")

    assert :ok = DeltaCoalescer.flush(pid)
    assert_receive {:osa_event, %{type: :streaming_token, text: "abcdef"}}, 100

    DeltaCoalescer.stop(pid)
  end

  test "text and thinking preserve arrival order across a channel switch" do
    session_id = "coalesce-order-#{System.unique_integer([:positive])}"
    Phoenix.PubSub.subscribe(OptimalSystemAgent.PubSub, "osa:session:#{session_id}")

    pid = DeltaCoalescer.start(session_id, "msg-3", interval_ms: 60_000)
    DeltaCoalescer.push(pid, :text, "a")
    DeltaCoalescer.push(pid, :thinking, "think")
    DeltaCoalescer.push(pid, :text, "b")
    DeltaCoalescer.flush(pid)

    assert_receive {:osa_event, %{type: :streaming_token, text: "a"}}, 100
    assert_receive {:osa_event, %{type: :thinking_delta, text: "think"}}, 100
    assert_receive {:osa_event, %{type: :streaming_token, text: "b"}}, 100

    DeltaCoalescer.stop(pid)
  end

  test "interval 0 disables coalescing and start/3 returns nil" do
    assert DeltaCoalescer = DeltaCoalescer
    assert DeltaCoalescer.start("s", "m", interval_ms: 0) == nil
    assert :ok = DeltaCoalescer.push(nil, :text, "x")
    assert :ok = DeltaCoalescer.flush(nil)
    assert :ok = DeltaCoalescer.stop(nil)
  end

  test "default interval is in the 10-16ms range" do
    Application.delete_env(:optimal_system_agent, :stream_delta_coalesce_ms)
    assert DeltaCoalescer.interval_ms() in 10..16
  end
end
