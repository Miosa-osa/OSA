defmodule OptimalSystemAgent.Providers.StreamAccum do
  @moduledoc """
  Iodata accumulation for streamed assistant text (SP-11).

  Every streaming provider used to accumulate its answer with
  `%{acc | content: acc.content <> text}` on every delta. Binary
  concatenation copies the whole accumulated string each time, so a 32k-token
  answer arriving in ~4k deltas costs O(n^2) bytes of copying per stream.

  Instead the accumulator keeps a reverse list of chunks (`:content_chunks`)
  and joins it once at finalize with `IO.iodata_to_binary/1`. The public
  `content/1` helper returns the exact same binary for both shapes, so an
  accumulator built by an older caller/test with a plain `:content` string
  keeps working unchanged.
  """

  @doc "The accumulator fields that enable iodata accumulation."
  @spec fields() :: map()
  def fields, do: %{content_chunks: []}

  @doc "Append one delta. O(1) when the accumulator carries `:content_chunks`."
  @spec append(map(), String.t()) :: map()
  def append(acc, text) when is_map(acc) and is_binary(text) do
    case Map.get(acc, :content_chunks) do
      chunks when is_list(chunks) ->
        %{acc | content_chunks: [text | chunks]}

      _ ->
        %{acc | content: (Map.get(acc, :content) || "") <> text}
    end
  end

  @doc "Materialize the accumulated content as one binary."
  @spec content(map()) :: String.t()
  def content(acc) when is_map(acc) do
    case Map.get(acc, :content_chunks) do
      chunks when is_list(chunks) ->
        chunks |> Enum.reverse() |> IO.iodata_to_binary()

      _ ->
        Map.get(acc, :content) || ""
    end
  end

  def content(_), do: ""

  @doc "Replace the accumulated content with `binary` (used by stream fixups)."
  @spec put_content(map(), String.t()) :: map()
  def put_content(acc, binary) when is_map(acc) and is_binary(binary) do
    case Map.get(acc, :content_chunks) do
      chunks when is_list(chunks) ->
        %{acc | content_chunks: [binary]}

      _ ->
        %{acc | content: binary}
    end
  end
end
