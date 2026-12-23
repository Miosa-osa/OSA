defmodule OptimalSystemAgent.Providers.StreamIodataTest do
  @moduledoc """
  SP-11: streaming providers accumulate text as iodata and join once at
  finalize, instead of `acc.content <> text` per delta (quadratic copying).
  """
  use ExUnit.Case, async: true

  alias OptimalSystemAgent.Providers.{Anthropic, Ollama, OpenAICompat, StreamAccum}

  describe "StreamAccum" do
    test "append is O(1) and content/1 joins in order" do
      acc = StreamAccum.fields()

      acc =
        Enum.reduce(~w(one two three four), acc, fn chunk, a -> StreamAccum.append(a, chunk) end)

      assert length(acc.content_chunks) == 4
      refute Map.has_key?(acc, :content)
      assert StreamAccum.content(acc) == "onetwothreefour"
    end

    test "an accumulator with a plain :content string keeps working" do
      acc = %{content: "hello"}
      acc = StreamAccum.append(acc, " world")
      assert acc.content == "hello world"
      assert StreamAccum.content(acc) == "hello world"
    end

    test "put_content replaces accumulated content in both shapes" do
      chunks_acc = StreamAccum.put_content(StreamAccum.fields(), "fixed")
      assert StreamAccum.content(chunks_acc) == "fixed"

      legacy = StreamAccum.put_content(%{content: "old"}, "fixed")
      assert legacy.content == "fixed"
    end
  end

  describe "Anthropic" do
    test "accumulates many text deltas exactly and finalizes joined content" do
      events =
        Enum.map(1..500, fn i ->
          %{
            "type" => "content_block_delta",
            "delta" => %{"type" => "text_delta", "text" => "t#{i} "}
          }
        end) ++ [%{"type" => "message_stop"}]

      result = Anthropic.accumulate_stream_events(events)

      expected = Enum.map_join(1..500, "", fn i -> "t#{i} " end)
      assert result.content == expected
      assert result.stream_incomplete == false
    end
  end

  describe "OpenAICompat" do
    defp frame(delta) do
      "data: " <> Jason.encode!(%{"choices" => [%{"delta" => delta}]}) <> "\n"
    end

    test "accumulates content deltas and joins at finalize" do
      chunks =
        Enum.map(1..200, fn i -> frame(%{"content" => "c#{i}"}) end) ++
          ["data: [DONE]\n"]

      result = OpenAICompat.stream_from_sse_chunks(chunks)
      assert result.content == Enum.map_join(1..200, "", &"c#{&1}")
    end

    test "XML tool-call markup spanning a chunk boundary is accumulated verbatim" do
      chunks = [
        frame(%{"content" => "before <func"}),
        frame(%{"content" => "tion_call>{\"name\":\"x\"}</function_call> after"}),
        "data: [DONE]\n"
      ]

      result = OpenAICompat.stream_from_sse_chunks(chunks)
      assert result.content == "before <function_call>{\"name\":\"x\"}</function_call> after"
    end
  end

  describe "Ollama" do
    defp make_prod_acc do
      Map.merge(
        %{
          buffer: "",
          tool_calls: [],
          usage: %{},
          stop_reason: nil,
          saw_done: false,
          think: OptimalSystemAgent.Providers.ThinkStreamParser.new()
        },
        StreamAccum.fields()
      )
    end

    test "production accumulator uses iodata chunks and finalize joins them" do
      cb = fn _ -> :ok end

      acc =
        Enum.reduce(1..50, make_prod_acc(), fn i, a ->
          Ollama.process_ndjson_line(~s|{"message":{"content":"p#{i}"}}|, cb, a)
        end)

      assert length(acc.content_chunks) == 50

      test_pid = self()

      Ollama.finalize_stream(
        acc,
        fn event -> send(test_pid, {:done, event}) end
      )

      assert_received {:done, {:done, result}}
      assert result.content == Enum.map_join(1..50, "", &"p#{&1}")
    end

    test "legacy accumulator shape without :content_chunks still accumulates" do
      cb = fn _ -> :ok end
      acc = %{buffer: "", content: "", tool_calls: []}

      acc = Ollama.process_ndjson_line(~s|{"message":{"content":"foo"}}|, cb, acc)
      acc = Ollama.process_ndjson_line(~s|{"message":{"content":" bar"}}|, cb, acc)

      assert acc.content == "foo bar"
    end
  end
end
