defmodule OptimalSystemAgent.Agent.Loop.DeltaCoalescer do
  @moduledoc """
  Coalesce per-delta streaming broadcasts (SP-11).

  Providers emit a `{:text_delta, chunk}` callback per SSE/NDJSON token. Every
  one of those used to become a `Bus.emit` plus a `Phoenix.PubSub.broadcast`
  immediately — at ~200-500 deltas/second that is hundreds of Bus dispatches
  and SSE frames per second, and the TUI/SSE side has to parse and re-render
  each one.

  The internal accumulators stay exact (the ETS partial buffer, the provider
  accumulator, `Resilience.mark_output_observed/0` all run per delta). Only
  the external broadcast is batched: deltas pushed within one short window
  (`:stream_delta_coalesce_ms`, default 12 ms) are joined in arrival order and
  emitted as a single event per channel. Adjacent deltas of the same kind are
  concatenated; a switch between text and thinking preserves order by
  flushing one channel's run before the next.

  `flush/1` is synchronous and is called before `{:done, ...}` returns, so no
  text is ever left pending when a stream ends, errors, or is cancelled.

  Setting `:stream_delta_coalesce_ms` to `0` disables coalescing entirely
  (`start/3` returns `nil`, callers broadcast immediately).
  """

  @default_interval_ms 12

  @type kind :: :text | :thinking

  @doc "The configured coalescing window in milliseconds (0 disables)."
  @spec interval_ms() :: non_neg_integer()
  def interval_ms do
    case Application.get_env(
           :optimal_system_agent,
           :stream_delta_coalesce_ms,
           @default_interval_ms
         ) do
      n when is_integer(n) and n >= 0 -> n
      _ -> @default_interval_ms
    end
  end

  @doc """
  Start a coalescer for one stream. Returns a pid, or `nil` when coalescing is
  disabled (interval <= 0).
  """
  @spec start(String.t(), String.t() | nil, keyword()) :: pid() | nil
  def start(session_id, message_id, opts \\ []) do
    interval = Keyword.get(opts, :interval_ms, interval_ms())

    if interval > 0 do
      spawn_link(fn ->
        loop(%{
          session_id: session_id,
          message_id: message_id,
          interval: interval,
          pending: [],
          timer: nil
        })
      end)
    else
      nil
    end
  end

  @doc "Queue one delta. No-op for nil/empty."
  @spec push(pid() | nil, kind(), String.t()) :: :ok
  def push(nil, _kind, _text), do: :ok

  def push(pid, kind, text) when is_pid(pid) and kind in [:text, :thinking] and is_binary(text) do
    if text != "", do: send(pid, {:push, kind, text})
    :ok
  end

  def push(_pid, _kind, _text), do: :ok

  @doc "Synchronously emit everything currently buffered."
  @spec flush(pid() | nil) :: :ok
  def flush(nil), do: :ok

  def flush(pid) when is_pid(pid) do
    if Process.alive?(pid) do
      ref = make_ref()
      send(pid, {:flush, self(), ref})

      receive do
        {^ref, :ok} -> :ok
      after
        1_000 -> :ok
      end
    else
      :ok
    end
  end

  @doc "Flush and stop the coalescer process."
  @spec stop(pid() | nil) :: :ok
  def stop(nil), do: :ok

  def stop(pid) when is_pid(pid) do
    flush(pid)
    if Process.alive?(pid), do: send(pid, :stop)
    :ok
  end

  # ── Process loop ──────────────────────────────────────────────────────

  defp loop(state) do
    receive do
      {:push, kind, text} ->
        state =
          %{state | pending: append_pending(state.pending, kind, text)}
          |> ensure_timer()

        loop(state)

      :flush_tick ->
        state = flush_pending(%{state | timer: nil})
        loop(state)

      {:flush, from, ref} ->
        state = flush_pending(%{state | timer: nil})
        send(from, {ref, :ok})
        loop(state)

      :stop ->
        _ = flush_pending(%{state | timer: nil})
        :ok
    end
  end

  defp ensure_timer(%{timer: nil} = state) do
    ref = Process.send_after(self(), :flush_tick, state.interval)
    %{state | timer: ref}
  end

  defp ensure_timer(state), do: state

  # Pending entries are `{kind, reversed_chunks}` in arrival order. Adjacent
  # deltas of the same channel join the current run.
  defp append_pending([], kind, text), do: [{kind, [text]}]

  defp append_pending(pending, kind, text) do
    case List.last(pending) do
      {^kind, chunks} ->
        List.replace_at(pending, -1, {kind, [text | chunks]})

      _ ->
        pending ++ [{kind, [text]}]
    end
  end

  defp flush_pending(%{pending: []} = state), do: state

  defp flush_pending(%{pending: pending} = state) do
    Enum.each(pending, fn {kind, chunks} ->
      text = chunks |> Enum.reverse() |> IO.iodata_to_binary()

      OptimalSystemAgent.Agent.Loop.LLMClient.broadcast_stream_event(
        kind,
        state.session_id,
        state.message_id,
        text
      )
    end)

    %{state | pending: []}
  end
end
