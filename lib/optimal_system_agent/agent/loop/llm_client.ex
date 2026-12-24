defmodule OptimalSystemAgent.Agent.Loop.LLMClient do
  @moduledoc """
  LLM call abstraction for the agent loop.

  Wraps Providers.chat and Providers.chat_stream with per-session
  provider/model routing, streaming callback setup, thinking config,
  and idle-timeout detection (kills connections that go silent).
  """
  require Logger

  alias OptimalSystemAgent.Providers.Registry, as: Providers
  alias OptimalSystemAgent.Events.Bus
  alias OptimalSystemAgent.Providers.CacheAttribution
  alias OptimalSystemAgent.Providers.ErrorCatalog
  alias OptimalSystemAgent.Providers.HistorySanitizer
  alias OptimalSystemAgent.Providers.Resilience
  alias OptimalSystemAgent.Agent.Trajectory
  alias OptimalSystemAgent.Agent.Loop.ReasoningWatchdog
  alias OptimalSystemAgent.Agent.Loop.DeltaCoalescer
  alias OptimalSystemAgent.Utils.Mojibake

  # If no streaming token arrives for this long, the connection is treated as
  # dead. NOT a total-duration cap — an active stream can run indefinitely; the
  # watchdog resets on EVERY streamed event, so any real progress keeps it open.
  #
  # 5 minutes, matching Codex's `stream_idle_timeout_ms = 300_000`. This was
  # briefly raised to 30 minutes on the reasoning that a loaded provider can go
  # quiet while healthy — but 30 minutes does not distinguish a healthy-but-slow
  # provider from a wedged one; it just lets a token-trickle keep-alive (a socket
  # that dribbles a byte occasionally while making no real progress) hang the
  # turn for the whole window before the watchdog notices. Five minutes of TRUE
  # silence is strong evidence of a dead connection, and a genuinely long tool
  # call still streams *something* well inside it. A provider that knows it needs
  # a tighter bound passes a shorter `:idle_timeout` per request, which wins.
  @default_idle_timeout_ms 300_000

  # Tighter idle window for CLOUD REASONING models (the Ollama Cloud family, e.g.
  # the default `glm-5.2:cloud`). These emit all their reasoning on the thinking
  # channel and then the server can PAUSE before the first content token; that
  # post-reasoning silence is a real gap, not a slow-but-healthy trickle, so the
  # full 5-minute default makes the turn look wedged for far too long. Thinking
  # tokens reset the watchdog, so only a TRUE gap counts, and 2 minutes of it on
  # a hosted model is strong evidence of a stall. RETRYABLE like the default (the
  # watchdog fire arm is unchanged), so a trip recovers the turn on its own much
  # sooner. A local model keeps the full 5 minutes (cold-load first token), and
  # an explicit per-request `:idle_timeout` still wins.
  @cloud_reasoning_idle_timeout_ms 120_000

  # Interactive/fast turns (SP-7): a `:fast`-effort turn (interactive chat or a
  # tool-loop continuation) is a short request. Waiting 5 minutes on a silent
  # socket makes the UI feel wedged; 60 s of true silence is already conclusive
  # on a fast model. Long-running agents at higher effort keep the 5-minute
  # default. Explicit per-request `:idle_timeout` still wins.
  @interactive_idle_timeout_ms 60_000

  # Same idea for the provider HTTP receive timeout on interactive turns.
  @interactive_receive_timeout_ms 60_000

  defp idle_timeout_ms do
    Application.get_env(
      :optimal_system_agent,
      :llm_stream_idle_timeout_ms,
      @default_idle_timeout_ms
    )
  end

  defp interactive_idle_timeout_ms do
    Application.get_env(
      :optimal_system_agent,
      :llm_stream_interactive_idle_timeout_ms,
      @interactive_idle_timeout_ms
    )
  end

  @doc """
  True when the caller opted this request into the interactive/fast profile via
  `:retry_profile => :interactive`, `:interactive? => true`, or `:effort => :fast`.

  The ambient `Agent.Effort` is deliberately not consulted: it drops to `:fast`
  for every tool-loop continuation, and a 60 s idle limit there kills local
  models that are still reading a large tool result.
  """
  @spec interactive_request?(keyword()) :: boolean()
  def interactive_request?(opts) when is_list(opts) do
    Keyword.get(opts, :retry_profile) == :interactive or
      Keyword.get(opts, :interactive?, false) == true or
      Keyword.get(opts, :effort) in [:fast, "fast"]
  end

  def interactive_request?(_), do: false

  # Tag the request with its retry profile + receive timeout so the provider
  # layer (`Resilience`, `Anthropic`, `OpenAICompat`, `Ollama`) agrees with the
  # idle watchdog about how patient this turn should be.
  @doc false
  def maybe_put_request_profile(opts) do
    if interactive_request?(opts) do
      opts
      |> Keyword.put_new(:retry_profile, :interactive)
      |> Keyword.put_new(:receive_timeout, interactive_receive_timeout_ms())
    else
      opts
    end
  end

  defp interactive_receive_timeout_ms do
    case Application.get_env(:optimal_system_agent, :llm_interactive_receive_timeout_ms) do
      n when is_integer(n) and n > 0 -> n
      _ -> @interactive_receive_timeout_ms
    end
  end

  # The idle window for THIS request. An explicit per-request `:idle_timeout`
  # always wins; otherwise a cloud reasoning model (detected by the same
  # `:cloud`/`-cloud` tag convention `Registry.provider_for_model/1` uses) gets
  # the tighter `@cloud_reasoning_idle_timeout_ms`, floored against any lower
  # configured default. Interactive/fast turns get floored at
  # `@interactive_idle_timeout_ms` (60 s). Every other request keeps the
  # configured default.
  @doc false
  def request_idle_timeout_ms(opts, model) do
    case Keyword.fetch(opts, :idle_timeout) do
      {:ok, explicit} ->
        explicit

      :error ->
        base =
          if OptimalSystemAgent.Providers.OllamaCloud.cloud_tag?(model) do
            min(idle_timeout_ms(), @cloud_reasoning_idle_timeout_ms)
          else
            idle_timeout_ms()
          end

        if interactive_request?(opts), do: min(base, interactive_idle_timeout_ms()), else: base
    end
  end

  # Process-dictionary key holding the id of the assistant message currently
  # being generated. See `mint_message_id/1`.
  @message_id_key :osa_stream_message_id

  # Process-dictionary flag: the open assistant segment has ended, so the next
  # generation must mint a NEW id rather than continue the current one. See
  # `start_new_message_segment/0`.
  @new_segment_key :osa_stream_new_segment

  # Process-dictionary home for this stream's `ReasoningWatchdog.t/0` (this
  # callback runs in the single stream-task process for the whole request,
  # same as the moji-carry keys above) and the one-shot "already tripped"
  # latch that keeps a degenerating stream from sending the abort message
  # more than once while it winds down.
  @watchdog_key :osa_reasoning_watchdog
  @watchdog_tripped_key :osa_reasoning_watchdog_tripped

  # Hard ceiling on a server-directed `Retry-After` pause taken in THIS module.
  #
  # `Providers.Resilience.backoff_ms/2` caps its own honouring of the header at
  # 60s; the fallback-chain path below took whatever number came back and slept
  # for it verbatim, with no bound of its own. Today that number happens to be
  # pre-capped by `Providers.RetryClassifier`, so the reachable path is bounded
  # — but only incidentally, by a collaborator. A `Process.sleep/1` that parks
  # an unattended agent for an attacker-chosen duration must not depend on
  # somebody else's constant staying where it is: the bound belongs at the
  # sleep. Same value as Resilience's so the two paths agree.
  @retry_after_cap_ms 60_000

  @doc """
  Clamp a server-supplied `Retry-After` delay (ms) to `#{@retry_after_cap_ms}ms`.

  `nil` / non-positive / non-integer all collapse to `0` (no wait). Public +
  `@doc false` purely as a test seam for the cap.
  """
  @spec capped_retry_delay_ms(term()) :: non_neg_integer()
  def capped_retry_delay_ms(ms) when is_integer(ms) and ms > 0,
    do: min(ms, retry_after_cap_ms())

  def capped_retry_delay_ms(_), do: 0

  # Map the session's speed priority to a provider processing tier, or to `nil`
  # when this provider has no tier OSA can ask it for.
  #
  # `nil` is an answer here, not a gap. The previous shape resolved a tier for
  # every provider on the theory that adapters gate and translate the option so
  # unsupported providers ignore it, and no API does that: an unrecognized
  # `service_tier` is a validation error, and one endpoint (ChatGPT Codex)
  # rejects the FIELD itself with an empty 400. So the tier is resolved once,
  # here, against the vocabulary each provider actually has, and the provider
  # boundaries re-check it (`Anthropic.apply_service_tier/2`, `OpenAICompat`'s
  # `@service_tiers`) for callers that never come through this path.
  defp maybe_put_service_tier(opts, state) do
    case service_tier_for(state) do
      nil -> opts
      tier -> Keyword.put_new(opts, :service_tier, tier)
    end
  end

  # The acceleration tier OSA may request from a provider, and the word that
  # provider uses for it. Absence is the meaningful part: it says OSA has no
  # verified way to ask THIS provider to go faster, so `/fast` changes nothing
  # on it and the command surface has to say so.
  #
  #   * `openai` takes "priority", its documented paid-acceleration tier.
  #   * `anthropic` and `groq` both define "auto" as "use priority/performance
  #     capacity when this account has it, otherwise standard capacity", which
  #     is what makes `/fast` safe without a capacity commitment.
  #   * `openai_codex` is absent even though it is an OpenAI endpoint: the
  #     ChatGPT backend does not accept the `service_tier` field at all, so
  #     `OpenAICodex.request_opts/2` strips it and a tier resolved here would
  #     be thrown away one layer down.
  #   * `google`, `bedrock`, `xai` and `openrouter` are absent because neither
  #     a field name nor an accepted value has been verified against them.
  @fast_tiers %{openai: "priority", anthropic: "auto", groq: "auto"}

  # The cheaper-and-slower counterpart, for long-horizon background work
  # (`:loose`). Same rule: only where "flex" is in the provider's own
  # vocabulary, which is why it is a shorter list than @fast_tiers.
  @flex_tiers %{openai: "flex", groq: "flex"}

  @doc """
  The acceleration tier `provider` accepts, or `nil` when it has none.

  Public because `/fast` has to tell the user which of the two they got.
  Announcing "enabled" on a provider that cannot accelerate is a claim OSA
  cannot keep: nothing about the request changes and the turn runs at exactly
  the speed it would have anyway.
  """
  @spec fast_tier_for(atom()) :: String.t() | nil
  def fast_tier_for(provider), do: Map.get(@fast_tiers, provider)

  @doc "The providers `/fast` genuinely accelerates, for user-facing copy."
  @spec fast_tier_providers() :: [atom()]
  def fast_tier_providers, do: @fast_tiers |> Map.keys() |> Enum.sort()

  @doc false
  def service_tier_for(state) when is_map(state) do
    provider = Map.get(state, :provider)

    case Map.get(state, :priority) do
      :loose ->
        Map.get(@flex_tiers, provider)

      :immediate ->
        fast_tier_for(provider)

      _ ->
        if fast_service_tier?(Map.get(state, :session_id)),
          do: fast_tier_for(provider),
          else: nil
    end
  end

  def service_tier_for(_), do: nil

  @doc "Whether provider Fast processing is enabled independently of reasoning effort."
  def fast_service_tier? do
    OptimalSystemAgent.Settings.get(:openai_fast_service_tier) == true
  end

  def fast_service_tier?(session_id) do
    OptimalSystemAgent.Settings.get_session_for(session_id, :openai_fast_service_tier) == true
  end

  @doc "Toggle OpenAI Fast processing without changing reasoning or tool budgets."
  def toggle_fast_service_tier do
    enabled = not fast_service_tier?()
    OptimalSystemAgent.Settings.set_session(:openai_fast_service_tier, enabled)
    enabled
  end

  def toggle_fast_service_tier(session_id) when is_binary(session_id) and session_id != "" do
    enabled = not fast_service_tier?(session_id)
    OptimalSystemAgent.Settings.set_session_for(session_id, :openai_fast_service_tier, enabled)
    enabled
  end

  # No usable session id. `set_session_for(nil, …)` writes the daemon-wide
  # `:global` session row, and every session resolves the global rows UNDER its
  # own, so one caller toggling `/fast` with a missing id would silently switch
  # fast processing on for every concurrent session in the daemon. Defer to the
  # arity that resolves the CALLER's own session from the process dictionary,
  # which reaches `:global` only when there is genuinely no session anywhere to
  # scope to. That last case stays possible on purpose (a one-shot headless run
  # has no session), but it does not stay quiet: a daemon-wide flip of an
  # interactive per-session toggle is exactly the kind of thing nobody can
  # explain afterwards.
  def toggle_fast_service_tier(_session_id) do
    if OptimalSystemAgent.Settings.current_session() == :global do
      Logger.warning(
        "[llm] /fast was toggled with no session in context, so it applies daemon-wide: " <>
          "every session without a setting of its own will read it"
      )
    end

    toggle_fast_service_tier()
  end

  defp retry_after_cap_ms do
    case Application.get_env(:optimal_system_agent, :retry_after_cap_ms, @retry_after_cap_ms) do
      n when is_integer(n) and n > 0 -> n
      _ -> @retry_after_cap_ms
    end
  end

  @doc """
  Identity of the assistant message currently being generated in THIS process.

  `message_id` is to assistant text what `tool_call_id` is to tool calls — the
  backend's stable per-message identity. It rides every `streaming_token` and
  the terminal `agent_response` so the client can tell "more of the same
  message" from "a new message", and can recognise a repeated finalization.

  ## A message is a SEGMENT, not a generation

  This id used to be minted on every provider call, on the reading that "every
  generation is a distinct assistant message". One turn runs several
  generations back to back with no tool call between them — the verification
  gate, an output-token target, a just-crossed compaction boundary, a stop hook
  forcing continuation — and each re-entry into `ReactLoop.run/1` minted a new
  id.

  The client is right to trust the id: a new id means a new message, so it
  closes the current block and opens another. Minting per generation therefore
  tore ONE answer into two `◈ OSA` blocks, split wherever the continuation
  happened to land — mid-thought, and permanently, because a committed block
  goes to the terminal's native scrollback and cannot be re-joined.

  What the user perceives as one message is a SEGMENT: an uninterrupted run of
  assistant text. It ends when something genuinely separates it on screen —
  a tool call (whose cell is drawn between the two halves), or a new user turn.
  It does NOT end because the loop decided to ask the model to keep going.

  So the id is minted on the first generation of a segment and REUSED by every
  continuation, and `start_new_message_segment/0` is what arms the next mint.

  Returns `nil` when no generation has run in this process this turn (a genre
  reply, a canned error frame) — clients must treat that as "no id" and fall
  back to their legacy behaviour, never as a matching id.
  """
  @spec current_message_id() :: String.t() | nil
  def current_message_id, do: Process.get(@message_id_key)

  @doc """
  Drop the current message id. Called at turn start so a turn that performs no
  LLM generation at all cannot inherit the previous turn's id — which the
  client would read as a repeat of an already-finalized message and discard.
  """
  @spec reset_message_id() :: :ok
  def reset_message_id do
    Process.delete(@message_id_key)
    Process.delete(@new_segment_key)
    :ok
  end

  @doc """
  End the current assistant segment: the NEXT generation in this process mints
  a fresh `message_id` instead of continuing the current one.

  Called from `ReactLoop.continue_after_tools/4` — tool results have just been
  folded into the conversation, so the client will draw a tool cell between the
  text before it and the text after it. Those two really are separate blocks.

  Deliberately does NOT clear `current_message_id/0`. The turn-final
  `agent_response` (`Loop.run_and_reply/2`) stamps whatever id is current, and
  a tool run that turns out to be the last thing in the turn must still
  finalize the segment it belongs to rather than send `nil` and drop the client
  back to its id-less legacy path.
  """
  @spec start_new_message_segment() :: :ok
  def start_new_message_segment do
    Process.put(@new_segment_key, true)
    :ok
  end

  # The id for the generation about to run: a fresh one when no segment is open
  # or one was explicitly ended, otherwise the open segment's id continued.
  defp ensure_message_id(session_id) do
    case {Process.get(@message_id_key), Process.get(@new_segment_key)} do
      {id, nil} when is_binary(id) -> id
      _ -> mint_message_id(session_id)
    end
  end

  # Mint + publish the id for a new segment. Monotonic, session-scoped, and
  # only ever compared for equality by clients.
  defp mint_message_id(session_id) do
    id = "#{session_id}-m#{:erlang.unique_integer([:positive, :monotonic])}"
    Process.put(@message_id_key, id)
    Process.delete(@new_segment_key)
    id
  end

  # Emit one repaired, non-empty text delta to every consumer: the retry
  # one-way-door, the partial-recovery buffer, the local event bus, and the
  # PubSub bridge the TUI reads. Factored out of the `:text_delta` callback arm
  # so the arm can skip it when the stateful mojibake repair held the whole
  # delta back as an incomplete sequence.
  defp emit_text_delta(text, session_id, message_id, heartbeat, coalescer) do
    _ = heartbeat

    # One-way door: this byte is about to be on the user's screen. Past this
    # point a same-provider retry would re-emit it into the SAME live callback
    # and the user would watch the paragraph appear twice, so the retry budget
    # for this request collapses to zero. Runs in the stream task process, which
    # is also the process `Resilience.with_retry/2` is looping in.
    Resilience.mark_output_observed()

    # WS5 — accumulate the partial text (reverse-prepended iodata; single writer
    # = this stream task) so a hard abort can persist what the model had already
    # produced.
    accumulated =
      try do
        case :ets.lookup(:osa_stream_partial, session_id) do
          [{^session_id, acc}] when is_list(acc) ->
            new_acc = [text | acc]
            :ets.insert(:osa_stream_partial, {session_id, new_acc})
            new_acc

          _ ->
            :ets.insert(:osa_stream_partial, {session_id, [text]})
            [text]
        end
      rescue
        ArgumentError -> [text]
      end

    # Speculative prefetch: scan the FULL accumulated answer so far (not just
    # this delta — a file path can straddle two streamed chunks) for
    # file-path-looking tokens and start reading the ones that exist, so a
    # `file_read` the model is about to ask for is already cached by the time
    # it does. The throttle check happens HERE, on the cheap `iodata_length`
    # (no copy), so the O(n) reverse+binary-join below only runs when the
    # engine is actually about to act on it — not on every delta of a long
    # streamed answer.
    maybe_observe_text(session_id, accumulated)

    case coalescer do
      nil -> broadcast_text_delta(text, session_id, message_id)
      pid -> DeltaCoalescer.push(pid, :text, text)
    end
  end

  @doc false
  # Broadcast bridge for coalesced stream deltas (`DeltaCoalescer`).
  def broadcast_stream_event(:text, session_id, message_id, text),
    do: broadcast_text_delta(text, session_id, message_id)

  def broadcast_stream_event(:thinking, session_id, _message_id, text),
    do: broadcast_thinking_delta(session_id, text)

  @doc """
  Put a generation's answer text on screen after the fact — the other half of
  `llm_chat_stream/3`'s `hold_text: true`. Called from the Loop process once
  the caller knows the held answer stands; `text` goes out as one delta under
  the current message id, exactly where the live deltas would have been.
  """
  @spec release_held_text(String.t() | nil, String.t() | nil) :: :ok
  def release_held_text(session_id, text)
      when is_binary(session_id) and is_binary(text) and text != "" do
    broadcast_text_delta(text, session_id, current_message_id())
    :ok
  end

  def release_held_text(_session_id, _text), do: :ok

  @doc false
  def broadcast_text_delta(text, session_id, message_id) do
    Bus.emit(:system_event, %{
      event: :streaming_token,
      session_id: session_id,
      message_id: message_id,
      delta: text
    })

    # Bridge to PubSub for SSE delivery to TUI. `message_id` marks which
    # assistant message this delta belongs to — the client starts a fresh buffer
    # when it changes instead of appending onto the superseded one.
    Phoenix.PubSub.broadcast(
      OptimalSystemAgent.PubSub,
      "osa:session:#{session_id}",
      {:osa_event,
       %{
         type: :streaming_token,
         session_id: session_id,
         message_id: message_id,
         text: text
       }}
    )
  end

  # Fold one streamed delta into this stream's `ReasoningWatchdog` and, on a
  # trip, abort the stream ONCE (the `@watchdog_tripped_key` latch — the
  # provider keeps calling this callback for a few more chunks while the
  # brutal-kill lands, and the abort message must only reach `caller` a
  # single time). A no-op entirely when the watchdog is disabled, so the
  # feature costs nothing when turned off.
  #
  # `caller` is the Loop process (bound before `Task.async/1` spawned this
  # stream task — see `llm_chat_stream/3` — so it is safe to `send/2` to
  # directly from here, exactly like the `:tool_use_block` / `:provider_retry`
  # arms already do), not the idle-timeout watchdog PID of the same name in
  # the outer function.
  defp watchdog_observe(session_id, caller, channel, text) do
    if ReasoningWatchdog.enabled?() and not Process.get(@watchdog_tripped_key, false) do
      watchdog = Process.get(@watchdog_key) || ReasoningWatchdog.new()

      case ReasoningWatchdog.observe(watchdog, channel, text) do
        {:ok, watchdog} ->
          Process.put(@watchdog_key, watchdog)

        {:trip, info, watchdog} ->
          Process.put(@watchdog_key, watchdog)
          Process.put(@watchdog_tripped_key, true)

          Logger.warning(
            "[stream] reasoning watchdog tripped (#{info.rule}) for session:#{session_id}: " <>
              info.cause
          )

          send(caller, {:llm_stream_watchdog_abort, info})
      end
    end

    :ok
  rescue
    e ->
      Logger.debug("[stream] reasoning watchdog observe failed: #{Exception.message(e)}")
      :ok
  end

  # Cheap pre-filter for `Prefetch.Engine.observe_text/2`: only pay for the
  # O(n) reverse+binary-join of the accumulated answer once it has grown
  # enough, since `iodata_length/1` (no copy) is enough to decide that. The
  # engine throttles again on its own, coarser interval before it ever
  # touches disk — this is purely about not rebuilding a growing string on
  # every single delta of a long streamed answer.
  @prefetch_scan_min_growth_bytes 40

  # Compact prompt-cache readout for the TUI status line. `nil` fields (no
  # requests observed yet, no break ever attributed) are carried through as
  # `nil` on the wire — the TUI chip renders nothing until there is a real
  # number, rather than a misleading 0%.
  defp cache_status_for(session_id) do
    status = CacheAttribution.status(session_id)

    %{
      hit_rate: status.hit_rate,
      last_break: status.last_break,
      token_cost: status.token_cost,
      above_threshold: status.above_threshold,
      cold_run: status.cold_run
    }
  rescue
    _ ->
      %{hit_rate: nil, last_break: nil, token_cost: 0, above_threshold: false, cold_run: 0}
  end

  defp maybe_observe_text(session_id, accumulated) do
    key = {:prefetch_scan_len, session_id}
    len = IO.iodata_length(accumulated)
    last = Process.get(key, 0)

    if len - last >= @prefetch_scan_min_growth_bytes do
      Process.put(key, len)
      text = accumulated |> Enum.reverse() |> IO.iodata_to_binary()
      OptimalSystemAgent.Prefetch.Engine.observe_text(session_id, text)
    end
  rescue
    _ -> :ok
  end

  # Redact and broadcast one THINKING-channel delta to the local bus and the TUI
  # PubSub bridge. `text` is already mojibake-repaired by the caller (the
  # thinking channel threads its own carry). Kept separate from
  # `emit_text_delta/4` because reasoning rides the thinking channel, not the
  # answer channel, and carries no partial-recovery buffer.
  #
  # Reasoning routinely quotes back the contents of a file the model just read —
  # .env dumps, Authorization headers, key material. It lands in terminal
  # scrollback and in persisted session state, so it gets the same redaction
  # every other user-visible provider text gets.
  defp emit_thinking_delta("", _session_id, _coalescer), do: :ok

  defp emit_thinking_delta(text, session_id, coalescer) do
    text = Trajectory.redact(text)

    case coalescer do
      nil -> broadcast_thinking_delta(session_id, text)
      pid -> DeltaCoalescer.push(pid, :thinking, text)
    end
  end

  @doc false
  def broadcast_thinking_delta(session_id, text) do
    Bus.emit(:system_event, %{
      event: :thinking_delta,
      session_id: session_id,
      delta: text
    })

    Phoenix.PubSub.broadcast(
      OptimalSystemAgent.PubSub,
      "osa:session:#{session_id}",
      {:osa_event, %{type: :thinking_delta, session_id: session_id, text: text}}
    )
  end

  # Grok-style phase-transition signal (borrowed: `Event::PhaseChanged` +
  # `Event::FirstToken`). The spinner already shows THAT the turn is waiting; this
  # names WHY - waiting on the model, streaming reasoning, or writing the answer -
  # so the TUI activity row can label the phase instead of animating a flavor
  # verb. Rides the SAME bus + `osa:session:<id>` PubSub pair every other streamed
  # event uses, so the existing generic SSE forwarder ships it with no new route.
  #
  # Lightweight and additive: one emission per REAL transition, never per token.
  # The `:streaming_reasoning` / `:streaming_text` transitions are guarded once
  # per stream by `emit_phase_once/3` so a torrent of deltas fires each exactly
  # once; `:waiting_for_model` is emitted once at stream start (below), which is
  # already once per call.
  defp emit_phase(phase, session_id) do
    Bus.emit(:system_event, %{
      event: :phase_changed,
      session_id: session_id,
      phase: phase
    })

    Phoenix.PubSub.broadcast(
      OptimalSystemAgent.PubSub,
      "osa:session:#{session_id}",
      {:osa_event, %{type: :phase_changed, session_id: session_id, phase: phase}}
    )
  end

  # Emit `phase` exactly once per stream: fire only when this session's guard flag
  # is unset, then set it. The flag lives in the stream-task process dictionary
  # (keyed by session, exactly like the mojibake carries) and is cleared at stream
  # start AND in the `:done` arm - the same belt-and-suspenders reset the carries
  # get - so a reused task process starts each stream's phase machine clean.
  defp emit_phase_once(phase, session_id, flag_key) do
    case Process.get({flag_key, session_id}) do
      true ->
        :ok

      _ ->
        Process.put({flag_key, session_id}, true)
        emit_phase(phase, session_id)

        if System.get_env("OSA_TTFT_TRACE") == "1" do
          Logger.info("[ttft] first #{phase} delta session=#{session_id}")
        end
    end
  end

  # Clear this stream's phase guards. Mirrors the moji-carry deletes so the
  # once-per-stream transitions cannot leak across streams sharing a task process.
  defp reset_phase_flags(session_id) do
    Process.delete({:osa_phase_reasoning_sent, session_id})
    Process.delete({:osa_phase_text_sent, session_id})
  end

  @doc """
  Synchronous LLM chat — routes through the configured provider/model for this session.
  """
  def llm_chat(%{provider: provider, model: model} = state, messages, opts) do
    Logger.debug(
      "[llm] chat — #{length(messages)} messages (sanitized): #{inspect(sanitize_for_log(messages))}"
    )

    # Repair corrupted history BEFORE it goes out — dropped orphan tool
    # results, filled orphan tool_use, pruned/merged empty text blocks. See
    # `Providers.HistorySanitizer` moduledoc. A no-op on clean history.
    {messages, _repaired?} = HistorySanitizer.sanitize(messages)

    # A non-streaming round-trip carries an id too, so the terminal
    # `agent_response` always names the segment it finalizes. Continues the open
    # segment; mints only when none is open or one was just ended by a tool run.
    _ = ensure_message_id(Map.get(state, :session_id, "session"))

    opts = if provider, do: Keyword.put(opts, :provider, provider), else: opts
    opts = if model, do: Keyword.put(opts, :model, model), else: opts
    opts = maybe_put_service_tier(opts, state)

    # Session identity for the provider layer: it keys the prompt-cache
    # attributor's per-scope comparison, and on OpenAI it becomes the
    # `prompt_cache_key` sent to the server. Stable for the whole thread —
    # never regenerated per request.
    opts = maybe_put_session(opts, Map.get(state, :session_id))
    opts = maybe_put_request_profile(opts)
    opts = OptimalSystemAgent.Agent.SubagentCloudPolicy.request_opts(opts, state)

    # TEMP measurement instrumentation (OSA_CONTEXT_TRACE=1). No-op when unset.
    OptimalSystemAgent.Agent.Loop.ContextTrace.dump(
      Map.get(state, :session_id, "session"),
      messages,
      opts,
      mode: "sync",
      iteration: Map.get(state, :iteration)
    )

    result = Providers.chat(messages, opts)
    result = maybe_retry_without_service_tier(result, messages, opts, &Providers.chat/2)
    result = maybe_repair_history_and_retry(result, messages, opts, &Providers.chat/2)

    result
    |> surface_sync_reasoning(Map.get(state, :session_id, "session"))
    |> repair_result_text()
  end

  # A non-streamed reply never passes through the streaming `repair_stream`, so
  # glm/z.ai CP1252 mojibake in a sync answer — or its reasoning — would reach
  # the user un-repaired (the streaming :done arm repairs content, this path did
  # not). Repair both keys here so the two transports are byte-consistent.
  defp repair_result_text({:ok, %{} = result}),
    do: {:ok, result |> repair_field(:content) |> repair_field(:reasoning)}

  defp repair_result_text(other), do: other

  # Priority tiers are entitlement- and model-dependent. A provider may reject
  # the tier even though it supports the field generally. Fall back once to the
  # identical request at its normal tier; never alter reasoning, tools, or model.
  #
  # Two ways a provider says no, and only one of them is in words. The second,
  # a 4xx with no message at all, is read as a tier rejection ONLY here, where
  # the request is already known to have carried a `service_tier`: an empty 400
  # on a request that never mentioned a tier keeps its own meaning and is
  # returned untouched. The cost of being wrong is one repeated round-trip on a
  # turn that was already failing; the cost of not reading it was a permanent
  # dead end on any endpoint that reports unsupported fields silently.
  defp maybe_retry_without_service_tier({:error, reason}, messages, opts, request)
       when is_function(request, 2) do
    if Keyword.has_key?(opts, :service_tier) and
         (tier_rejection?(reason) or bodyless_client_error?(reason)) do
      Logger.warning("[llm] Fast tier unavailable; retrying at the provider's default tier")
      request.(messages, Keyword.delete(opts, :service_tier))
    else
      {:error, reason}
    end
  end

  defp maybe_retry_without_service_tier(result, _messages, _opts, _request), do: result

  # One-shot repair-and-retry (see `Providers.HistorySanitizer` moduledoc):
  # `llm_chat/3` / `llm_chat_stream/3` already sanitize BEFORE sending, so a
  # request-shape 400 reaching here means either a corruption pattern the
  # pre-flight pass does not (yet) recognise, or one introduced between the
  # pre-flight pass and this response. Re-run the sanitizer; retry exactly
  # once, and ONLY when it actually changed something — an unchanged result
  # means this module cannot help, and retrying an identical body would just
  # reproduce the identical 400 forever.
  @repairable_categories [:tool_use_mismatch, :request_shape]

  defp maybe_repair_history_and_retry({:error, reason} = error, messages, opts, request)
       when is_function(request, 2) do
    if ErrorCatalog.classify(reason) in @repairable_categories do
      case HistorySanitizer.sanitize(messages) do
        {^messages, _} ->
          error

        {repaired, true} ->
          Logger.warning(
            "[llm] history repaired after a #{inspect(ErrorCatalog.classify(reason))} — " <>
              "retrying once with the repaired history"
          )

          request.(repaired, opts)

        _ ->
          error
      end
    else
      error
    end
  end

  defp maybe_repair_history_and_retry(result, _messages, _opts, _request), do: result

  @doc false
  def tier_rejection?(reason) do
    text = reason |> inspect() |> String.downcase()

    String.contains?(text, [
      "service_tier",
      "service tier",
      "servicetier",
      "priority tier",
      "priority processing",
      "fast mode"
    ])
  end

  @doc """
  A 4xx that arrived carrying no message at all.

  Deliberately NOT folded into `tier_rejection?/1`. On its own an empty 400
  says nothing about tiers, and classifying it as one everywhere would swallow
  unrelated failures; it is read at the single call site that already knows a
  `service_tier` was attached to the request.

  It has to be read somewhere, though, because the endpoint most likely to
  refuse a tier is also the one that explains itself least: the ChatGPT Codex
  backend answers an unsupported request field with a bare HTTP 400 and an
  empty body, which reaches this module as the reason string `"HTTP 400: "`.
  No vocabulary match can fire on that, so the turn simply dead-ended, once per
  turn, for as long as the `/fast` toggle stayed on.
  """
  @spec bodyless_client_error?(term()) :: boolean()
  def bodyless_client_error?(reason) when is_binary(reason) do
    case Regex.run(~r/^\s*HTTP\s+4\d\d\s*:\s*(.*)$/s, reason) do
      [_, detail] -> String.trim(detail) == ""
      _ -> false
    end
  end

  def bodyless_client_error?(_), do: false

  defp repair_field(%{} = result, key) do
    case Map.get(result, key) do
      v when is_binary(v) -> Map.put(result, key, Mojibake.repair(v))
      _ -> result
    end
  end

  # A non-streamed turn has no `{:thinking_delta, _}` callback, so a provider
  # that reasons on this path would otherwise hand back `:reasoning` that
  # nothing ever read — the "accumulated somewhere with no reader" shape. Emit
  # it through the SAME bus + PubSub pair the streaming branch ends at, with the
  # same redaction, so the two branches surface reasoning identically and a
  # transcript cannot tell which transport served the turn.
  #
  # The result map is returned UNCHANGED: `:reasoning` stays a separate key and
  # is never folded into `:content`, so it cannot reach the assistant message
  # and be replayed to the provider next turn.
  defp surface_sync_reasoning({:ok, %{reasoning: text} = result}, session_id)
       when is_binary(text) and text != "" do
    text = Trajectory.redact(text)

    Bus.emit(:system_event, %{
      event: :thinking_delta,
      session_id: session_id,
      delta: text
    })

    Phoenix.PubSub.broadcast(
      OptimalSystemAgent.PubSub,
      "osa:session:#{session_id}",
      {:osa_event, %{type: :thinking_delta, session_id: session_id, text: text}}
    )

    {:ok, result}
  end

  defp surface_sync_reasoning(other, _session_id), do: other

  # `Keyword.put_new/3` so an explicit caller-supplied scope (a sub-agent, a
  # side computation with its own prefix) still wins.
  defp maybe_put_session(opts, session_id) when is_binary(session_id) and session_id != "",
    do: Keyword.put_new(opts, :session_id, session_id)

  defp maybe_put_session(opts, _), do: opts

  @doc """
  Streaming LLM chat with idle-timeout detection.

  The stream can run for hours as long as tokens keep arriving. If the
  connection goes silent (no text_delta, thinking_delta, or done event
  for `:llm_stream_idle_timeout_ms`), the call is killed and an error returned.

  Returns {:ok, result} | {:error, reason}.
  """
  def llm_chat_stream(
        %{session_id: session_id, provider: provider, model: model} = state,
        messages,
        opts
      ) do
    # Repair corrupted history BEFORE it goes out — see `llm_chat/3` and the
    # `Providers.HistorySanitizer` moduledoc. A no-op on clean history.
    {messages, _repaired?} = HistorySanitizer.sanitize(messages)

    # `hold_text: true` — the caller may still DISCARD this generation's answer
    # (a fast-routed step whose final answer is re-asked of the strong model),
    # so its text must not reach the screen as it streams. Everything else
    # (reasoning, phases, the result) is unchanged; the caller releases the
    # text with `release_held_text/2` once it knows the answer stands. Popped
    # here so it never reaches a provider.
    {hold_text, opts} = Keyword.pop(opts, :hold_text, false)

    Logger.debug(
      "[llm] stream — #{length(messages)} messages (sanitized): #{inspect(sanitize_for_log(messages))} session=#{session_id}"
    )

    # Heartbeat: atomics counter incremented on every streaming event AND on
    # every raw chunk the provider receives from the wire BEFORE it is parsed
    # (the provider bumps this SAME atomic via `opts[:heartbeat]`, injected
    # below). The watchdog checks if the counter has changed since last poll.
    #
    # Grok dual idle-timeout: resetting on raw bytes, not only on parsed events,
    # means a stream that is flowing bytes the parser has not yet turned into an
    # event never false-times-out. The idle timeout then fires only on a TRULY
    # silent pipe (no bytes at all for the window), where the retryable restart
    # is genuinely warranted.
    heartbeat = :atomics.new(1, signed: false)
    :atomics.put(heartbeat, 1, 1)

    # Identity of the assistant SEGMENT this stream contributes to. Resolved
    # HERE, in the Loop process, so the terminal `agent_response` (broadcast
    # later from the same process) stamps the SAME id via `current_message_id/0`.
    # A continuation with no tool call in between keeps the open id, so the
    # client appends to the block the user is already reading instead of opening
    # a second one mid-answer.
    message_id = ensure_message_id(session_id)

    # Coalesce per-delta Bus/PubSub broadcasts on a short window (SP-11).
    # Internal accumulators (ETS partial buffer, provider accumulator, output
    # one-way-door) stay per-delta; only the external broadcast is batched.
    coalescer = DeltaCoalescer.start(session_id, message_id)

    # WS5 — reset this session's partial-text buffer for the new stream so an
    # interrupt persists only THIS stream's text.
    try do
      :ets.insert(:osa_stream_partial, {session_id, []})
    rescue
      ArgumentError -> :ok
    end

    # Start with empty mojibake carries so a prior stream that aborted before
    # its `:done` (leaving a held partial sequence in this reused task process)
    # cannot prepend stale bytes onto this stream's first delta. The thinking
    # channel gets its OWN carry, independent of the answer carry, so a partial
    # sequence held on one channel never bleeds into the other.
    Process.delete({:moji_carry, session_id})
    Process.delete({:moji_think_carry, session_id})
    # Same reset for the prefetch text-scan watermark: a reused stream-task
    # process must not think this fresh stream already scanned bytes a PRIOR
    # stream accumulated.
    Process.delete({:prefetch_scan_len, session_id})

    # Fresh reasoning watchdog for this generation - a reused stream-task
    # process must not inherit a prior stream's buffers/clock/trip latch.
    Process.put(@watchdog_key, ReasoningWatchdog.new())
    Process.delete(@watchdog_tripped_key)

    # Grok phase signal: the request is going out and not one byte has come back
    # yet. Clear this stream's phase guards (mirroring the moji-carry reset above)
    # and announce the wait immediately, so the TUI can label the phase at stream
    # start instead of after its heuristic grace window.
    reset_phase_flags(session_id)
    emit_phase(:waiting_for_model, session_id)

    if System.get_env("OSA_TTFT_TRACE") == "1" do
      Logger.info("[ttft] request issued (waiting_for_model) session=#{session_id}")
    end

    caller = self()

    callback = fn
      {:text_delta, text} ->
        :atomics.add(heartbeat, 1, 1)
        # First answer-channel delta → the model is writing its reply. Fired on
        # ARRIVAL (once), before the mojibake hold decision below: content is
        # streaming even when a partial byte sequence is held back this chunk.
        emit_phase_once(:streaming_text, session_id, :osa_phase_text_sent)
        # Stateful mojibake repair. Per-delta repair cannot fix a corruption
        # sequence split across two streamed chunks (a delta ending in a lone
        # "â" has nothing to re-decode), which is the common case when a
        # provider streams token-by-token — so we thread a carry buffer through
        # the stream, holding an in-flight partial sequence until it is whole.
        # The carry lives in the process dictionary because this callback runs
        # in the single stream-task process for the whole request; it is flushed
        # in the `:done` arm below.
        {text, moji_carry} =
          Mojibake.repair_stream(Process.get({:moji_carry, session_id}, ""), text)

        Process.put({:moji_carry, session_id}, moji_carry)

        # Everything below emits to the screen/buffer/transcript; skip it when
        # this delta was entirely held back as a possibly-incomplete sequence,
        # so we neither broadcast an empty token nor burn the retry budget on
        # output the user has not actually seen yet.
        if text != "" and not hold_text do
          emit_text_delta(text, session_id, message_id, heartbeat, coalescer)
          watchdog_observe(session_id, caller, :text, text)
        end

      {:done, result} ->
        :atomics.add(heartbeat, 1, 1)
        Logger.debug("[stream] done → session:#{session_id}")

        # Flush whatever the stateful mojibake repair was still holding as a
        # possibly-incomplete sequence, so the live view is not missing the last
        # few characters of the answer. Emitted as one final repaired delta.
        case Process.get({:moji_carry, session_id}, "") do
          "" ->
            :ok

          carry ->
            flushed = Mojibake.flush(carry)

            if flushed != "" and not hold_text,
              do: emit_text_delta(flushed, session_id, message_id, heartbeat, coalescer)
        end

        Process.delete({:moji_carry, session_id})

        # Same flush for the THINKING channel's independent carry, so the last
        # characters of the reasoning are not lost when the stream ends holding a
        # partial sequence. Emitted as one final thinking delta.
        case Process.get({:moji_think_carry, session_id}, "") do
          "" ->
            :ok

          think_carry ->
            think_carry |> Mojibake.flush() |> emit_thinking_delta(session_id, coalescer)
        end

        Process.delete({:moji_think_carry, session_id})

        # Deliver everything coalesced before the terminal result leaves this
        # callback, so the client always sees all text ahead of the answer/done
        # events.
        DeltaCoalescer.flush(coalescer)

        # Clear this stream's phase guards so a reused stream-task process starts
        # the next stream's phase machine clean (mirrors the moji-carry deletes).
        reset_phase_flags(session_id)

        # Repair the FINAL assembled content, not just the live deltas. This is
        # the string that is persisted to the transcript and re-rendered on
        # resume; the deltas above fix the live view, this fixes the copy that
        # outlives the turn. A provider that sends all its content in one final
        # chunk (some cloud models do) is only covered here.
        # Repair the FINAL assembled content AND reasoning (the reasoning string
        # is persisted/re-rendered too, and was previously left un-repaired).
        result = result |> repair_field(:content) |> repair_field(:reasoning)

        # Broadcast token usage via PubSub for TUI status bar
        # `|| %{}`: a provider that reports `usage: nil` is a present key, so
        # the Map.get/3 default does not fire and the `usage != %{}` guard
        # below would then send nil into Map.get/3 on the next line.
        usage = Map.get(result, :usage) || %{}

        if usage != %{} do
          # Prompt-cache status for the TUI's compact status-line meter.
          # `CacheAttribution.observe/3` (called inside the provider, before
          # this callback runs) already recorded this request under the SAME
          # scope key every provider passes it: `session_id` — see
          # `CacheAttribution.scope/1`'s fallback chain — so reading it back
          # here needs no extra plumbing through the provider return value.
          cache_status = cache_status_for(session_id)

          Phoenix.PubSub.broadcast(
            OptimalSystemAgent.PubSub,
            "osa:session:#{session_id}",
            {:osa_event,
             %{
               type: :llm_response,
               session_id: session_id,
               duration_ms: 0,
               usage: %{
                 input_tokens: Map.get(usage, :input_tokens, 0),
                 output_tokens: Map.get(usage, :output_tokens, 0),
                 cache_read_input_tokens: Map.get(usage, :cache_read_input_tokens, 0),
                 cache_creation_input_tokens: Map.get(usage, :cache_creation_input_tokens, 0)
               },
               cache_status: cache_status
             }}
          )
        end

        send(caller, {:llm_stream_done, result})

      {:thinking_delta, text} ->
        :atomics.add(heartbeat, 1, 1)
        # First reasoning-channel delta → the model is streaming its reasoning.
        # Fired on ARRIVAL (once), before the mojibake hold below, for the same
        # reason as `:streaming_text`.
        emit_phase_once(:streaming_reasoning, session_id, :osa_phase_reasoning_sent)
        # Reasoning is rendered live in the TUI, so it is user-visible output
        # under exactly the same one-way-door rule as `:text_delta`.
        Resilience.mark_output_observed()

        # Stateful mojibake repair for the THINKING channel, threaded through its
        # OWN carry buffer (independent of the answer carry above). A corruption
        # sequence split across two thinking chunks needs the same cross-delta
        # stitching the answer path gets — a per-delta repair leaves a lone
        # trailing `â` unrepairable — so hold the in-flight partial and flush it
        # in the `:done` arm below. Skip the emit when the whole delta was held.
        {text, think_carry} =
          Mojibake.repair_stream(Process.get({:moji_think_carry, session_id}, ""), text)

        Process.put({:moji_think_carry, session_id}, think_carry)

        if text != "" do
          emit_thinking_delta(text, session_id, coalescer)
          watchdog_observe(session_id, caller, :reasoning, text)
        end

      {:tool_use_block, tool_call} ->
        # Provider detected a complete tool_use block during streaming.
        # Notify the caller to start executing this tool immediately.
        :atomics.add(heartbeat, 1, 1)
        # Strongest form of the one-way door: the tool is about to RUN. A retry
        # would re-issue it under a fresh id that dedup cannot catch, so the
        # side effect would happen twice. (`classify/1` already refuses to retry
        # a partial carrying tool_calls; this covers the provider that reports
        # the block without folding it into the error partial.)
        Resilience.mark_output_observed()

        # A tool call streaming is real progress - clears the watchdog's
        # `:stalled` backstop (rule (d)) for the rest of this generation.
        if watchdog = Process.get(@watchdog_key) do
          Process.put(@watchdog_key, ReasoningWatchdog.note_tool_call(watchdog))
        end

        send(caller, {:streaming_tool_block, tool_call})

        Bus.emit(:tool_call, %{
          name: tool_call.name,
          phase: :streaming_start,
          args: Map.get(tool_call, :arguments, %{}) |> inspect() |> String.slice(0, 80),
          session_id: session_id
        })

      {:provider_retry, info} ->
        # Bridge provider retries to the session PubSub topic so the SSE loop
        # forwards them and the TUI can render "Retrying in Ns…". The registry
        # forwards this via notify_stream_retry/2 but its own Bus emission has
        # no session_id, so this is the only session-routed path (WS1 item 8).
        :atomics.add(heartbeat, 1, 1)

        OptimalSystemAgent.Agent.TurnTrace.record_recovery(
          session_id,
          :provider_retry,
          Map.get(info, :reason, "")
        )

        Phoenix.PubSub.broadcast(
          OptimalSystemAgent.PubSub,
          "osa:session:#{session_id}",
          {:osa_event,
           %{
             type: :provider_retry,
             session_id: session_id,
             attempt: Map.get(info, :attempt, 0),
             max_attempts: Map.get(info, :max_attempts, 0),
             delay_ms: Map.get(info, :delay_ms, 0),
             reason: Map.get(info, :reason, "")
           }}
        )

      _other ->
        :atomics.add(heartbeat, 1, 1)
        :ok
    end

    opts = if provider, do: Keyword.put(opts, :provider, provider), else: opts
    opts = if model, do: Keyword.put(opts, :model, model), else: opts
    opts = maybe_put_service_tier(opts, state)
    opts = maybe_put_session(opts, session_id)
    opts = maybe_put_request_profile(opts)
    opts = OptimalSystemAgent.Agent.SubagentCloudPolicy.request_opts(opts, state)

    # TEMP measurement instrumentation (OSA_CONTEXT_TRACE=1). No-op when unset.
    OptimalSystemAgent.Agent.Loop.ContextTrace.dump(session_id, messages, opts, mode: "stream")

    # Hand the watchdog atomic to the provider so it can reset the idle timer on
    # EVERY raw chunk it receives (before parsing), not only on the parsed events
    # this module's callback resets it on. Same atomic, same `:atomics.add/3`
    # reset the `:text_delta` arm uses — the provider just calls it from the wire
    # chunk point. A stream with any bytes flowing then never false-times-out.
    opts = Keyword.put(opts, :heartbeat, heartbeat)

    # Transport scaffolding (no-op unless WebSocket transport is enabled and
    # the provider supports it; SSE remains the default transport).
    _ = maybe_preconnect_transport(provider, opts)

    Process.put(:osa_stream_start_time, System.monotonic_time(:millisecond))

    # Run the stream in a linked task so we can kill it on idle timeout.
    # Uses FallbackChain for automatic provider switching on retryable errors.
    caller = self()

    stream_task =
      Task.async(fn ->
        res =
          initial = Providers.chat_stream(messages, callback, opts)

        result =
          maybe_retry_without_service_tier(initial, messages, opts, fn retry_messages,
                                                                       retry_opts ->
            Providers.chat_stream(retry_messages, callback, retry_opts)
          end)

        # One-shot repair-and-retry (see `Providers.HistorySanitizer`
        # moduledoc). `:tool_use_mismatch` / `:request_shape` are fatal at
        # `RetryClassifier`/`FallbackChain` — nothing below would ever retry
        # this on its own — and reusing the SAME live `callback` here is safe
        # because these categories are fatal at the FIRST attempt, before a
        # single byte streams to the user.
        result =
          maybe_repair_history_and_retry(result, messages, opts, fn retry_messages, retry_opts ->
            Providers.chat_stream(retry_messages, callback, retry_opts)
          end)

        case result do
          :ok ->
            # Callback-based streaming providers report the response through
            # `callback` and return `:ok` when the stream closes normally.
            # `Providers.chat_stream/3` documents exactly that contract.
            :ok

          {:error, reason} = error ->
            # Try fallback chain on retryable errors
            if OptimalSystemAgent.Providers.FallbackChain.retryable_error?(reason) do
              # Header-aware: honor a server-supplied Retry-After (parsed by
              # RetryClassifier off the original reason) before switching
              # providers, and surface it via the SAME {:provider_retry} UI
              # event the same-provider retry loop uses, so "Retrying in
              # Ns…" reflects the real server-requested wait instead of
              # silently switching providers with no delay at all.
              delay_ms =
                capped_retry_delay_ms(
                  OptimalSystemAgent.Providers.FallbackChain.retry_delay_ms(reason)
                )

              OptimalSystemAgent.Agent.TurnTrace.record_recovery(
                session_id,
                :provider_fallback,
                OptimalSystemAgent.Providers.Resilience.reason_to_string(reason)
              )

              Logger.warning(
                "[llm] Primary provider failed: #{inspect(reason)}, trying fallback chain" <>
                  if(delay_ms > 0, do: " (honoring #{delay_ms}ms retry-after)", else: "")
              )

              if delay_ms > 0 do
                Phoenix.PubSub.broadcast(
                  OptimalSystemAgent.PubSub,
                  "osa:session:#{session_id}",
                  {:osa_event,
                   %{
                     type: :provider_retry,
                     session_id: session_id,
                     attempt: 1,
                     max_attempts: 1,
                     delay_ms: delay_ms,
                     reason: OptimalSystemAgent.Providers.Resilience.reason_to_string(reason)
                   }}
                )

                Process.sleep(delay_ms)
              end

              case OptimalSystemAgent.Providers.FallbackChain.chat_stream_with_fallback(
                     messages,
                     callback,
                     opts
                   ) do
                {:ok, result, _provider} -> {:ok, result}
                fallback_error -> fallback_error
              end
            else
              error
            end
        end

        # Always notify the caller of the task's terminal result. On the success
        # path the {:llm_stream_done} message has already been enqueued by the
        # {:done} callback (before chat_stream returns), so the caller consumes
        # that first and treats this message as a no-op. On the failure path
        # where no {:done} callback ever fires (401, unknown provider, every
        # fallback failing), this is the ONLY signal the caller gets — without
        # it the caller would block on the 1h absolute timeout for an instant
        # failure.
        send(caller, {:llm_stream_task_result, res})
        res
      end)

    # Watchdog: polls heartbeat every 10s, kills if no progress for the idle timeout
    idle_timeout = request_idle_timeout_ms(opts, model)

    watchdog =
      spawn_link(fn -> watchdog_loop(heartbeat, stream_task, idle_timeout, session_id) end)

    # WS5 — hard-abort watcher: polls the shared cancel flag every 150ms and
    # pings this caller to kill the in-flight stream the moment the user
    # interrupts — instead of the stream running to the next ReAct iteration
    # boundary. Self-terminates once the stream task is dead.
    _canceller = spawn_link(fn -> cancel_watch_loop(session_id, stream_task, caller) end)

    # Wait for stream completion or idle timeout
    result =
      receive do
        {:llm_stream_done, stream_result} ->
          # Stream completed normally — clean up watchdog
          Process.unlink(watchdog)
          Process.exit(watchdog, :normal)
          # Wait for the task to finish (it should be done already).
          # Use shutdown instead of await — await raises an uncatchable :exit
          # on timeout which crashes the agent loop.
          Task.shutdown(stream_task, 5_000)
          {:ok, stream_result}

        {:llm_stream_cancelled} ->
          # WS5 hard abort: the user interrupted — kill the in-flight provider
          # stream NOW and hand back whatever text already streamed so
          # ReactLoop can persist it under an interrupt marker.
          Logger.info(
            "[stream] User interrupt — killing in-flight stream for session:#{session_id}"
          )

          Process.unlink(watchdog)
          Process.exit(watchdog, :normal)
          Task.shutdown(stream_task, :brutal_kill)
          flush_stream_messages()
          {:cancelled, %{content: partial_text(session_id)}}

        {:llm_stream_send_now} ->
          # Send-now: the user sent a message mid-generation. Kill the stream
          # like an interrupt and keep the partial text — but the turn is NOT
          # cancelled. `handle_result({:send_now, _})` commits the partial and
          # continues, so the very next iteration folds in the queued steer.
          Logger.info(
            "[stream] Send-now — pausing in-flight stream for session:#{session_id} to read a new message"
          )

          Process.unlink(watchdog)
          Process.exit(watchdog, :normal)
          Task.shutdown(stream_task, :brutal_kill)
          flush_stream_messages()
          {:send_now, %{content: partial_text(session_id)}}

        {:llm_stream_watchdog_abort, info} ->
          # The reasoning watchdog tripped mid-generation (see
          # `ReasoningWatchdog` / the `watchdog_observe/4` callback helper
          # above) — kill the stream NOW, like a user interrupt, but mark it
          # distinctly: `ReactLoop.handle_result/3` retries this SAME step
          # (thinking disabled, then escalated) instead of ending the turn.
          Logger.warning(
            "[stream] Reasoning watchdog abort for session:#{session_id}: #{info.cause}"
          )

          Process.unlink(watchdog)
          Process.exit(watchdog, :normal)
          Task.shutdown(stream_task, :brutal_kill)
          flush_stream_messages()

          {:watchdog_abort,
           %{content: partial_text(session_id), cause: info.cause, rule: info.rule}}

        {:llm_idle_timeout, elapsed_ms} ->
          # Watchdog detected idle connection — kill the stream.
          #
          # RETRYABLE, not terminal (Codex parity: the same idle condition is a
          # retryable turn error there). Brutal-killing the task destroys every
          # `Resilience`/`RetryClassifier` retry that was running INSIDE it, so
          # the retry decision has to be re-made one level up — which is why this
          # returns a STRUCTURED reason `{:idle_timeout, %{...}}` instead of a
          # bare string the caller can only render. `ReactLoop.handle_result/3`
          # matches on it to retry the turn.
          #
          # `partial` carries whatever assistant text streamed before the silence
          # so the caller can own the already-executed tool_use ids in a real
          # assistant message when it commits their results to history.
          Logger.warning(
            "[stream] Idle timeout after #{div(elapsed_ms, 1000)}s of silence — killing stream for session:#{session_id}"
          )

          Task.shutdown(stream_task, :brutal_kill)
          # Drop the {:done}/task-result messages a dying stream may already have
          # enqueued so they cannot leak into the Loop mailbox as stale infos.
          flush_stream_messages()

          {:error,
           {:idle_timeout,
            %{
              elapsed_ms: elapsed_ms,
              partial: partial_text(session_id),
              message:
                "LLM stream went silent for #{div(elapsed_ms, 1000)}s — connection likely dropped"
            }}}

        {:llm_stream_task_result, {:error, _} = err} ->
          # The stream task terminated with an error WITHOUT ever firing the
          # {:done} callback (e.g. 401, unknown provider, all fallbacks failed).
          # Fail fast instead of blocking on the 1h absolute timeout.
          Process.unlink(watchdog)
          Process.exit(watchdog, :normal)
          Task.shutdown(stream_task, 5_000)
          err

        {:llm_stream_task_result, {:ok, _}} ->
          # Success terminal result. The {:done} callback already sent
          # {:llm_stream_done} which is handled above; if we somehow observe
          # this first, wait for the stream_done message for the real result.
          receive do
            {:llm_stream_done, stream_result} ->
              Process.unlink(watchdog)
              Process.exit(watchdog, :normal)
              Task.shutdown(stream_task, 5_000)
              {:ok, stream_result}
          after
            5_000 ->
              Process.unlink(watchdog)
              Process.exit(watchdog, :normal)
              Task.shutdown(stream_task, 5_000)
              {:error, "LLM stream completed without a done signal"}
          end
      after
        # Absolute safety net: 1 hour. Should never fire for legitimate work.
        3_600_000 ->
          Logger.error("[stream] Absolute timeout (1h) hit for session:#{session_id}")
          Process.unlink(watchdog)
          Process.exit(watchdog, :normal)
          Task.shutdown(stream_task, :brutal_kill)
          {:error, "LLM stream exceeded 1 hour absolute limit"}
      end

    # WS5 — drain a stale watcher ping that raced the stream's own termination
    # so it can never leak into the Loop process mailbox as an unexpected info.
    receive do
      {:llm_stream_cancelled} -> :ok
      {:llm_stream_send_now} -> :ok
      {:llm_stream_watchdog_abort, _} -> :ok
    after
      0 -> :ok
    end

    # Flush any coalesced deltas (covers cancel/timeout/error exits too) and
    # retire the coalescer process before returning.
    DeltaCoalescer.stop(coalescer)

    # Record connection reuse for the transport pool (scaffolding; no-op when
    # the WebSocket transport is disabled).
    _ = maybe_release_transport(provider, opts)

    # Record provider telemetry
    stream_duration =
      System.monotonic_time(:millisecond) -
        (Process.get(:osa_stream_start_time) || System.monotonic_time(:millisecond))

    try do
      success = match?({:ok, _}, result)

      OptimalSystemAgent.Telemetry.Metrics.record_provider(
        provider || :unknown,
        stream_duration,
        success
      )

      OptimalSystemAgent.Telemetry.Metrics.record_turn()
    rescue
      _ -> :ok
    catch
      :exit, _ -> :ok
    end

    result
  rescue
    e ->
      Logger.error("[stream] Exception in llm_chat_stream: #{inspect(e)}")
      {:error, "Stream error: #{inspect(e)}"}
  end

  # WS5 — cancel watcher: poll the shared cancel-flag table; ping the stream
  # owner the moment the flag appears while the stream is still running.
  defp cancel_watch_loop(session_id, stream_task, owner) do
    Process.sleep(150)

    cancelled? =
      try do
        match?([{^session_id, true}], :ets.lookup(:osa_cancel_flags, session_id))
      rescue
        ArgumentError -> false
      end

    # Send-now: the user sent a message that must be read now. Cut the stream
    # like an interrupt — the partial text is preserved and committed — so the
    # model is not left finishing a plan the user just redirected. Unlike a
    # cancel this does NOT end the turn: the next iteration folds in the steer.
    send_now? = OptimalSystemAgent.Agent.Loop.SendNow.yield?(session_id)

    cond do
      not Process.alive?(stream_task.pid) -> :ok
      cancelled? -> send(owner, {:llm_stream_cancelled})
      send_now? -> send(owner, {:llm_stream_send_now})
      true -> cancel_watch_loop(session_id, stream_task, owner)
    end
  end

  # Partial streamed text accumulated by the text_delta callback (reverse
  # iodata rows in :osa_stream_partial), joined for interrupt persistence.
  defp maybe_preconnect_transport(provider, opts) do
    OptimalSystemAgent.Providers.Transport.preconnect(provider, opts)
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp maybe_release_transport(provider, opts) do
    OptimalSystemAgent.Providers.Transport.release(provider, opts)
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp partial_text(session_id) do
    case :ets.lookup(:osa_stream_partial, session_id) do
      [{^session_id, acc}] when is_list(acc) ->
        acc |> Enum.reverse() |> IO.iodata_to_binary()

      _ ->
        ""
    end
  rescue
    ArgumentError -> ""
  end

  # After a hard abort, drop any {:done}/task-result messages the dying stream
  # already enqueued, so they never reach the Loop mailbox as stale infos.
  defp flush_stream_messages do
    receive do
      {:llm_stream_done, _} -> flush_stream_messages()
      {:llm_stream_task_result, _} -> flush_stream_messages()
    after
      0 -> :ok
    end
  end

  # Watchdog process: polls heartbeat counter every 10s.
  # If the counter hasn't changed for `timeout_ms`, sends idle timeout signal.
  defp watchdog_loop(heartbeat, stream_task, timeout_ms, session_id) do
    poll_interval = 10_000
    last_count = :atomics.get(heartbeat, 1)
    watchdog_poll(heartbeat, stream_task, timeout_ms, session_id, poll_interval, last_count, 0)
  end

  defp watchdog_poll(
         heartbeat,
         stream_task,
         timeout_ms,
         session_id,
         poll_interval,
         last_count,
         idle_ms
       ) do
    Process.sleep(poll_interval)

    # Check if stream task is still alive
    unless Process.alive?(stream_task.pid) do
      # Stream finished — watchdog can exit
      :ok
    else
      current_count = :atomics.get(heartbeat, 1)

      if current_count == last_count do
        # No progress — accumulate idle time
        new_idle = idle_ms + poll_interval

        if new_idle >= timeout_ms do
          # Idle timeout exceeded — notify caller
          Logger.warning(
            "[watchdog] No stream activity for #{div(new_idle, 1000)}s — session:#{session_id}"
          )

          send(stream_task.owner, {:llm_idle_timeout, new_idle})
        else
          watchdog_poll(
            heartbeat,
            stream_task,
            timeout_ms,
            session_id,
            poll_interval,
            last_count,
            new_idle
          )
        end
      else
        # Progress detected — reset idle counter
        watchdog_poll(
          heartbeat,
          stream_task,
          timeout_ms,
          session_id,
          poll_interval,
          current_count,
          0
        )
      end
    end
  end

  @doc "Resolve thinking config based on provider, model, effort level, and application config."
  def thinking_config(state) do
    {config, _source} = thinking_decision(state)
    config
  end

  @doc """
  The thinking config for this turn AND the rule that produced it.

  `{config_or_nil, source}` where source is one of `:adaptive`, `:budget`,
  `:model_has_none`, `:disabled_by_config`, `:fast_mode`, `:not_anthropic`.

  Split out from `thinking_config/1` for the same reason
  `Ollama.reasoning_decision/2` was: a capability that can be silently off needs
  something able to state what it is and why. `Observability.current_reasoning/1`
  reads this so `turn_start` / `turn_end` carry it next to `effort`.
  """
  @spec thinking_decision(map()) :: {map() | nil, atom()}
  def thinking_decision(%{provider: provider} = state) do
    alias OptimalSystemAgent.Agent.Effort

    enabled = Application.get_env(:optimal_system_agent, :thinking_enabled, true)

    # Resolve the provider OF THIS REQUEST, then decide.
    #
    # This used to read `provider in [:anthropic, nil] and is_anthropic_provider?()`,
    # and the second conjunct is a global-state read inside a per-request
    # decision: `is_anthropic_provider?/0` asks what the DEFAULT provider is.
    # A user whose default is `:ollama` but who routes a turn to `:anthropic`
    # — a `/model` switch, a fallback-chain hop, a delegate with its own
    # provider — passed the correct `state.provider` check and was still denied
    # thinking, silently, for the whole session.
    #
    # `nil` still consults the default, and must: nil means the caller did not
    # say, so the default provider IS the answer to "which provider is this?".
    # Same rule as `openai_compat.deepseek_endpoint?(nil)` — an unknown does not
    # silently disable a capability, it falls back to what is actually configured.
    resolved_provider = provider || default_provider()

    if enabled and not Effort.fast_mode?() and resolved_provider == :anthropic do
      alias OptimalSystemAgent.Providers.AnthropicModels

      model =
        state.model ||
          Application.get_env(
            :optimal_system_agent,
            :anthropic_model,
            AnthropicModels.default_model()
          )

      # Which thinking dialect the model speaks is a MODEL FACT, not an effort
      # decision. Anthropic removed the fixed thinking budget on the Claude 5
      # family (and Opus 4.7/4.8): sending
      # `{type: "enabled", budget_tokens: N}` to claude-opus-5 / claude-sonnet-5
      # / claude-fable-5 is a hard 400, not a degraded response — so the old
      # "opus gets adaptive, everything else gets a budget" heuristic broke
      # extended thinking outright on every current model except Haiku.
      # Depth on adaptive models is steered by `output_config.effort`
      # (Agent.Effort), not by a token count.
      case AnthropicModels.thinking_mode(model) do
        :adaptive -> {%{type: "adaptive"}, :adaptive}
        :budget -> {%{type: "enabled", budget_tokens: Effort.thinking_budget()}, :budget}
        :none -> {nil, :model_has_none}
      end
    else
      cond do
        resolved_provider != :anthropic -> {nil, :not_anthropic}
        not enabled -> {nil, :disabled_by_config}
        true -> {nil, :fast_mode}
      end
    end
  end

  @doc "The configured default provider — the answer for a request that names none."
  def default_provider do
    Application.get_env(:optimal_system_agent, :default_provider, :ollama)
  end

  @doc """
  Returns true when the configured DEFAULT provider is Anthropic.

  Note this is a question about configuration, not about a request. It must not
  gate a per-request decision — see `thinking_config/1`, where it did.
  """
  def is_anthropic_provider? do
    default_provider() == :anthropic
  end

  @doc "Returns the configured LLM temperature."
  def temperature, do: Application.get_env(:optimal_system_agent, :temperature, 0.7)

  # ── Log sanitization (Bug 17) ─────────────────────────────────────────────
  # Strip system-prompt content from any message list before it touches a
  # Logger call.  The messages are sent to the LLM unchanged — only the copy
  # that appears in log output is redacted.
  #
  # Rules:
  #   - Messages with role "system" (atom or string key) have their content
  #     replaced with the literal string "[REDACTED: system prompt]".
  #   - All other messages are returned as-is.
  #   - Any non-map element is passed through unchanged (defensive).
  @spec sanitize_for_log(list()) :: list()
  defp sanitize_for_log(messages) when is_list(messages) do
    Enum.map(messages, fn
      # Atom-key map with role: "system"
      %{role: "system"} = msg ->
        %{msg | content: "[REDACTED: system prompt]"}

      # String-key map with "role" => "system" (decoded JSON / checkpoint restore)
      %{"role" => "system"} = msg ->
        %{msg | "content" => "[REDACTED: system prompt]"}

      # All other messages — pass through unchanged
      msg ->
        msg
    end)
  end

  defp sanitize_for_log(other), do: other
end
