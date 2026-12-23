defmodule OptimalSystemAgent.Harness.Adapters.OpenCode.Sse do
  @moduledoc """
  Splits an SSE byte stream into OpenCode `/event` payloads, joining
  multi-line `data:` fields, ported from Midas Desktop's
  `adapters/opencode/client.ts` `SseParser`.
  """

  @doc "Create a fresh parser buffer."
  def new, do: ""

  @doc """
  Push a chunk; returns `{events, buffer}` where events are maps
  `%{"type" => ..., "properties" => map()}`.
  """
  def push(buffer, chunk) when is_binary(buffer) and is_binary(chunk) do
    data = buffer <> String.replace(chunk, "\r\n", "\n")
    split_events(data, [])
  end

  defp split_events(data, acc) do
    case :binary.match(data, "\n\n") do
      :nomatch ->
        {Enum.reverse(acc), data}

      {pos, 2} ->
        block = binary_part(data, 0, pos)
        rest = binary_part(data, pos + 2, byte_size(data) - pos - 2)

        case parse_block(block) do
          nil -> split_events(rest, acc)
          event -> split_events(rest, [event | acc])
        end
    end
  end

  defp parse_block(block) do
    payload =
      block
      |> String.split("\n")
      |> Enum.filter(&String.starts_with?(&1, "data:"))
      |> Enum.map(fn line ->
        line |> String.slice(5..-1//1) |> String.replace_prefix(" ", "")
      end)
      |> Enum.join("\n")

    if payload == "" do
      nil
    else
      case Jason.decode(payload) do
        {:ok, %{"type" => type} = event} when is_binary(type) ->
          Map.put(
            event,
            "properties",
            if(is_map(event["properties"]), do: event["properties"], else: %{})
          )

        _ ->
          nil
      end
    end
  end

  @doc "Parse a complete SSE body (for tests and fixtures)."
  def parse_all(body) when is_binary(body) do
    {events, _rest} = push("", body)
    events
  end
end
