defmodule OptimalSystemAgent.Telemetry.ComputerUseTrace do
  @moduledoc """
  Append-only JSONL trace log for computer-use turns, ported from Optimal
  Sky's `skyTrace.ts`.

  Events are written to `~/.osa/logs/computer-use-trace.jsonl` as
  `{ts, iso, v, src, ev, data}` lines. Privacy rules:

    * spoken text, prompts, transcripts and messages are never written — only
      their length (`<key>_len`);
    * credentials/tokens/passwords are replaced with `[REDACTED]`;
    * every other string is clipped to #{280} characters.

  Writes rotate at 4 MB to `.prev`. `log/4` is fire-and-forget; `append/4` is
  synchronous for callers that want the write confirmed (and for tests).

  Latency helpers aggregate the five computer-use stages — AX scan, OCR,
  vision, action→verify, and model TTFT — into histograms.
  """

  @version 1
  @max_string_chars 280
  @rotate_bytes 4 * 1024 * 1024

  @text_keys MapSet.new(~w(
    text prompt utterance spoken transcript message input query system_prompt
    spoken_text completion response output content answer
  ))

  @secret_key_fragments ~w(api_key apikey authorization password passwd secret token cookie credential)

  @stages ~w(ax ocr vision action_verify ttft)

  @stage_aliases %{
    "ax" => "ax",
    "ax_scan" => "ax",
    "axscan" => "ax",
    "ocr" => "ocr",
    "ocr_scan" => "ocr",
    "vision" => "vision",
    "vision_locate" => "vision",
    "vision_ms" => "vision",
    "action_verify" => "action_verify",
    "action->verify" => "action_verify",
    "action_verify_ms" => "action_verify",
    "verify" => "action_verify",
    "ttft" => "ttft",
    "ttft_ms" => "ttft"
  }

  @latency_buckets [1, 5, 10, 25, 50, 100, 250, 500, 1000, 5000]

  # ── Configuration ─────────────────────────────────────────────────────

  @doc "Default trace path (`~/.osa/logs/computer-use-trace.jsonl`, or config override)."
  @spec default_path() :: String.t()
  def default_path do
    Application.get_env(:optimal_system_agent, :computer_use_trace_path) ||
      Path.join([System.user_home!(), ".osa", "logs", "computer-use-trace.jsonl"])
  end

  @doc "Rotate threshold in bytes (4 MB)."
  def rotate_bytes, do: @rotate_bytes

  @doc "Maximum retained characters per string value."
  def max_string_chars, do: @max_string_chars

  def stages, do: @stages

  # ── Writing ───────────────────────────────────────────────────────────

  @doc """
  Fire-and-forget event append. Never raises, never blocks the caller.

  Options: `:path`, `:max_bytes`, `:now` (epoch ms).
  """
  @spec log(String.t() | atom(), String.t() | atom(), map(), keyword()) :: :ok
  def log(src, ev, data \\ %{}, opts \\ []) do
    spawn(fn ->
      try do
        append(src, ev, data, opts)
      rescue
        _ -> :ok
      catch
        _, _ -> :ok
      end
    end)

    :ok
  end

  @doc "Synchronously append one sanitized event; returns the envelope written."
  @spec append(String.t() | atom(), String.t() | atom(), map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def append(src, ev, data \\ %{}, opts \\ []) do
    path = Keyword.get(opts, :path) || default_path()
    max_bytes = Keyword.get(opts, :max_bytes, @rotate_bytes)
    event = build_event(src, ev, data, opts)

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- maybe_rotate(path, max_bytes),
         {:ok, line} <- encode_line(event) do
      case File.write(path, line, [:append]) do
        :ok ->
          _ = File.chmod(path, 0o600)
          {:ok, event}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc "Build the sanitized event map without writing it."
  @spec build_event(String.t() | atom(), String.t() | atom(), map(), keyword()) :: map()
  def build_event(src, ev, data, opts \\ []) do
    ts = Keyword.get(opts, :now, System.system_time(:millisecond))

    iso =
      DateTime.from_unix!(ts, :millisecond)
      |> DateTime.to_iso8601()

    %{
      "ts" => ts,
      "iso" => iso,
      "v" => @version,
      "src" => to_string(src),
      "ev" => to_string(ev),
      "data" => sanitize(data)
    }
  end

  defp encode_line(event) do
    {:ok, Jason.encode!(event) <> "\n"}
  rescue
    e -> {:error, {:encode_failed, Exception.message(e)}}
  end

  defp maybe_rotate(path, max_bytes) do
    case File.stat(path) do
      {:ok, %{size: size}} when is_integer(max_bytes) and max_bytes > 0 and size >= max_bytes ->
        prev = path <> ".prev"
        _ = File.rm(prev)

        case File.rename(path, prev) do
          :ok -> :ok
          {:error, _} -> :ok
        end

      _ ->
        :ok
    end
  end

  # ── Sanitization ──────────────────────────────────────────────────────

  @doc "Sanitize event data: drop prompts/spoken text (keep lengths), redact secrets, clip strings."
  @spec sanitize(term()) :: term()
  def sanitize(value) when is_binary(value), do: clip(value)

  def sanitize(value) when is_map(value) do
    Enum.reduce(value, %{}, fn {k, v}, acc ->
      key = to_string(k)
      lower = String.downcase(key)

      cond do
        text_key?(lower) ->
          Map.put(acc, key <> "_len", text_length(v))

        secret_key?(lower) ->
          Map.put(acc, key, if(v in [nil, ""], do: v, else: "[REDACTED]"))

        true ->
          Map.put(acc, key, sanitize(v))
      end
    end)
  end

  def sanitize(value) when is_list(value), do: Enum.map(value, &sanitize/1)

  def sanitize(value) when is_atom(value) and value not in [nil, true, false],
    do: to_string(value)

  def sanitize(value), do: value

  defp text_key?(key) do
    MapSet.member?(@text_keys, key) or String.ends_with?(key, "_prompt") or
      String.ends_with?(key, "_text") or String.ends_with?(key, "_utterance")
  end

  defp secret_key?(key) do
    Enum.any?(@secret_key_fragments, &String.contains?(key, &1))
  end

  defp text_length(value) when is_binary(value), do: String.length(value)
  defp text_length(value) when is_list(value), do: length(value)
  defp text_length(value) when is_map(value), do: map_size(value)
  defp text_length(_), do: 0

  defp clip(value) when is_binary(value) do
    if String.length(value) > @max_string_chars do
      String.slice(value, 0, @max_string_chars - 1) <> "…"
    else
      value
    end
  end

  # ── Latency histograms ────────────────────────────────────────────────

  @doc """
  Record a stage latency event (`ax`, `ocr`, `vision`, `action_verify`, `ttft`).

  Fire-and-forget like `log/4`; `record_latency_sync/4` confirms the write.
  """
  @spec record_latency(String.t() | atom(), number(), map(), keyword()) :: :ok
  def record_latency(stage, ms, data \\ %{}, opts \\ []) when is_number(ms) do
    log("cu", "latency", latency_payload(stage, ms, data), opts)
  end

  @doc "Synchronous variant of `record_latency/4`."
  @spec record_latency_sync(String.t() | atom(), number(), map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def record_latency_sync(stage, ms, data \\ %{}, opts \\ []) when is_number(ms) do
    append("cu", "latency", latency_payload(stage, ms, data), opts)
  end

  defp latency_payload(stage, ms, data) when is_map(data) do
    data
    |> sanitize()
    |> Map.put("stage", normalize_stage(stage) || to_string(stage))
    |> Map.put("ms", ms)
  end

  @doc "Normalize a stage name/alias (`ax_scan` -> `ax`, `verify` -> `action_verify`)."
  @spec normalize_stage(String.t() | atom() | nil) :: String.t() | nil
  def normalize_stage(nil), do: nil

  def normalize_stage(stage) do
    key = stage |> to_string() |> String.downcase()
    Map.get(@stage_aliases, key)
  end

  @doc """
  Aggregate latency events into per-stage histograms.

  Reads events as returned by `read_events/1` or raw maps with `"ev"`,
  `"data"` keys; returns `%{"ax" => stats, "ocr" => stats, ...}` for all five
  stages (count 0 when absent).
  """
  @spec summarize_latencies([map()]) :: %{String.t() => map()}
  def summarize_latencies(events) when is_list(events) do
    grouped = latency_values_by_stage(events)

    Map.new(@stages, fn stage ->
      values = Map.get(grouped, stage, [])
      {stage, histogram(values)}
    end)
  end

  @doc "Extract `%{stage => [ms, ...]}` from trace events."
  @spec latency_values_by_stage([map()]) :: %{String.t() => [number()]}
  def latency_values_by_stage(events) when is_list(events) do
    Enum.reduce(events, %{}, fn event, acc ->
      with %{} = data <- Map.get(event, "data") || Map.get(event, :data),
           stage when is_binary(stage) <-
             normalize_stage(
               Map.get(data, "stage") || Map.get(data, :stage) || event_stage(event)
             ),
           ms when is_number(ms) <-
             Map.get(data, "ms") || Map.get(data, "duration_ms") || Map.get(data, "latency_ms") ||
               Map.get(data, :ms) do
        Map.update(acc, stage, [ms * 1.0], &[ms * 1.0 | &1])
      else
        _ -> acc
      end
    end)
    |> Map.new(fn {stage, values} -> {stage, Enum.reverse(values)} end)
  end

  defp event_stage(event) do
    ev = Map.get(event, "ev") || Map.get(event, :ev)
    if ev == "latency", do: nil, else: ev
  end

  @doc """
  Build a histogram for a list of millisecond values.

  Returns `%{count, min, max, mean, p50, p90, p95, p99, buckets}` where buckets
  are `"<=1"`, `"<=5"`, ..., `">5000"` (custom `:buckets` list accepted).
  """
  @spec histogram([number()], keyword()) :: map()
  def histogram(values, opts \\ []) when is_list(values) do
    nums = values |> Enum.filter(&is_number/1) |> Enum.map(&(&1 * 1.0)) |> Enum.sort()
    buckets = Keyword.get(opts, :buckets, @latency_buckets)
    count = length(nums)

    if count == 0 do
      %{
        count: 0,
        min: nil,
        max: nil,
        mean: nil,
        p50: nil,
        p90: nil,
        p95: nil,
        p99: nil,
        buckets: empty_buckets(buckets)
      }
    else
      %{
        count: count,
        min: hd(nums),
        max: List.last(nums),
        mean: Float.round(Enum.sum(nums) / count, 3),
        p50: percentile(nums, 50),
        p90: percentile(nums, 90),
        p95: percentile(nums, 95),
        p99: percentile(nums, 99),
        buckets: bucket_counts(nums, buckets)
      }
    end
  end

  defp percentile(sorted, p) do
    idx = max(ceil(p / 100 * length(sorted)) - 1, 0)
    Enum.at(sorted, min(idx, length(sorted) - 1))
  end

  defp empty_buckets(buckets) do
    Map.new(bucket_labels(buckets), &{&1, 0})
  end

  defp bucket_counts(nums, buckets) do
    labels = bucket_labels(buckets)
    initial = Map.new(labels, &{&1, 0})

    Enum.reduce(nums, initial, fn value, acc ->
      label = bucket_label(value, buckets)
      Map.update!(acc, label, &(&1 + 1))
    end)
  end

  defp bucket_labels(buckets) do
    Enum.map(buckets, &"<=#{&1}") ++ [">#{List.last(buckets)}"]
  end

  defp bucket_label(value, buckets) do
    case Enum.find(buckets, &(value <= &1)) do
      nil -> ">#{List.last(buckets)}"
      edge -> "<=#{edge}"
    end
  end

  @doc "Read trace events from `path` (missing file -> `[]`, bad lines skipped)."
  @spec read_events(String.t()) :: [map()]
  def read_events(path \\ default_path()) do
    case File.read(path) do
      {:ok, body} ->
        body
        |> String.split("\n", trim: true)
        |> Enum.flat_map(fn line ->
          case Jason.decode(line) do
            {:ok, %{} = event} -> [event]
            _ -> []
          end
        end)

      {:error, _} ->
        []
    end
  end
end
