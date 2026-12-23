defmodule OptimalSystemAgent.Tools.Builtins.Computer.WaitForText do
  @moduledoc """
  Poll the screen (OCR) until target text appears, then return.

  Ported from Optimal CUA's `computer.wait_for_text`. Uses the same OCR
  resolution as `Computer.ReadText`; when OCR is unavailable it returns
  immediately with `found: false` and an honest note instead of sleeping out
  the timeout.
  """

  use OptimalSystemAgent.Tools.Behaviour

  alias OptimalSystemAgent.Tools.Builtins.Computer.{Helpers, ReadText}
  alias OptimalSystemAgent.Tools.UseContext

  @max_timeout_ms 60_000
  @default_timeout_ms 10_000
  @default_poll_ms 1_000

  @impl true
  def name, do: "computer.wait_for_text"

  @impl true
  def search_hint, do: "wait until text appears on screen (OCR)"

  @impl true
  def description do
    "Poll the screen until the specified text appears (OCR). " <>
      "Returns when found or after timeout_ms. Optional region restricts the scan area."
  end

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "text" => %{
          "type" => "string",
          "description" => "Text to wait for (case-insensitive substring match)"
        },
        "timeout_ms" => %{
          "type" => "integer",
          "description" =>
            "Maximum wait in milliseconds (1–#{@max_timeout_ms}, default: #{@default_timeout_ms})",
          "minimum" => 1,
          "maximum" => @max_timeout_ms,
          "default" => @default_timeout_ms
        },
        "poll_ms" => %{
          "type" => "integer",
          "description" => "Polling interval in milliseconds (default #{@default_poll_ms})",
          "minimum" => 10,
          "maximum" => 10_000
        },
        "region" => %{
          "type" => "object",
          "description" => "Optional screen region (normalized 0-1000) to restrict OCR scan",
          "properties" => %{
            "x" => %{"type" => "number"},
            "y" => %{"type" => "number"},
            "width" => %{"type" => "number"},
            "height" => %{"type" => "number"}
          },
          "required" => ["x", "y", "width", "height"]
        }
      },
      "required" => ["text"]
    }
  end

  @impl true
  def available?, do: Helpers.enabled?()

  @impl true
  def should_defer?, do: true

  @impl true
  def concurrency_safe?(_input, _ctx), do: true

  @impl true
  def read_only?(_input, _ctx), do: true

  @impl true
  def destructive?(_input, _ctx), do: false

  @impl true
  def validate_input(%{"text" => text} = input, _ctx) do
    cond do
      not is_binary(text) or String.trim(text) == "" ->
        Helpers.invalid("Missing required parameter: text")

      not valid_timeout?(input["timeout_ms"]) ->
        Helpers.invalid("timeout_ms must be an integer between 1 and #{@max_timeout_ms}")

      not valid_poll?(input["poll_ms"]) ->
        Helpers.invalid("poll_ms must be an integer between 10 and 10000")

      not valid_region?(input["region"]) ->
        Helpers.invalid("region requires numeric x, y, width, height in 0-1000")

      true ->
        {:ok, input}
    end
  end

  def validate_input(_input, _ctx), do: Helpers.invalid("Missing required parameter: text")

  @impl true
  def execute(%{"text" => text} = args, %UseContext{} = ctx) when is_binary(text) do
    timeout_ms = args["timeout_ms"] || @default_timeout_ms
    poll_ms = args["poll_ms"] || @default_poll_ms
    region = args["region"] || %{"x" => 0, "y" => 0, "width" => 1000, "height" => 1000}
    started = System.monotonic_time(:millisecond)
    deadline = started + timeout_ms

    poll(text, region, ctx, started, deadline, poll_ms)
  end

  def execute(_args, _ctx), do: {:error, "Missing required parameter: text"}

  @impl true
  def execute(args) when is_map(args), do: execute(args, UseContext.new(%{}))
  def execute(_), do: {:error, "Missing required parameter: text"}

  defp poll(text, region, ctx, started, deadline, poll_ms) do
    elapsed = System.monotonic_time(:millisecond) - started

    case ReadText.execute(region, ctx) do
      {:ok, %{available: false} = res} ->
        {:ok,
         %{
           found: false,
           waited_ms: elapsed,
           available: false,
           note: res[:note] || "OCR is not available"
         }}

      {:ok, %{text: screen_text}} ->
        if String.contains?(String.downcase(screen_text), String.downcase(text)) do
          {:ok, %{found: true, waited_ms: elapsed}}
        else
          wait_or_timeout(text, region, ctx, started, deadline, poll_ms)
        end

      {:error, reason} ->
        if System.monotonic_time(:millisecond) >= deadline do
          {:ok, %{found: false, waited_ms: elapsed, note: "timeout (last error: #{reason})"}}
        else
          wait_or_timeout(text, region, ctx, started, deadline, poll_ms)
        end
    end
  end

  defp wait_or_timeout(text, region, ctx, started, deadline, poll_ms) do
    now = System.monotonic_time(:millisecond)

    if now >= deadline do
      {:ok, %{found: false, waited_ms: now - started, note: "timeout"}}
    else
      Process.sleep(min(poll_ms, deadline - now))
      poll(text, region, ctx, started, deadline, poll_ms)
    end
  end

  defp valid_timeout?(nil), do: true
  defp valid_timeout?(v), do: is_integer(v) and v >= 1 and v <= @max_timeout_ms

  defp valid_poll?(nil), do: true
  defp valid_poll?(v), do: is_integer(v) and v >= 10 and v <= 10_000

  defp valid_region?(nil), do: true

  defp valid_region?(%{"x" => x, "y" => y, "width" => w, "height" => h}) do
    is_number(x) and is_number(y) and is_number(w) and is_number(h) and
      x >= 0 and x <= 1000 and y >= 0 and y <= 1000 and w >= 1 and w <= 1000 and h >= 1 and
      h <= 1000
  end

  defp valid_region?(_), do: false
end
