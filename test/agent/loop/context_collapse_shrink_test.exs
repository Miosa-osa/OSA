defmodule OptimalSystemAgent.Agent.Loop.ContextCollapseShrinkTest do
  @moduledoc """
  Reactive-overflow shrink ladder (opencode SHRINK_STEPS = 0.85/0.7/0.5/0.35).
  """
  use ExUnit.Case, async: false

  alias OptimalSystemAgent.Agent.Compactor
  alias OptimalSystemAgent.Agent.Loop.ContextCollapse

  test "shrink ladder constants match opencode" do
    assert ContextCollapse.shrink_steps() == [0.85, 0.7, 0.5, 0.35]
  end

  test "shrink withholds large tool results first" do
    big = String.duplicate("tool output line\n", 2_000)

    messages = [
      %{role: "user", content: "run the build"},
      %{
        role: "assistant",
        content: "",
        tool_calls: [%{id: "t1", name: "shell_execute", arguments: %{}}]
      },
      %{role: "tool", tool_call_id: "t1", name: "shell_execute", content: big},
      %{role: "assistant", content: "done"}
    ]

    original = Compactor.estimate_tokens(messages)
    assert {:ok, shrunken} = ContextCollapse.shrink(messages, 0.5)
    assert Compactor.estimate_tokens(shrunken) <= trunc(original * 0.5)

    [_, _, tool_msg, _] = shrunken
    assert tool_msg.content =~ "[Tool result withheld"
  end

  test "shrink drops oldest turns when tool results are not enough, keeping the newest turn" do
    filler = String.duplicate("conversation words here ", 120)

    messages =
      Enum.flat_map(1..10, fn i ->
        [
          %{role: "user", content: "turn #{i}: #{filler}"},
          %{role: "assistant", content: "reply #{i}: #{filler}"}
        ]
      end)

    original = Compactor.estimate_tokens(messages)
    assert {:ok, shrunken} = ContextCollapse.shrink(messages, 0.4)
    assert Compactor.estimate_tokens(shrunken) <= trunc(original * 0.4) + 200
    assert length(shrunken) < length(messages)

    # Newest turn stays verbatim at the tail.
    assert List.last(shrunken) == List.last(messages)
    # The first original turn is gone.
    refute Enum.any?(shrunken, &(&1[:content] == hd(messages).content))
    assert Enum.any?(shrunken, &(to_string(&1[:content]) =~ "Earlier turn dropped"))
  end

  test "shrink preserves leading system messages" do
    filler = String.duplicate("word ", 200)

    messages =
      [%{role: "system", content: "system preamble"}] ++
        Enum.flat_map(1..6, fn i ->
          [
            %{role: "user", content: "u#{i} #{filler}"},
            %{role: "assistant", content: "a#{i} #{filler}"}
          ]
        end)

    assert {:ok, shrunken} = ContextCollapse.shrink(messages, 0.5)
    assert hd(shrunken) == %{role: "system", content: "system preamble"}
  end

  test "recover uses progressively smaller fractions on later attempts" do
    filler = String.duplicate("word ", 150)

    messages =
      Enum.flat_map(1..8, fn i ->
        [
          %{role: "user", content: "u#{i} #{filler}"},
          %{role: "assistant", content: "a#{i} #{filler}"}
        ]
      end)

    {:ok, first} = ContextCollapse.recover(messages, 1)
    {:ok, third} = ContextCollapse.recover(messages, 3)

    assert Compactor.estimate_tokens(third) < Compactor.estimate_tokens(first)
  end

  test "recover falls back when there is nothing to shrink" do
    messages = [%{role: "user", content: "tiny"}]
    assert {:error, :cannot_shrink} = ContextCollapse.shrink(messages, 0.5)
    assert {:error, _} = ContextCollapse.recover(messages, 1)
  end
end
