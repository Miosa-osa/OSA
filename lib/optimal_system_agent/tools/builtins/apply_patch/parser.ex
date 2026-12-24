defmodule OptimalSystemAgent.Tools.Builtins.ApplyPatch.Parser do
  @moduledoc """
  Codex-style freeform `apply_patch` parser, fuzzy context matcher and
  streaming diff-preview event emitter.

  Grammar (Codex `apply_patch.lark`):

      *** Begin Patch
      *** Add File: path
      +line
      *** Delete File: path
      *** Update File: path
      *** Move to: new_path
      @@ optional context anchor
       context line
      -removed line
      +added line
      *** End of File
      *** End Patch

  Fuzzy context matching walks stages in decreasing strictness, exactly like
  Codex `apply-patch/src/seek_sequence.rs`:

      exact -> trim trailing whitespace -> trim both ends -> Unicode
      punctuation normalization -> Unicode + trim

  Unicode normalization maps typographic dashes/smart quotes/NBSP to ASCII.
  When a chunk only matches by ignoring indentation (`:trim`), added lines are
  re-indented relative to the file's actual indentation instead of clobbering
  it. Context lines always keep the file's original text.
  """

  @type sign :: :context | :add | :remove

  @type chunk :: %{
          anchor: String.t() | nil,
          eof: boolean(),
          lines: [{sign(), String.t()}]
        }

  @type hunk :: %{
          op: :add | :delete | :update,
          path: String.t(),
          move_to: String.t() | nil,
          lines: [String.t()] | nil,
          chunks: [chunk()]
        }

  @stages [:exact, :trim_end, :trim, :unicode, :unicode_trim]

  # ── Parsing ──────────────────────────────────────────────────────────────

  @spec parse(String.t()) :: {:ok, [hunk()]} | {:error, String.t()}
  def parse(text) when is_binary(text) do
    lines =
      text
      |> String.replace("\r\n", "\n")
      |> String.split("\n")

    case Enum.drop_while(lines, &(String.trim(&1) == "")) do
      ["*** Begin Patch" | rest] ->
        parse_hunks(rest, [])

      _ ->
        {:error, "Patch must start with *** Begin Patch"}
    end
  end

  def parse(_), do: {:error, "Patch must be a string"}

  defp parse_hunks([], _acc), do: {:error, "Patch missing *** End Patch"}

  defp parse_hunks([line | rest] = lines, acc) do
    trimmed = String.trim(line)

    cond do
      trimmed == "" ->
        parse_hunks(rest, acc)

      trimmed == "*** End Patch" ->
        {:ok, Enum.reverse(acc)}

      String.starts_with?(trimmed, "*** Environment ID:") ->
        parse_hunks(rest, acc)

      String.starts_with?(line, "*** Add File: ") ->
        path = line |> String.replace_prefix("*** Add File: ", "") |> String.trim()

        if path == "" do
          {:error, "Add File requires a path"}
        else
          parse_add(rest, path, acc)
        end

      String.starts_with?(line, "*** Delete File: ") ->
        path = line |> String.replace_prefix("*** Delete File: ", "") |> String.trim()

        if path == "" do
          {:error, "Delete File requires a path"}
        else
          hunk = %{op: :delete, path: path, move_to: nil, lines: nil, chunks: []}
          parse_hunks(rest, [hunk | acc])
        end

      String.starts_with?(line, "*** Update File: ") ->
        path = line |> String.replace_prefix("*** Update File: ", "") |> String.trim()

        if path == "" do
          {:error, "Update File requires a path"}
        else
          parse_update_header(rest, path, acc)
        end

      true ->
        _ = lines
        {:error, "Unexpected line in patch: #{String.slice(line, 0, 120)}"}
    end
  end

  defp parse_add(lines, path, acc) do
    {content, rest} = collect_add_lines(lines, [])

    cond do
      content == [] ->
        {:error, "Add File #{path} requires at least one + line"}

      true ->
        hunk = %{op: :add, path: path, move_to: nil, lines: content, chunks: []}
        parse_hunks(rest, [hunk | acc])
    end
  end

  defp collect_add_lines([], acc), do: {Enum.reverse(acc), []}

  defp collect_add_lines([line | rest] = lines, acc) do
    cond do
      String.starts_with?(line, "*** ") ->
        {Enum.reverse(acc), lines}

      String.starts_with?(line, "+") ->
        collect_add_lines(rest, [String.slice(line, 1..-1//1) | acc])

      String.trim(line) == "" ->
        # Ignore blank separator lines between hunks.
        collect_add_lines(rest, acc)

      true ->
        # Lenient: a bare line in an Add File body is treated as content.
        collect_add_lines(rest, [line | acc])
    end
  end

  defp parse_update_header([line | rest], path, acc) do
    if String.starts_with?(line, "*** Move to: ") do
      move_to = line |> String.replace_prefix("*** Move to: ", "") |> String.trim()
      parse_update_chunks(rest, path, move_to, [], acc, nil)
    else
      parse_update_chunks([line | rest], path, nil, [], acc, nil)
    end
  end

  defp parse_update_header([], path, acc) do
    parse_update_chunks([], path, nil, [], acc, nil)
  end

  defp parse_update_chunks([], _path, _move_to, _chunks, _acc, _current) do
    {:error, "Patch missing *** End Patch"}
  end

  defp parse_update_chunks([line | rest] = lines, path, move_to, chunks, acc, current) do
    cond do
      String.starts_with?(line, "*** End of File") ->
        current = ensure_chunk(current)
        current = %{current | eof: true}
        chunks = finalize_chunk(chunks, current)
        hunk = %{op: :update, path: path, move_to: move_to, lines: nil, chunks: chunks}
        parse_hunks(rest, [hunk | acc])

      String.starts_with?(line, "*** Add File: ") or
        String.starts_with?(line, "*** Delete File: ") or
        String.starts_with?(line, "*** Update File: ") or
          String.trim(line) == "*** End Patch" ->
        chunks = finalize_chunk(chunks, current)
        hunk = %{op: :update, path: path, move_to: move_to, lines: nil, chunks: chunks}
        parse_hunks(lines, [hunk | acc])

      String.starts_with?(line, "@@") ->
        chunks = finalize_chunk(chunks, current)
        anchor = line |> String.replace_prefix("@@", "") |> String.trim()
        anchor = if anchor == "", do: nil, else: anchor

        parse_update_chunks(rest, path, move_to, chunks, acc, %{
          anchor: anchor,
          eof: false,
          lines: []
        })

      String.trim(line) == "" and current == nil ->
        # Ignore blank separator lines between the header / chunks.
        parse_update_chunks(rest, path, move_to, chunks, acc, current)

      true ->
        case parse_update_line(line) do
          {:ok, entry} ->
            current = ensure_chunk(current)
            current = %{current | lines: current.lines ++ [entry]}
            parse_update_chunks(rest, path, move_to, chunks, acc, current)

          :error ->
            {:error, "Invalid update line for #{path}: #{String.slice(line, 0, 120)}"}
        end
    end
  end

  defp ensure_chunk(nil), do: %{anchor: nil, eof: false, lines: []}
  defp ensure_chunk(chunk), do: chunk

  defp finalize_chunk(chunks, nil), do: chunks

  defp finalize_chunk(chunks, %{lines: []} = _empty), do: chunks

  defp finalize_chunk(chunks, chunk), do: chunks ++ [chunk]

  defp parse_update_line(""), do: {:ok, {:context, ""}}

  defp parse_update_line(line) do
    case String.first(line) do
      " " -> {:ok, {:context, String.slice(line, 1..-1//1)}}
      "+" -> {:ok, {:add, String.slice(line, 1..-1//1)}}
      "-" -> {:ok, {:remove, String.slice(line, 1..-1//1)}}
      _ -> :error
    end
  end

  # ── Applying update chunks ───────────────────────────────────────────────

  @doc """
  Apply parsed update chunks to `content`.

  Returns `{:ok, new_content, %{added: n, removed: n}}` or `{:error, msg}`.
  """
  @spec apply_update(String.t(), [chunk()]) ::
          {:ok, String.t(), %{added: non_neg_integer(), removed: non_neg_integer()}}
          | {:error, String.t()}
  def apply_update(content, chunks) when is_binary(content) and is_list(chunks) do
    {lines, trailing_newline?} = split_lines(content)

    result =
      Enum.reduce_while(chunks, {:ok, lines, 0, 0, 0}, fn chunk,
                                                          {:ok, acc_lines, cursor, added, removed} ->
        case apply_chunk(acc_lines, cursor, chunk) do
          {:ok, new_lines, new_cursor, a, r} ->
            {:cont, {:ok, new_lines, new_cursor, added + a, removed + r}}

          {:error, reason} ->
            {:halt, {:error, reason}}
        end
      end)

    case result do
      {:ok, new_lines, _cursor, added, removed} ->
        {:ok, join_lines(new_lines, trailing_newline?), %{added: added, removed: removed}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp apply_chunk(lines, cursor, chunk) do
    old_lines =
      chunk.lines
      |> Enum.filter(fn {sign, _} -> sign in [:context, :remove] end)
      |> Enum.map(&elem(&1, 1))

    added = Enum.count(chunk.lines, fn {sign, _} -> sign == :add end)
    removed = Enum.count(chunk.lines, fn {sign, _} -> sign == :remove end)

    cond do
      old_lines == [] ->
        with {:ok, idx} <- insertion_index(lines, cursor, chunk) do
          new_lines = Enum.map(chunk.lines, fn {_sign, text} -> text end)
          {:ok, splice(lines, idx, 0, new_lines), idx + length(new_lines), added, removed}
        end

      true ->
        with {:ok, search_start} <- anchor_search_start(lines, cursor, chunk.anchor),
             {:ok, match_idx, stage} <-
               seek_sequence(lines, old_lines, search_start, chunk.eof) do
          replacement =
            build_replacement(lines, match_idx, old_lines, chunk.lines, stage)

          new_lines = splice(lines, match_idx, length(old_lines), replacement)
          {:ok, new_lines, match_idx + length(replacement), added, removed}
        else
          {:error, reason} -> {:error, reason}
          :not_found -> {:error, "Context not found for hunk near line #{cursor + 1}"}
        end
    end
  end

  defp insertion_index(lines, cursor, chunk) do
    cond do
      chunk.eof ->
        {:ok, length(lines)}

      is_binary(chunk.anchor) and chunk.anchor != "" ->
        case find_anchor(lines, chunk.anchor, cursor) do
          {:ok, idx} -> {:ok, idx + 1}
          :not_found -> {:error, "Anchor not found: #{chunk.anchor}"}
        end

      true ->
        {:ok, min(cursor, length(lines))}
    end
  end

  defp anchor_search_start(_lines, cursor, nil), do: {:ok, cursor}
  defp anchor_search_start(_lines, cursor, ""), do: {:ok, cursor}

  defp anchor_search_start(lines, cursor, anchor) do
    case find_anchor(lines, anchor, cursor) do
      {:ok, idx} -> {:ok, idx}
      :not_found -> {:error, "Anchor not found: #{anchor}"}
    end
  end

  defp find_anchor(lines, anchor, start_idx) do
    len = length(lines)

    result =
      Enum.find(start_idx..max(start_idx, len - 1)//1, fn i ->
        line = Enum.at(lines, i)
        line != nil and anchor_match?(line, anchor)
      end)

    if result, do: {:ok, result}, else: :not_found
  end

  defp anchor_match?(line, anchor) do
    l = normalize_unicode(String.trim(line))
    a = normalize_unicode(String.trim(anchor))
    l == a or String.contains?(l, a)
  end

  # ── Fuzzy seek_sequence ──────────────────────────────────────────────────

  @doc """
  Find `pattern` in `lines` starting at `start_idx`, trying stages in
  decreasing strictness. Returns `{:ok, index, stage}` or `:not_found`.
  """
  @spec seek_sequence([String.t()], [String.t()], non_neg_integer(), boolean()) ::
          {:ok, non_neg_integer(), atom()} | :not_found
  def seek_sequence(lines, pattern, start_idx, eof? \\ false) do
    plen = length(pattern)
    len = length(lines)

    cond do
      plen == 0 ->
        {:ok, min(start_idx, len), :exact}

      plen > len ->
        :not_found

      true ->
        eof_idx = len - plen

        eof_hit =
          if eof? and eof_idx >= 0 do
            Enum.find_value(@stages, fn stage ->
              if match_at?(lines, pattern, eof_idx, stage), do: {:ok, eof_idx, stage}
            end)
          end

        eof_hit ||
          Enum.find_value(@stages, fn stage ->
            find_in_stage(lines, pattern, start_idx, len - plen, stage)
          end) ||
          :not_found
    end
  end

  defp find_in_stage(lines, pattern, start_idx, max_start, stage) do
    if start_idx > max_start do
      nil
    else
      Enum.find_value(start_idx..max_start//1, fn i ->
        if match_at?(lines, pattern, i, stage), do: {:ok, i, stage}
      end)
    end
  end

  defp match_at?(lines, pattern, index, stage) do
    window = Enum.slice(lines, index, length(pattern))

    Enum.zip(window, pattern)
    |> Enum.all?(fn {line, pat} ->
      normalize_line(line, stage) == normalize_line(pat, stage)
    end)
  end

  @doc "Normalize one line for a fuzzy matching stage."
  @spec normalize_line(String.t(), atom()) :: String.t()
  def normalize_line(line, :exact), do: line
  def normalize_line(line, :trim_end), do: String.trim_trailing(line)
  def normalize_line(line, :trim), do: String.trim(line)
  def normalize_line(line, :unicode), do: normalize_unicode(line)
  def normalize_line(line, :unicode_trim), do: line |> normalize_unicode() |> String.trim()

  @doc "Normalize typographic punctuation and non-breaking spaces to ASCII."
  @spec normalize_unicode(String.t()) :: String.t()
  def normalize_unicode(text) when is_binary(text) do
    text
    |> String.replace(
      ["\u2010", "\u2011", "\u2012", "\u2013", "\u2014", "\u2015", "\u2212"],
      "-"
    )
    |> String.replace(["\u2018", "\u2019", "\u201A", "\u201B", "\u2032"], "'")
    |> String.replace(["\u201C", "\u201D", "\u201E", "\u201F", "\u2033"], "\"")
    |> String.replace(["\u00A0", "\u202F", "\u2007"], " ")
  end

  # ── Replacement construction ─────────────────────────────────────────────

  defp build_replacement(file_lines, match_idx, old_lines, chunk_lines, stage) do
    old_indent = leading_whitespace(List.first(old_lines) || "")
    file_indent = leading_whitespace(Enum.at(file_lines, match_idx) || "")

    {replacement, _old_pos} =
      Enum.reduce(chunk_lines, {[], 0}, fn
        {:context, text}, {acc, old_pos} ->
          actual = Enum.at(file_lines, match_idx + old_pos) || text
          {acc ++ [actual], old_pos + 1}

        {:remove, _text}, {acc, old_pos} ->
          {acc, old_pos + 1}

        {:add, text}, {acc, old_pos} ->
          adapted =
            if stage == :trim do
              adapt_indent(text, old_indent, file_indent)
            else
              text
            end

          {acc ++ [adapted], old_pos}
      end)

    replacement
  end

  defp adapt_indent("", _old_indent, _file_indent), do: ""

  defp adapt_indent(text, old_indent, file_indent) do
    if String.starts_with?(text, old_indent) do
      file_indent <> String.replace_prefix(text, old_indent, "")
    else
      text
    end
  end

  defp leading_whitespace(line) do
    case Regex.run(~r/^[ \t]*/, line) do
      [ws] -> ws
      _ -> ""
    end
  end

  defp splice(lines, start_idx, delete_count, replacement) do
    prefix = Enum.take(lines, start_idx)
    suffix = Enum.drop(lines, start_idx + delete_count)
    prefix ++ replacement ++ suffix
  end

  defp split_lines(""), do: {[], false}

  defp split_lines(content) do
    if String.ends_with?(content, "\n") do
      body = String.slice(content, 0, String.length(content) - 1)
      {String.split(body, "\n"), true}
    else
      {String.split(content, "\n"), false}
    end
  end

  defp join_lines(lines, true), do: Enum.join(lines, "\n") <> if(lines == [], do: "", else: "\n")
  defp join_lines(lines, false), do: Enum.join(lines, "\n")

  # ── Streaming diff preview ───────────────────────────────────────────────

  @doc """
  Create an incremental streaming preview state.

  Options:
    * `:on_event` — `fn event -> ... end` called for every emitted event
    * `:throttle_ms` — coalesce `:line` events to at most one flush per interval
      (default 500; 0 emits every line immediately)
    * `:now` — clock function (default monotonic ms)
  """
  @spec new_stream(keyword()) :: map()
  def new_stream(opts \\ []) do
    %{
      buffer: "",
      started?: false,
      ended?: false,
      current_path: nil,
      current_op: nil,
      pending_lines: [],
      last_emit: nil,
      throttle_ms: Keyword.get(opts, :throttle_ms, 500),
      now: Keyword.get(opts, :now, fn -> System.monotonic_time(:millisecond) end),
      on_event: Keyword.get(opts, :on_event),
      events: [],
      files: 0,
      added: 0,
      removed: 0,
      error: nil
    }
  end

  @doc "Feed a chunk of patch text into a streaming preview state."
  @spec push_delta(map(), String.t()) :: map()
  def push_delta(stream, delta) when is_binary(delta) do
    buffer = stream.buffer <> String.replace(delta, "\r\n", "\n")
    parts = String.split(buffer, "\n")
    {complete, [remainder]} = Enum.split(parts, -1)

    stream = %{stream | buffer: remainder}
    Enum.reduce(complete, stream, &process_stream_line(&2, &1))
  end

  @doc "Flush the streaming preview state and return it (events in `stream.events`)."
  @spec finish_stream(map()) :: map()
  def finish_stream(stream) do
    stream =
      if stream.buffer != "" do
        stream |> process_stream_line(stream.buffer) |> Map.put(:buffer, "")
      else
        stream
      end

    stream = flush_lines(stream, stream.now.())

    cond do
      stream.error != nil ->
        stream

      stream.started? and not stream.ended? ->
        emit(stream, %{event: :error, message: "Patch missing *** End Patch"})

      true ->
        stream
    end
  end

  @doc "Parse a complete patch into a list of preview events (and invoke on_event)."
  @spec stream_preview(String.t(), keyword()) :: [map()]
  def stream_preview(text, opts \\ []) when is_binary(text) do
    stream =
      opts
      |> new_stream()
      |> push_delta(text)
      |> finish_stream()

    stream.events
  end

  defp process_stream_line(stream, line) do
    trimmed = String.trim(line)

    cond do
      not stream.started? ->
        cond do
          trimmed == "" ->
            stream

          trimmed == "*** Begin Patch" ->
            stream
            |> Map.put(:started?, true)
            |> emit(%{event: :begin})

          true ->
            stream
        end

      stream.ended? ->
        stream

      String.starts_with?(line, "*** Add File: ") ->
        stream = flush_lines(stream, stream.now.())
        path = line |> String.replace_prefix("*** Add File: ", "") |> String.trim()

        stream
        |> Map.put(:current_path, path)
        |> Map.put(:current_op, "add")
        |> Map.update!(:files, &(&1 + 1))
        |> emit(%{event: :hunk_start, op: "add", path: path})

      String.starts_with?(line, "*** Delete File: ") ->
        stream = flush_lines(stream, stream.now.())
        path = line |> String.replace_prefix("*** Delete File: ", "") |> String.trim()

        stream
        |> Map.put(:current_path, path)
        |> Map.put(:current_op, "delete")
        |> Map.update!(:files, &(&1 + 1))
        |> emit(%{event: :hunk_start, op: "delete", path: path})

      String.starts_with?(line, "*** Update File: ") ->
        stream = flush_lines(stream, stream.now.())
        path = line |> String.replace_prefix("*** Update File: ", "") |> String.trim()

        stream
        |> Map.put(:current_path, path)
        |> Map.put(:current_op, "update")
        |> Map.update!(:files, &(&1 + 1))
        |> emit(%{event: :hunk_start, op: "update", path: path})

      String.starts_with?(line, "*** Move to: ") ->
        stream = flush_lines(stream, stream.now.())
        to = line |> String.replace_prefix("*** Move to: ", "") |> String.trim()
        emit(stream, %{event: :move, path: stream.current_path, to: to})

      trimmed == "*** End Patch" ->
        stream = flush_lines(stream, stream.now.())

        stream
        |> Map.put(:ended?, true)
        |> Map.put(:current_path, nil)
        |> Map.put(:current_op, nil)
        |> emit(%{
          event: :preview_end,
          files: stream.files,
          added: stream.added,
          removed: stream.removed
        })

      String.starts_with?(line, "@@") ->
        stream = flush_lines(stream, stream.now.())
        anchor = line |> String.replace_prefix("@@", "") |> String.trim()
        emit(stream, %{event: :context, path: stream.current_path, anchor: anchor})

      trimmed == "*** End of File" ->
        emit(stream, %{event: :eof, path: stream.current_path})

      stream.current_op == "add" ->
        if String.starts_with?(line, "+") do
          text = String.slice(line, 1..-1//1)

          stream
          |> Map.update!(:added, &(&1 + 1))
          |> queue_line(%{event: :line, path: stream.current_path, sign: "+", text: text})
        else
          stream
        end

      stream.current_op == "update" ->
        case parse_update_line(line) do
          {:ok, {:context, text}} ->
            queue_line(stream, %{event: :line, path: stream.current_path, sign: " ", text: text})

          {:ok, {:add, text}} ->
            stream
            |> Map.update!(:added, &(&1 + 1))
            |> queue_line(%{event: :line, path: stream.current_path, sign: "+", text: text})

          {:ok, {:remove, text}} ->
            stream
            |> Map.update!(:removed, &(&1 + 1))
            |> queue_line(%{event: :line, path: stream.current_path, sign: "-", text: text})

          :error ->
            stream
        end

      true ->
        stream
    end
  end

  defp queue_line(stream, event) do
    stream = %{stream | pending_lines: stream.pending_lines ++ [event]}
    now = stream.now.()

    cond do
      stream.throttle_ms == 0 ->
        flush_lines(stream, now)

      stream.last_emit == nil ->
        flush_lines(stream, now)

      now - stream.last_emit >= stream.throttle_ms ->
        flush_lines(stream, now)

      true ->
        stream
    end
  end

  defp flush_lines(%{pending_lines: []} = stream, _now), do: stream

  defp flush_lines(stream, now) do
    stream =
      Enum.reduce(stream.pending_lines, %{stream | pending_lines: []}, fn event, acc ->
        emit(acc, event)
      end)

    %{stream | last_emit: now}
  end

  defp emit(stream, event) do
    if is_function(stream.on_event, 1) do
      stream.on_event.(event)
    end

    %{stream | events: stream.events ++ [event]}
  end
end
