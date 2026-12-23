defmodule OptimalSystemAgent.ComputerUseBench.TraceTest do
  use ExUnit.Case, async: true

  alias OptimalSystemAgent.Telemetry.ComputerUseTrace, as: Trace

  setup do
    dir = Path.join(System.tmp_dir!(), "osa-cu-trace-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    %{path: Path.join(dir, "computer-use-trace.jsonl")}
  end

  describe "append/4 and read_events/1" do
    test "writes {ts, iso, v, src, ev, data} JSONL and reads it back", %{path: path} do
      assert {:ok, event} =
               Trace.append("cu", "ax_scan", %{"ms" => 6.5, "nodes" => 42},
                 path: path,
                 now: 1_767_000_000_000
               )

      assert event["ts"] == 1_767_000_000_000
      assert event["v"] == 1
      assert event["src"] == "cu"
      assert event["ev"] == "ax_scan"
      assert event["data"] == %{"ms" => 6.5, "nodes" => 42}
      assert String.starts_with?(event["iso"], "2025-")

      [read] = Trace.read_events(path)
      assert read["ev"] == "ax_scan"
      assert read["data"]["nodes"] == 42
    end

    test "never logs prompts or spoken text, only their lengths", %{path: path} do
      long_prompt = String.duplicate("say this out loud ", 10)

      {:ok, event} =
        Trace.append(
          "cu",
          "model",
          %{
            "prompt" => long_prompt,
            "text" => "typed text",
            "utterance" => "open arc",
            "spoken" => "hey sky",
            "message" => "hello",
            "ms" => 12
          },
          path: path
        )

      data = event["data"]
      refute Map.has_key?(data, "prompt")
      refute Map.has_key?(data, "text")
      refute Map.has_key?(data, "utterance")
      refute Map.has_key?(data, "spoken")
      refute Map.has_key?(data, "message")

      assert data["prompt_len"] == String.length(long_prompt)
      assert data["text_len"] == 10
      assert data["utterance_len"] == 8
      assert data["spoken_len"] == 7
      assert data["message_len"] == 5
      assert data["ms"] == 12

      raw = File.read!(path)
      refute raw =~ "say this out loud"
      refute raw =~ "open arc"
    end

    test "redacts secret-like keys and clips long strings to 280 chars", %{path: path} do
      long = String.duplicate("x", 400)

      {:ok, event} =
        Trace.append(
          "cu",
          "action",
          %{
            "api_key" => "sk-secret",
            "authorization" => "Bearer abc",
            "password" => "hunter2",
            "token" => "tok",
            "note" => long,
            "nested" => %{"text" => "hidden", "value" => String.duplicate("y", 300)},
            "list" => [String.duplicate("z", 300), %{"prompt" => "p"}]
          },
          path: path
        )

      data = event["data"]
      assert data["api_key"] == "[REDACTED]"
      assert data["authorization"] == "[REDACTED]"
      assert data["password"] == "[REDACTED]"
      assert data["token"] == "[REDACTED]"
      assert String.length(data["note"]) == 280
      assert String.ends_with?(data["note"], "…")
      assert data["nested"]["text_len"] == 6
      refute Map.has_key?(data["nested"], "text")
      assert String.length(data["nested"]["value"]) == 280
      assert String.length(hd(data["list"])) == 280
      assert hd(tl(data["list"]))["prompt_len"] == 1
    end

    test "rotates to .prev at the size limit", %{path: path} do
      assert Trace.rotate_bytes() == 4 * 1024 * 1024

      {:ok, _} =
        Trace.append("cu", "tick", %{"i" => 0, "pad" => String.duplicate("a", 100)},
          path: path,
          max_bytes: 1_000_000
        )

      one_event_bytes = File.stat!(path).size
      max_bytes = one_event_bytes * 3 + 10

      for i <- 1..4 do
        {:ok, _} =
          Trace.append("cu", "tick", %{"i" => i, "pad" => String.duplicate("a", 100)},
            path: path,
            max_bytes: max_bytes
          )
      end

      assert File.exists?(path)
      assert File.exists?(path <> ".prev")

      prev_events = Trace.read_events(path <> ".prev")
      current_events = Trace.read_events(path)
      assert length(prev_events) == 4
      assert length(current_events) == 1
      assert length(prev_events) + length(current_events) == 5
    end

    test "log/4 is fire-and-forget and still writes", %{path: path} do
      assert :ok = Trace.log("cu", "input_ok", %{"method" => "cgevent", "ms" => 3}, path: path)

      assert eventually(fn -> Trace.read_events(path) != [] end)
      assert [%{"ev" => "input_ok", "data" => %{"method" => "cgevent"}}] = Trace.read_events(path)
    end
  end

  describe "latency histograms" do
    test "histogram computes percentiles and buckets" do
      stats = Trace.histogram([1, 2, 3, 4, 5, 6, 7, 8, 9, 10])

      assert stats.count == 10
      assert stats.min == 1.0
      assert stats.max == 10.0
      assert stats.mean == 5.5
      assert stats.p50 == 5.0
      assert stats.p90 == 9.0
      assert stats.p95 == 10.0
      assert stats.p99 == 10.0
      assert stats.buckets["<=1"] == 1
      assert stats.buckets["<=5"] == 4
      assert stats.buckets["<=10"] == 5
      assert stats.buckets[">5000"] == 0
    end

    test "empty histogram is well-formed" do
      stats = Trace.histogram([])
      assert stats.count == 0
      assert stats.min == nil
      assert stats.p50 == nil
      assert stats.buckets["<=10"] == 0
    end

    test "summarize_latencies groups all five stages and normalizes aliases" do
      events = [
        %{"ev" => "latency", "data" => %{"stage" => "ax_scan", "ms" => 6}},
        %{"ev" => "latency", "data" => %{"stage" => "ax", "ms" => 8}},
        %{"ev" => "latency", "data" => %{"stage" => "ocr", "ms" => 12}},
        %{"ev" => "latency", "data" => %{"stage" => "vision_locate", "ms" => 200}},
        %{"ev" => "latency", "data" => %{"stage" => "action->verify", "ms" => 40}},
        %{"ev" => "latency", "data" => %{"stage" => "ttft", "ms" => 873}},
        %{"ev" => "other", "data" => %{"ms" => 5}}
      ]

      summary = Trace.summarize_latencies(events)

      assert Map.keys(summary) |> Enum.sort() ==
               ["action_verify", "ax", "ocr", "ttft", "vision"]

      assert summary["ax"].count == 2
      assert summary["ax"].min == 6.0
      assert summary["ax"].max == 8.0
      assert summary["ocr"].p50 == 12.0
      assert summary["vision"].p50 == 200.0
      assert summary["action_verify"].p50 == 40.0
      assert summary["ttft"].p50 == 873.0
    end

    test "record_latency_sync writes events that round-trip through read_events", %{path: path} do
      {:ok, _} = Trace.record_latency_sync("ax", 6.4, %{"nodes" => 150}, path: path)
      {:ok, _} = Trace.record_latency_sync("ocr", 18.2, %{}, path: path)
      {:ok, _} = Trace.record_latency_sync("vision", 210, %{}, path: path)
      {:ok, _} = Trace.record_latency_sync("action_verify", 32, %{}, path: path)
      {:ok, _} = Trace.record_latency_sync("ttft", 873, %{}, path: path)

      events = Trace.read_events(path)
      assert length(events) == 5
      summary = Trace.summarize_latencies(events)
      assert summary["ax"].count == 1
      assert summary["ax"].p50 == 6.4
      assert summary["ttft"].p50 == 873.0
    end

    test "record_latency/4 is fire-and-forget", %{path: path} do
      assert :ok = Trace.record_latency("ax", 5, %{}, path: path)
      assert eventually(fn -> length(Trace.read_events(path)) == 1 end)
    end
  end

  defp eventually(fun, attempts \\ 50)
  defp eventually(fun, 0), do: fun.()

  defp eventually(fun, attempts) do
    if fun.() do
      true
    else
      Process.sleep(10)
      eventually(fun, attempts - 1)
    end
  end
end
