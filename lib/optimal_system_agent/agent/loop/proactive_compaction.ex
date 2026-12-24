defmodule OptimalSystemAgent.Agent.Loop.ProactiveCompaction do
  @moduledoc """
  Proactive context compaction — summarize BEFORE the context window fills.

  OSA already has a *reactive* recovery path in
  `OptimalSystemAgent.Agent.Loop.ContextCollapse` that fires only after the
  provider returns a 413 / context-overflow error and withholds the largest
  tool results one attempt at a time.

  This module adds the complementary *proactive* layer: it watches context
  utilization on every iteration and, once the estimated token count crosses
  the Claude Code-style reserve threshold (`CompactionThresholds.compact_at/1`
  — window minus output reserve minus a 13k buffer, NOT a fixed 0.75×window
  fraction), it rewrites the message history — folding older turns into a
  structured high-recall
  summary that is explicitly instructed to PRESERVE architectural decisions,
  unresolved bugs, and open todos while DROPPING redundant tool spam. The most
  recent N turns are kept verbatim so in-flight reasoning is never lost.

  Compacting early (rather than only on overflow) keeps the working window lean,
  avoids paying for retries, and preserves signal that the blunt reactive
  withholding would otherwise discard.

  ## Configuration

      config :optimal_system_agent,
        proactive_compaction_enabled: true,
        proactive_compaction_keep_turns: 4,
        proactive_compaction_min_older_tokens: 400,
        compaction_summary_max_tokens: 8_192,
        # Token-budgeted recent tail (used instead of `keep_turns` above
        # whenever `compact/5` is given a resolvable `:context_window`):
        proactive_compaction_recent_token_share: 0.15,
        proactive_compaction_recent_tokens: nil

  Thresholds come from `OptimalSystemAgent.Agent.Loop.CompactionThresholds`
  (CC reserve math). After 3 consecutive summarization failures a circuit
  breaker opens and auto-compact is disabled for that session — but only for
  `:proactive_compaction_breaker_probation_ms` (default 5 minutes), after which
  one trial attempt is let through. A success closes the breaker; a failed
  trial starts a fresh window. The breaker is keyed per session (per calling
  process when there is no session id), never globally.

  Uses the same token estimator the loop uses
  (`OptimalSystemAgent.Agent.Compactor.estimate_tokens/1`).
  """
  require Logger

  alias OptimalSystemAgent.Agent.ContextEngine.Router, as: Compactor
  alias OptimalSystemAgent.Agent.CompactRestore
  alias OptimalSystemAgent.Agent.CompactionEvents
  alias OptimalSystemAgent.Agent.CompactionSafety
  alias OptimalSystemAgent.Agent.Loop.CompactionThresholds
  alias OptimalSystemAgent.Agent.Loop.CompactionReload
  # NOTE: `Compactor` above is aliased to `ContextEngine.Router`, so the real
  # `Agent.Compactor` (which owns the bounded summarizer call) needs its own
  # name here. Provider calls now go through `AgentCompactor.bounded_chat/2`
  # rather than `Providers.Registry.chat/2` directly, so they carry a timeout.
  alias OptimalSystemAgent.Agent.Compactor, as: AgentCompactor
  alias OptimalSystemAgent.Agent.Loop.ContextReduce
  alias OptimalSystemAgent.Memory.Flush
  alias OptimalSystemAgent.Events.Bus

  @default_keep_turns 4
  @default_min_older_tokens 400
  @max_consecutive_failures 3
  @summary_retries 2
  @default_restore_max_tokens 4_000
  @min_summary_length 200

  # Token budget for the verbatim "recent" tail kept after a fold - see
  # `split_recent/2` and `recent_token_budget/1`. A configurable SHARE of the
  # operative window, not a fixed turn count: a fixed count let a handful of
  # tool-heavy turns smuggle tens of thousands of tokens of "kept verbatim"
  # history past a fold (MEASURED: 4 turns / 61 messages landed the fold at
  # 31.8% of a 200k operative window - nowhere near the reserve math's own
  # target of getting back under the warning band).
  @default_recent_token_share 0.15
  @min_recent_budget_tokens 3_000

  # Absolute cap on that share. On a 200k window 15% is 30k and the cap does
  # not bind; on a 1M window 15% would keep ~157k of history verbatim, so a
  # fold at ~891k would land near 200k instead of starting the next stretch
  # of work from a small context. With the cap, a fold lands at roughly
  # overhead (system prompt + tool schemas) + summary + restore + 40k.
  @max_recent_budget_tokens 40_000

  # Largest history slice ONE summarizer call is given. A full 1M window folds
  # ~850k tokens of older turns; in one call that is a request most
  # summarizer models cannot take and none can answer inside the 90s
  # summarizer bound. Above this, older turns are summarized in segments
  # (concurrently) and the segment summaries are merged in a final call.
  @single_call_max_tokens 80_000
  @segment_summary_max_tokens 2_048
  @segment_concurrency 4

  # Inside the kept `recent` tail, stale tool-result CONTENT is cleared
  # (`Agent.Loop.ContextReduce.clear_stale_tool_results/2`) everywhere except
  # the last this-many turns - mirrors "the last couple of turns" from the
  # build plan. The tool CALL that produced a cleared result, and the result
  # message itself, both survive; only the result's payload is stubbed, with
  # a handle (`expand_output`/`file_read`) to the persisted full text.
  @stale_tool_keep_turns 2

  # Section headers the folded summary MUST retain (subset of the CC 9-section
  # contract). A summary missing these — or below @min_summary_length — has lost
  # signal; reject and retry with a stricter prompt before spending a
  # circuit-breaker failure.
  @required_summary_sections ["Primary Request", "Pending Tasks", "Current Work"]

  @stricter_instructions "STRICT: your previous summary was REJECTED as incomplete. You MUST include ALL 9 numbered sections with their exact headers (1. Primary Request and Intent, 2. Key Technical Concepts, 3. Files and Code Sections, 4. Errors and fixes, 5. Problem Solving, 6. All user messages, 7. Pending Tasks, 8. Current Work, 9. Optional Next Step). Do NOT omit Pending Tasks or Current Work. Preserve every open todo, unresolved error, file path, and function signature."

  # Ported from Claude Code `services/compact/prompt.ts` (BASE_COMPACT_PROMPT).
  # The <analysis> block is a drafting scratchpad that strip_analysis/1 removes
  # before the summary reaches context.
  @compact_prompt """
  Your task is to create a detailed summary of the conversation so far, paying close attention to the user's explicit requests and your previous actions.
  This summary should be thorough in capturing technical details, code patterns, and architectural decisions that would be essential for continuing development work without losing context.

  Before providing your final summary, wrap your analysis in <analysis> tags to organize your thoughts and ensure you've covered all necessary points. In your analysis process:

  1. Chronologically analyze each message and section of the conversation. For each section thoroughly identify:
     - The user's explicit requests and intents
     - Your approach to addressing the user's requests
     - Key decisions, technical concepts and code patterns
     - Specific details like file names, full code snippets, function signatures, file edits
     - Errors that you ran into and how you fixed them
     - Pay special attention to specific user feedback that you received, especially if the user told you to do something differently.
  2. Double-check for technical accuracy and completeness, addressing each required element thoroughly.

  Your summary should include the following sections:

  1. Primary Request and Intent: Capture all of the user's explicit requests and intents in detail
  2. Key Technical Concepts: List all important technical concepts, technologies, and frameworks discussed.
  3. Files and Code Sections: Enumerate specific files and code sections examined, modified, or created. Pay special attention to the most recent messages and include full code snippets where applicable and include a summary of why this file read or edit is important.
  4. Errors and fixes: List all errors that you ran into, and how you fixed them. Pay special attention to specific user feedback that you received.
  5. Problem Solving: Document problems solved and any ongoing troubleshooting efforts.
  6. All user messages: List ALL user messages that are not tool results. These are critical for understanding the users' feedback and changing intent.
  7. Pending Tasks: Outline any pending tasks that you have explicitly been asked to work on.
  8. Current Work: Describe in detail precisely what was being worked on immediately before this summary request, paying special attention to the most recent messages from both user and assistant. Include file names and code snippets where applicable.
  9. Optional Next Step: List the next step that you will take that is related to the most recent work you were doing. IMPORTANT: ensure that this step is DIRECTLY in line with the user's most recent explicit requests, and the task you were working on immediately before this summary request. If there is a next step, include direct quotes from the most recent conversation showing exactly what task you were working on and where you left off.

  Structure your output as an <analysis> block followed by a <summary> block containing the 9 numbered sections above.

  Respond with TEXT ONLY. Do NOT call any tools.

  CONVERSATION TO SUMMARIZE:
  %MESSAGES%
  """

  @doc """
  Return `true` when the state's estimated token usage exceeds the compaction
  threshold for the given `context_window`.

  Mirrors `Telemetry.emit_context_pressure/1`: prefers the provider-reported
  `last_input_tokens` when available, otherwise falls back to the word-count
  heuristic in `Compactor.estimate_tokens/1`.
  """
  @spec should_compact?(map(), non_neg_integer()) :: boolean()
  def should_compact?(_state, context_window)
      when not is_integer(context_window) or context_window <= 0,
      do: false

  def should_compact?(state, context_window) do
    if enabled?() and not breaker_open?(session_of(state)) do
      estimated_tokens(state) >= CompactionThresholds.compact_at(context_window, model_of(state))
    else
      false
    end
  rescue
    e ->
      Logger.debug("[proactive_compaction] should_compact? failed: #{inspect(e)}")
      false
  end

  @doc """
  True when usage sits inside the context-low warning band — at/above
  `CompactionThresholds.warn_at/1` but below the auto-compact threshold.
  The cheap standalone microcompact pass (truncate stale tool results, no
  LLM call) runs here to delay full compaction.
  """
  @spec should_microcompact?(map(), term()) :: boolean()
  def should_microcompact?(_state, context_window)
      when not is_integer(context_window) or context_window <= 0,
      do: false

  def should_microcompact?(state, context_window) do
    if enabled?() do
      tokens = estimated_tokens(state)
      model = model_of(state)

      tokens >= CompactionThresholds.warn_at(context_window, model) and
        tokens < CompactionThresholds.compact_at(context_window, model)
    else
      false
    end
  rescue
    _ -> false
  end

  # ── Background precomputed compaction (SP-8 / opencode parity) ──────────
  #
  # Compaction used to be a blocking LLM round trip inside `do_iteration`:
  # the turn froze for the summarizer's full latency right when the context
  # crossed `compact_at`. Instead, once usage crosses a high-water mark
  # (`:compaction_precompute_ratio`, default 70% of `compact_at`), the
  # summarizer starts in the background. When the threshold is actually
  # crossed, the next iteration applies the ready candidate in microseconds
  # (new messages appended while it ran are kept verbatim on the tail).
  #
  # Failure budget: after `:compaction_precompute_max_failures` (default 2)
  # failed background summaries, precompute stops trying for that session
  # until a successful compaction resets it; the synchronous path still works.

  @default_precompute_ratio 0.70
  @default_precompute_max_failures 2
  @default_precompute_ttl_ms 10 * 60_000
  @precompute_table :osa_compaction_precompute

  @doc "Token count at which background precompute starts for `cw`."
  @spec precompute_at(pos_integer(), String.t() | nil) :: non_neg_integer()
  def precompute_at(cw, model \\ nil) when is_integer(cw) and cw > 0 do
    trunc(CompactionThresholds.compact_at(cw, model) * precompute_ratio())
  end

  @doc """
  True when usage has crossed the precompute high-water mark (but is still
  below `compact_at`) and no candidate/in-flight summary exists for the session.
  """
  @spec should_precompute?(map(), non_neg_integer()) :: boolean()
  def should_precompute?(_state, cw) when not is_integer(cw) or cw <= 0, do: false

  def should_precompute?(state, cw) do
    if enabled?() and precompute_enabled?() and not breaker_open?(session_of(state)) do
      tokens = estimated_tokens(state)
      model = model_of(state)
      compact_at = CompactionThresholds.compact_at(cw, model)

      tokens >= precompute_at(cw, model) and tokens < compact_at and
        not precompute_inflight?(session_of(state)) and
        not candidate_present?(session_of(state)) and
        precompute_failures(session_of(state)) < max_precompute_failures()
    else
      false
    end
  rescue
    _ -> false
  end

  @doc """
  Start a background precompute for `state`'s messages. Returns `:ok` when a
  task was started, `:skipped` otherwise. Never blocks.
  """
  @spec start_precompute_async(map(), keyword()) :: :ok | :skipped
  def start_precompute_async(state, opts \\ []) do
    sid = session_of(state)

    if precompute_inflight?(sid) or candidate_present?(sid) or
         precompute_failures(sid) >= max_precompute_failures() do
      :skipped
    else
      key = precompute_id(sid)
      ensure_precompute_table()
      :ets.insert(@precompute_table, {{:inflight, key}, System.monotonic_time(:millisecond)})

      messages = Map.get(state, :messages, [])
      known_tokens = Map.get(state, :last_input_tokens, 0)
      context_window = Keyword.get(opts, :context_window, :unknown)

      run = fn ->
        started = System.monotonic_time(:millisecond)

        try do
          fold_opts = [
            context_window: context_window,
            known_tokens: known_tokens,
            announce: false
          ]

          case build_fold(messages, sid, nil, fold_opts) do
            {:ok, fold} ->
              candidate = %{
                prefix_hash: prefix_hash(messages, length(messages)),
                source_count: length(messages),
                compacted: fold.compacted,
                tokens_before: fold.total_before,
                tokens_after: fold.after_tokens,
                overhead: fold.overhead,
                kept: fold.kept,
                build_ms: System.monotonic_time(:millisecond) - started,
                created_at: System.monotonic_time(:millisecond)
              }

              ensure_precompute_table()
              :ets.insert(@precompute_table, {{:candidate, key}, candidate})
              reset_precompute_failures(sid)
              :ok

            {:error, reason, _started_at} ->
              failures = record_precompute_failure(sid)

              Logger.warning(
                "[proactive_compaction] background precompute failed " <>
                  "(#{failures}/#{max_precompute_failures()}): #{inspect(reason)}"
              )

              :error

            :noop ->
              :ok
          end
        rescue
          e ->
            record_precompute_failure(sid)
            Logger.debug("[proactive_compaction] precompute crashed: #{inspect(e)}")
            :error
        after
          safe_delete_precompute({:inflight, key})
        end
      end

      case Process.whereis(OptimalSystemAgent.TaskSupervisor) do
        pid when is_pid(pid) ->
          Task.Supervisor.start_child(OptimalSystemAgent.TaskSupervisor, run)

        _ ->
          spawn(run)
      end

      :ok
    end
  end

  @doc """
  Take the precomputed candidate for `state` if one is ready and still valid.

  Returns `{:ok, %{messages, changed?, tokens_before, tokens_after, overhead,
  build_ms}}` or `:miss` (no candidate, expired, or the message prefix changed
  since it was built — in which case the caller falls back to a synchronous
  compaction). Applies the compaction side effects (events, hooks, epoch bump)
  only on a real apply.
  """
  @spec take_precomputed(map()) :: {:ok, map()} | :miss
  def take_precomputed(state) do
    sid = session_of(state)
    key = precompute_id(sid)

    case lookup_candidate(key) do
      nil ->
        :miss

      candidate ->
        safe_delete_precompute({:candidate, key})
        messages = Map.get(state, :messages, [])

        cond do
          expired?(candidate) ->
            :miss

          not valid_candidate?(candidate, messages) ->
            :miss

          true ->
            new_messages = candidate.compacted ++ Enum.drop(messages, candidate.source_count)
            changed? = new_messages != messages

            if changed? do
              apply_precomputed_side_effects(
                sid,
                candidate,
                length(messages),
                length(new_messages)
              )
            end

            {:ok,
             %{
               messages: new_messages,
               changed?: changed?,
               tokens_before: candidate.tokens_before,
               tokens_after: candidate.tokens_after,
               overhead: candidate.overhead,
               build_ms: candidate.build_ms
             }}
        end
    end
  end

  @doc """
  Memory-flush hook — `Memory.Flush.hook_contract/0`'s `:before_compaction`.

  Harvests durable notes (root causes, decisions, constraints) into long-term
  memory *while the evidence is still in the context window*, i.e. before a
  compaction folds those turns into a lossy summary. Runs at most once per
  compaction cycle; `Memory.Flush` owns the latch, so calling this on every
  loop iteration in the band is safe and cheap.

  `Flush.flush_at/1` is clamped to `max(warn_at, compact_at - margin)`, so the
  flush band is always a sub-band of the microcompact band — which is why this
  is invoked from exactly where `should_microcompact?/2` is consumed. Returns
  `state` unchanged; it is a side-effecting pass-through so the call site stays
  a single expression.

  Never raises: memory is a nicety, a wedged or missing memory backend must not
  take down a turn.
  """
  @spec maybe_flush(map(), term()) :: map()
  def maybe_flush(state, context_window) do
    if Flush.should_flush?(state, context_window) do
      Flush.run(state.messages, session_id: state.session_id)
    end

    state
  rescue
    e ->
      Logger.debug("[proactive_compaction] memory flush failed: #{inspect(e)}")
      state
  end

  @doc """
  Compact a message list by summarizing older turns into a structured,
  summary message, keeping a token-budgeted, turn-aware
  recent tail verbatim.

  On success the compacted list is:

      [compact-boundary summary | post-compaction restore (files/tasks) | recent verbatim]

  Returns the (possibly unchanged) message list. On any summarization failure
  the original list is returned untouched (and a failure is recorded toward the
  circuit breaker) so callers can safely fall through to the reactive
  `ContextCollapse` path without breaking the turn.

  `trigger` labels the announcement the user sees. It defaults to `:auto`
  because this function's *unlabelled* callers are the automatic ones
  (`ReactLoop`'s threshold branch); only `/compact` passes `:manual`. It used
  to be hardcoded to `:manual` for BOTH, so an automatic compaction announced
  itself as something the user had asked for — which is precisely the
  distinction someone asking "shouldn't it just compact automatically?" needs
  to be able to see.

  ## Options

    * `:context_window` - the model's real window, in the same shape
      `Agent.Compactor.resolve_window/1` accepts (`{:ok, tokens}`, a bare
      integer, or `:unknown`/omitted). Drives the recent-tail BUDGET (see
      `split_recent/2`); with no resolvable window the tail falls back to the
      fixed-turn-count split (`:proactive_compaction_keep_turns`).
    * `:known_tokens` - a REAL, provider-reported input-token count for
      `messages` (typically `state.last_input_tokens`). Threaded into
      `Agent.Compactor.total_and_overhead/2` so the `tokens_before`/
      `tokens_after` this function reports - and the `/compact` notice and
      `CompactionEvents` built from them - are the TOTAL the next request
      will actually carry (system prompt + tool schemas included), not just
      the folded message slice. Omitting this does not break anything; it
      just means the reported totals fall back to the message-only estimate,
      same as before this option existed.
  """
  @spec compact([map()], String.t() | nil, String.t() | nil, atom(), keyword()) :: [map()]
  def compact(messages, session_id \\ nil, instructions \\ nil, trigger \\ :auto, opts \\ [])

  def compact(messages, session_id, instructions, trigger, opts)
      when is_list(messages) and is_list(opts) do
    {older, recent} = split_recent(messages, Keyword.get(opts, :context_window))
    older_tokens = Compactor.estimate_tokens(older)

    # The WHOLE conversation, which is the only thing "before" can honestly mean
    # when "after" is also the whole conversation - and, since `:known_tokens`
    # was added, the TOTAL the next request will carry, not just what the
    # message list alone accounts for. See `Agent.Compactor.total_and_overhead/2`.
    #
    # `older_tokens` measures the fold's INPUT — the turns being summarized —
    # and it is the right number for the "is this worth an LLM round-trip?"
    # test below, which is a question about the fold. `total_before` (and
    # `after_tokens` below) must instead answer "what will the next request
    # actually send", so they stay overhead-inclusive throughout.
    #
    # REPORTED LIVE on grok-4.6, three consecutive runs (pre-overhead-fix,
    # message-only estimate on both sides):
    #
    #     ✓ Compacted ~135.4k → ~6.7k tokens (976 messages folded)
    #     ✓ Compacted ~4.1k → ~7.8k tokens (tool output pruned in place)
    #     ✓ Compacted ~7.8k → ~7.5k tokens (1 messages folded)
    #
    # Run 1 ends at 6.7k and run 2 begins at 4.1k with nothing in between that
    # could remove 2.6k: 6.7k was the whole conversation, 4.1k was only the
    # older slice of that same conversation. And run 2 "growing" 4.1k → 7.8k was
    # the same mismatch at its most misleading — `recent`, counted on the right
    # side and not the left, is most of a small conversation. The apparent
    # growth was an artefact of the measurement, but a REAL net growth is also
    # reachable here (the two injections below are appended on success alone),
    # so both the accounting and the floor are fixed together.
    #
    # SEPARATELY measured live on deepseek-v4.1-flash (200k operative window):
    # the `/compact` notice announced "89.4k -> 25.2k tokens" - both message-only
    # estimates - the meter read 12.6% immediately after, and the very next LLM
    # call reported 61,667 REAL input tokens (31.8%): a 36.5k-token system
    # prompt + tool-schema overhead that was always part of the request and was
    # simply never counted on either side of the fold. `overhead` below is that
    # gap, held constant across the pass.
    {total_before, overhead} =
      AgentCompactor.total_and_overhead(messages, Keyword.get(opts, :known_tokens))

    cond do
      older == [] ->
        messages

      older_tokens < min_older_tokens() ->
        # Not worth an LLM round-trip; leave history as-is.
        messages

      true ->
        fire_compact_hook(:pre_compact, %{
          phase: :pre,
          strategy: :proactive,
          tokens_before: total_before
        })

        # Announce BEFORE the summarizer call, not after. This path blocks the
        # turn for as long as the provider takes (bounded at 90-120s, and it
        # regularly runs into the tens of seconds); emitting only on completion
        # is what made the TUI freeze with no explanation.
        started_at = System.monotonic_time(:millisecond)
        CompactionEvents.started(session_id, trigger, total_before)

        # Same process-dictionary stash `Compactor.run_pipeline/6` sets, for the
        # same reason and now for a second consumer: `Compactor.bounded_chat/2`
        # reads it to attribute the summarizer's token spend to this session
        # (`Accounting.stage_side_spend/3`). Without it this path's LLM calls
        # are billed to nobody — which is exactly what they were before.
        prior_compact_sid = Process.get(:osa_compact_session_id)
        if is_binary(session_id), do: Process.put(:osa_compact_session_id, session_id)

        result = summarize_with_retries(older, @summary_retries, instructions)

        restore_compact_session_id(prior_compact_sid)

        case result do
          {:ok, summary} ->
            reset_failures(session_id)

            # `Memory.Flush.hook_contract/0`'s `:after_compaction`. History has
            # just been folded, so open the next flush cycle — otherwise the
            # once-per-cycle latch stays claimed and the agent never flushes
            # again for the rest of the session.
            Flush.reset_cycle(session_id)

            fold =
              assemble_compacted(
                messages,
                older,
                recent,
                summary,
                session_id,
                total_before,
                overhead
              )

            # `session_id` is additive (no existing consumer read it) — it is
            # what lets a `:post_compact` handler flush THIS session's
            # buffered state (e.g. `Learning.DoubleLoop`'s pain-event
            # consolidation) instead of guessing which session just compacted.
            fire_compact_hook(:post_compact, %{
              phase: :post,
              strategy: :proactive,
              session_id: session_id,
              tokens_before: total_before,
              tokens_after: fold.after_tokens,
              tokens_saved: total_before - fold.after_tokens
            })

            emit_event(
              length(messages),
              length(fold.compacted),
              total_before,
              fold.after_tokens
            )

            CompactionEvents.completed(session_id,
              tokens_before: total_before,
              tokens_after: fold.after_tokens,
              messages_before: length(messages),
              messages_after: length(fold.compacted),
              duration_ms: System.monotonic_time(:millisecond) - started_at
            )

            if fold.kept != :declined do
              Logger.info(
                "[proactive_compaction] folded #{length(older)} older messages into 1 summary " <>
                  "(~#{total_before} → ~#{fold.after_tokens} tokens; " <>
                  "kept #{length(recent)} recent verbatim, injections=#{fold.kept})"
              )
            end

            fold.compacted

          {:error, reason} ->
            # The running indicator must not just vanish — a disappearing
            # spinner reads as success. Say the history is untouched.
            CompactionEvents.failed(
              session_id,
              reason,
              System.monotonic_time(:millisecond) - started_at
            )

            failures = record_failure(session_id)

            if failures >= @max_consecutive_failures do
              Logger.warning(
                "[proactive_compaction] summary failed #{failures}x consecutively — " <>
                  "circuit breaker OPEN, auto-compact disabled until a success: #{inspect(reason)}"
              )
            else
              Logger.warning(
                "[proactive_compaction] summary failed, keeping history: #{inspect(reason)}"
              )
            end

            messages
        end
    end
  end

  def compact(messages, _session_id, _instructions, _trigger, _opts), do: messages

  # Assemble the post-summary message list: boundary summary + restore +
  # in-flight reminder + reload manifest + recent tail, guarded so a fold that
  # cannot reduce is declined. Shared by the synchronous path and the
  # background precompute candidate builder.
  defp assemble_compacted(messages, older, recent, summary, session_id, total_before, overhead) do
    # Mechanical, zero-LLM-call shrink of the kept-verbatim tail itself
    # (build-plan item 2): stale tool-result CONTENT - everywhere in `recent`
    # except the last `@stale_tool_keep_turns` turns - is replaced with a
    # one-line stub carrying a handle (`expand_output`/`file_read`) to the
    # full output. `batch_size: 1` (opencode's cache-safety gate, normally 5):
    # this module's caller just rewrote the head of history with a fresh
    # summary, so the cached prefix is already broken for this pass.
    recent =
      recent
      |> ContextReduce.clear_stale_tool_results(
        keep_recent_turns: @stale_tool_keep_turns,
        batch_size: 1,
        session_id: session_id
      )
      |> elem(0)

    # `role: "user"`, NOT `role: "system"` — see the module's compaction notes:
    # a leading system message is absorbed into Anthropic's system-prompt block
    # array, which sits after the cache breakpoints and would re-bill the
    # summary uncached on every request.
    summary_msg = %{role: "user", content: compact_boundary_content(summary)}

    restore =
      case CompactRestore.build_restore_message(session_id) do
        nil -> []
        msg -> [clamp_restore_message(msg, restore_max_tokens())]
      end

    # Still-in-flight work (grok `reminder.rs` parity).
    reminder =
      case CompactionSafety.build_reminder_message(session_id, recent) do
        nil -> []
        msg -> [msg]
      end

    # Post-compaction reload manifest (CC/Qwen/Kiro parity): a compact block
    # naming the instructions, active skills, open plan items and recent files
    # the model should re-attach if the fold dropped them.
    manifest =
      case CompactionReload.build_manifest_message(session_id) do
        nil -> []
        msg -> [msg]
      end

    core = [summary_msg | recent]
    no_manifest = [summary_msg | restore ++ reminder] ++ recent
    with_injections = [summary_msg | restore ++ reminder ++ manifest] ++ recent

    # `overhead` (system prompt + tool schemas) is added back so these are in
    # the same unit as `total_before` - see
    # `Agent.Compactor.total_and_overhead/2`. It is a constant across this pass.
    full_tokens = overhead + Compactor.estimate_tokens(with_injections)
    no_manifest_tokens = overhead + Compactor.estimate_tokens(no_manifest)
    core_tokens = overhead + Compactor.estimate_tokens(core)

    {compacted, after_tokens, kept} =
      cond do
        full_tokens < total_before -> {with_injections, full_tokens, :full}
        no_manifest_tokens < total_before -> {no_manifest, no_manifest_tokens, :fold_only}
        core_tokens < total_before -> {core, core_tokens, :fold_only}
        true -> {messages, total_before, :declined}
      end

    if kept == :declined do
      Logger.info(
        "[proactive_compaction] fold reclaimed nothing " <>
          "(#{total_before} tokens before, #{core_tokens} after the bare fold) — " <>
          "returning history unchanged"
      )
    end

    %{
      compacted: compacted,
      after_tokens: after_tokens,
      total_before: total_before,
      overhead: overhead,
      kept: kept,
      older_count: length(older),
      recent_count: length(recent)
    }
  end

  defp restore_compact_session_id(nil), do: Process.delete(:osa_compact_session_id)
  defp restore_compact_session_id(prior), do: Process.put(:osa_compact_session_id, prior)

  # Compact-boundary message: CC continuation preamble + formatted summary
  # (analysis scratchpad stripped) + resume-without-recap instruction.
  @doc false
  def compact_boundary_content(summary) do
    "[Compact boundary]\n" <>
      "This session is being continued from a previous conversation that ran out of context. " <>
      "The summary below covers the earlier portion of the conversation.\n\n" <>
      strip_analysis(summary) <>
      "\n\nRecent messages are preserved verbatim. Continue the conversation from where it left " <>
      "off without asking the user any further questions. Resume directly — do not acknowledge " <>
      "the summary, do not recap what was happening. Pick up the last task as if the break " <>
      "never happened."
  end

  # Port of CC `formatCompactSummary`: drop the <analysis> drafting scratchpad,
  # extract the <summary> body under a readable header.
  @doc false
  def strip_analysis(summary) when is_binary(summary) do
    stripped = Regex.replace(~r/<analysis>[\s\S]*?<\/analysis>/, summary, "")

    formatted =
      case Regex.run(~r/<summary>([\s\S]*?)<\/summary>/, stripped) do
        [_, content] -> "Summary:\n" <> String.trim(content)
        _ -> stripped
      end

    formatted
    |> String.replace(~r/\n\n+/, "\n\n")
    |> String.trim()
  end

  # `/compact <instructions>` (CC parity): append the user's custom
  # summarization guidance to the compact prompt for this run only.
  defp append_user_instructions(prompt, nil), do: prompt

  defp append_user_instructions(prompt, instructions) when is_binary(instructions) do
    case String.trim(instructions) do
      "" ->
        prompt

      instr ->
        prompt <>
          "\n\nAdditional instructions from the user for this summary:\n" <> instr
    end
  end

  defp append_user_instructions(prompt, _), do: prompt

  # ---------------------------------------------------------------------------
  # Summary quality verification (build-plan step 9)
  # ---------------------------------------------------------------------------

  @doc """
  True when a folded summary retains the required sections and clears the
  minimum-length floor. Used to reject low-quality summaries and retry with a
  stricter prompt before counting a circuit-breaker failure.
  """
  @spec valid_summary?(term()) :: boolean()
  def valid_summary?(summary) when is_binary(summary) do
    body = strip_analysis(summary)

    String.length(String.trim(body)) >= @min_summary_length and
      Enum.all?(@required_summary_sections, &String.contains?(body, &1))
  end

  def valid_summary?(_), do: false

  defp summary_quality_reason(summary) when is_binary(summary) do
    body = strip_analysis(summary)
    missing = Enum.reject(@required_summary_sections, &String.contains?(body, &1))

    cond do
      String.length(String.trim(body)) < @min_summary_length -> :too_short
      missing != [] -> {:missing_sections, missing}
      true -> :low_quality
    end
  end

  defp summary_quality_reason(_), do: :not_a_string

  defp stricter_instructions(nil), do: @stricter_instructions

  defp stricter_instructions(existing) when is_binary(existing),
    do: existing <> "\n\n" <> @stricter_instructions

  defp stricter_instructions(_), do: @stricter_instructions

  # ---------------------------------------------------------------------------
  # Dedicated summarizer model (build-plan step 6)
  # ---------------------------------------------------------------------------

  # Prefer a dedicated cheap/fast summarizer (:compaction_summarizer_model) so an
  # expensive main model doesn't do compaction. Cache-safe: it runs as a one-shot
  # user turn that never touches the main conversation's cached prefix. Config
  # accepts a bare model string or a {provider, model} tuple; unset → default
  # provider/model with the same temperature/max_tokens as before.
  defp summarizer_opts do
    base = [temperature: 0.2, max_tokens: summary_max_tokens()]

    case Application.get_env(:optimal_system_agent, :compaction_summarizer_model) do
      nil ->
        base

      "" ->
        base

      {provider, model} when is_atom(provider) and is_binary(model) ->
        [{:provider, provider}, {:model, model} | base]

      model when is_binary(model) ->
        [{:model, model} | base]

      _ ->
        base
    end
  end

  # ---------------------------------------------------------------------------
  # Post-compact restore budgeting (build-plan step 7)
  # ---------------------------------------------------------------------------

  defp restore_max_tokens do
    case Application.get_env(
           :optimal_system_agent,
           :compaction_restore_max_tokens,
           @default_restore_max_tokens
         ) do
      n when is_integer(n) and n > 0 -> n
      _ -> @default_restore_max_tokens
    end
  end

  # Clamp the post-compaction restore block so re-injected file contents/tasks
  # can never re-inflate the freshly-shrunk window past compact_at. Measured with
  # the same estimator the loop uses; trimmed on a ~4 chars/token ceiling.
  @doc false
  def clamp_restore_message(%{content: content} = msg, max_tokens)
      when is_binary(content) and is_integer(max_tokens) and max_tokens > 0 do
    if Compactor.estimate_tokens([msg]) <= max_tokens do
      msg
    else
      approx_chars = max_tokens * 4

      truncated =
        content
        |> String.slice(0, approx_chars)
        |> Kernel.<>("\n\n[Restore context truncated to fit the compacted window.]")

      %{msg | content: truncated}
    end
  end

  def clamp_restore_message(msg, _max_tokens), do: msg

  # ---------------------------------------------------------------------------
  # Turn splitting
  # ---------------------------------------------------------------------------

  # Selects the verbatim "recent" tail. When a real context window is known,
  # the tail is TOKEN-BUDGETED and turn-aware
  # (`Agent.Compactor.turn_tail_start/2` against a share of the operative
  # window - see `recent_token_budget/1`), so a handful of tool-heavy turns
  # cannot smuggle tens of thousands of tokens of "kept verbatim" history
  # past the fold the way a fixed turn COUNT did. The budgeted selector is
  # also tool-pair safe (`CompactionSafety.select_tail/3` underneath) - a
  # tool_use is never separated from its tool_result.
  #
  # Falls back to the old fixed-turn-count split (`split_turns/2`,
  # `:proactive_compaction_keep_turns`) when the window is unknown -
  # consistent with the rest of this codebase's "defer, don't guess" policy
  # for an unresolvable window, and a strict no-regression for any caller
  # that does not pass `:context_window`.
  @spec split_recent([map()], AgentCompactor.window_input()) :: {[map()], [map()]}
  defp split_recent(messages, context_window) do
    case AgentCompactor.resolve_window(context_window) do
      {:ok, cw} ->
        split_at = AgentCompactor.turn_tail_start(messages, recent_token_budget(cw))
        {Enum.take(messages, split_at), Enum.drop(messages, split_at)}

      :unknown ->
        split_turns(messages, keep_turns())
    end
  end

  # Absolute override (`:proactive_compaction_recent_tokens`) wins outright;
  # otherwise a configurable SHARE of the operative window
  # (`:proactive_compaction_recent_token_share`, default 0.15), floored so a
  # tiny window still keeps something.
  defp recent_token_budget(cw) do
    case Application.get_env(:optimal_system_agent, :proactive_compaction_recent_tokens) do
      n when is_integer(n) and n > 0 ->
        n

      _ ->
        share =
          case Application.get_env(
                 :optimal_system_agent,
                 :proactive_compaction_recent_token_share
               ) do
            f when is_float(f) and f > 0.0 and f < 1.0 -> f
            _ -> @default_recent_token_share
          end

        cw
        |> CompactionThresholds.operative_window()
        |> Kernel.*(share)
        |> trunc()
        |> min(@max_recent_budget_tokens)
        |> max(@min_recent_budget_tokens)
    end
  end

  # Split `messages` into `{older, recent}` where `recent` holds the last
  # `keep` turns verbatim. A turn boundary starts at each `role: "user"`
  # message; leading non-user messages (e.g. a system preamble) stay with the
  # first turn so they are never orphaned. The fixed-turn-count fallback used
  # when `split_recent/2` has no resolvable context window.
  @spec split_turns([map()], non_neg_integer()) :: {[map()], [map()]}
  defp split_turns(messages, keep) when keep <= 0, do: {messages, []}

  defp split_turns(messages, keep) do
    boundaries =
      messages
      |> Enum.with_index()
      |> Enum.filter(fn {msg, idx} -> idx > 0 and role_of(msg) == "user" end)
      |> Enum.map(fn {_msg, idx} -> idx end)

    # Keep the last `keep` turns → the split point is the boundary `keep` turns
    # back from the end.
    case Enum.take(boundaries, -keep) do
      [] ->
        # Zero or one turn total; nothing older to compact.
        {[], messages}

      kept_boundaries ->
        split_at = List.first(kept_boundaries)

        if length(boundaries) < keep do
          {[], messages}
        else
          {Enum.take(messages, split_at), Enum.drop(messages, split_at)}
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Summarization
  # ---------------------------------------------------------------------------

  # Retry the summarization LLM call up to `retries_left` additional times
  # (CC compact does 2 streaming retries before giving up).
  defp summarize_with_retries(messages, retries_left, instructions) do
    case summarize(messages, instructions) do
      {:ok, summary} ->
        # Skip quality gating in offline/stub mode (no real LLM to retry with).
        if not llm_enabled?() or valid_summary?(summary) do
          {:ok, summary}
        else
          if retries_left > 0 do
            summarize_with_retries(
              messages,
              retries_left - 1,
              stricter_instructions(instructions)
            )
          else
            {:error, {:low_quality_summary, summary_quality_reason(summary)}}
          end
        end

      {:error, _reason} when retries_left > 0 ->
        summarize_with_retries(messages, retries_left - 1, instructions)

      error ->
        error
    end
  end

  @spec summarize([map()], String.t() | nil) :: {:ok, String.t()} | {:error, term()}
  defp summarize([], _instructions), do: {:error, :empty}

  defp summarize(messages, instructions) do
    cond do
      not llm_enabled?() ->
        # Test/offline stub — mirrors Compactor's :compactor_llm_enabled gate.
        {:ok, "<summary>[Stub summary of #{length(messages)} messages]</summary>"}

      Compactor.estimate_tokens(messages) > @single_call_max_tokens ->
        summarize_in_segments(messages, instructions)

      true ->
        summarize_once(messages, instructions)
    end
  end

  # Fold a history too large for one summarizer call: summarize segments of
  # at most `@single_call_max_tokens` concurrently, then merge the segment
  # summaries into the one structured summary with the same prompt a single
  # call uses. Any segment failing fails the fold, and the caller's existing
  # retry and fallback apply unchanged.
  defp summarize_in_segments(messages, instructions) do
    segments = segment_messages(messages, @single_call_max_tokens)
    total = length(segments)
    session_id = CompactionEvents.current_session_id()
    inherited_sid = Process.get(:osa_compact_session_id)

    results =
      segments
      |> Enum.with_index(1)
      |> Task.async_stream(
        fn {segment, n} ->
          if inherited_sid, do: Process.put(:osa_compact_session_id, inherited_sid)

          header =
            "This is part #{n} of #{total} of one long conversation, in order. " <>
              "Summarize this part only.\n\n"

          summarize_once(segment, instructions,
            prefix: header,
            max_tokens: @segment_summary_max_tokens
          )
        end,
        max_concurrency: @segment_concurrency,
        ordered: true,
        timeout: :infinity
      )
      |> Enum.with_index(1)
      |> Enum.map(fn {{:ok, result}, done} ->
        # Measured progress: one tick per finished segment, plus the merge.
        CompactionEvents.progress(session_id, done, total + 1)
        result
      end)

    case Enum.find(results, &match?({:error, _}, &1)) do
      {:error, _} = err ->
        err

      nil ->
        merged_input =
          results
          |> Enum.with_index(1)
          |> Enum.map(fn {{:ok, text}, n} ->
            %{role: "assistant", content: "Summary of part #{n} of #{total}:\n\n#{text}"}
          end)

        result =
          summarize_once(merged_input, instructions,
            prefix:
              "The conversation below is a sequence of summaries of its consecutive " <>
                "parts. Merge them into ONE summary of the whole conversation.\n\n"
          )

        CompactionEvents.progress(session_id, total + 1, total + 1)
        result
    end
  end

  # Token-bounded segments that break only at a user turn when one is near,
  # so a tool call is not separated from its result where avoidable.
  defp segment_messages(messages, limit) do
    {segments, current, _} =
      Enum.reduce(messages, {[], [], 0}, fn msg, {segments, current, tokens} ->
        msg_tokens = Compactor.estimate_tokens([msg])
        over? = tokens + msg_tokens > limit
        at_turn? = role_of(msg) == "user"
        hard_over? = tokens + msg_tokens > limit + div(limit, 4)

        cond do
          current == [] ->
            {segments, [msg], msg_tokens}

          (over? and at_turn?) or hard_over? ->
            {[Enum.reverse(current) | segments], [msg], msg_tokens}

          true ->
            {segments, [msg | current], tokens + msg_tokens}
        end
      end)

    segments = if current == [], do: segments, else: [Enum.reverse(current) | segments]
    Enum.reverse(segments)
  end

  defp summarize_once(messages, instructions, opts \\ []) do
    prefix = Keyword.get(opts, :prefix, "")
    max_tokens = Keyword.get(opts, :max_tokens)

    call_opts =
      if is_integer(max_tokens),
        do: Keyword.put(summarizer_opts(), :max_tokens, max_tokens),
        else: summarizer_opts()

    prompt =
      (prefix <> @compact_prompt)
      |> String.replace("%MESSAGES%", format_messages(messages))
      |> append_user_instructions(instructions)

    try do
      # Bounded: see `Compactor.bounded_chat/2`. Unlike the Compactor's own
      # call sites this one also runs from the *proactive* path, which fires
      # between turns on an unattended agent — with no timeout at all a
      # wedged provider parked the agent forever. On expiry this returns
      # `{:error, :summarizer_timeout}` and the caller falls back to the
      # deterministic (provider-free) compaction path.
      case AgentCompactor.bounded_chat([%{role: "user", content: prompt}], call_opts) do
        {:ok, %{content: content}} when is_binary(content) and content != "" ->
          {:ok, content}

        {:ok, %{content: other}} ->
          {:error, {:empty_summary, other}}

        {:error, reason} ->
          {:error, reason}
      end
    rescue
      e -> {:error, {:exception, Exception.message(e)}}
    end
  end

  @spec format_messages([map()]) :: String.t()
  defp format_messages(messages) do
    messages
    |> Enum.map(fn msg ->
      role = role_of(msg)
      content = content_for_summary(Map.get(msg, :content) || Map.get(msg, "content"))

      tool_suffix =
        case Map.get(msg, :tool_calls) do
          calls when is_list(calls) and calls != [] ->
            names = calls |> Enum.map(&safe_to_string(Map.get(&1, :name, ""))) |> Enum.join(", ")
            " [tool_calls: #{names}]"

          _ ->
            ""
        end

      "#{role}: #{content}#{tool_suffix}"
    end)
    |> Enum.join("\n\n")
  end

  # Content normalization for summarization: keep text blocks, drop image
  # payloads (base64 blobs would blow the summarizer's own window).
  defp content_for_summary(content) when is_binary(content), do: content

  defp content_for_summary(content) when is_list(content) do
    content
    |> Enum.map(fn
      %{type: :text} = block -> safe_to_string(Map.get(block, :text))
      %{type: "text"} = block -> safe_to_string(Map.get(block, :text))
      %{"type" => "text"} = block -> safe_to_string(Map.get(block, "text"))
      %{type: t} when t in [:image, :image_url, "image", "image_url"] -> "[image omitted]"
      %{"type" => t} when t in ["image", "image_url"] -> "[image omitted]"
      other -> safe_to_string(other)
    end)
    |> Enum.join("\n")
  end

  defp content_for_summary(other), do: safe_to_string(other)

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  # Context occupancy for the compaction decision.
  #
  # `last_input_tokens` is the provider's own report of the previous
  # round-trip's prompt size, written by `Loop.Accounting.record/2` via
  # `Accounting.effective_input_tokens/1` — fresh input PLUS cache writes PLUS
  # cache reads. It must stay the effective total: Anthropic reports the three
  # slices separately, so reading `input_tokens` alone would shrink this number
  # as prompt caching gets MORE effective and silently stop compaction from
  # ever firing. Only when the provider has told us nothing do we fall back to
  # the local heuristic.
  @spec estimated_tokens(map()) :: non_neg_integer()
  defp estimated_tokens(state) do
    last = Map.get(state, :last_input_tokens, 0)

    if is_integer(last) and last > 0 do
      last
    else
      Compactor.estimate_tokens(Map.get(state, :messages, []))
    end
  end

  @spec emit_event(non_neg_integer(), non_neg_integer(), non_neg_integer(), non_neg_integer()) ::
          :ok
  defp emit_event(before_count, after_count, before_tokens, after_tokens) do
    Bus.emit(:system_event, %{
      event: :proactive_compaction,
      messages_before: before_count,
      messages_after: after_count,
      tokens_before: before_tokens,
      tokens_after: after_tokens,
      strategy: :proactive
    })

    :ok
  rescue
    _ -> :ok
  end

  # Fire a compaction lifecycle hook (pre_compact / post_compact). Fire-and-forget.
  defp fire_compact_hook(event, payload) do
    OptimalSystemAgent.Agent.Hooks.run_async(event, payload)
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp role_of(msg), do: to_string(Map.get(msg, :role) || Map.get(msg, "role") || "")

  defp safe_to_string(nil), do: ""
  defp safe_to_string(v) when is_binary(v), do: v
  defp safe_to_string(v), do: inspect(v)

  defp enabled?,
    do:
      Application.get_env(:optimal_system_agent, :proactive_compaction_enabled, true) and
        OptimalSystemAgent.Settings.get("autoCompactEnabled", true) == true

  defp llm_enabled?,
    do: Application.get_env(:optimal_system_agent, :compactor_llm_enabled, true)

  defp summary_max_tokens do
    case Application.get_env(:optimal_system_agent, :compaction_summary_max_tokens, 8_192) do
      n when is_integer(n) and n > 0 -> n
      _ -> 8_192
    end
  end

  # ── Failure circuit breaker (CC MAX_CONSECUTIVE_AUTOCOMPACT_FAILURES) ──────
  #
  # 3 consecutive summarization failures open the breaker: should_compact?
  # returns false for that session until a summarization succeeds, so an
  # irrecoverably-over-limit context can't burn an LLM call every iteration.

  # ---------------------------------------------------------------------------
  # Post-compaction auto-continue (opencode compaction.ts:472-502 parity)
  # ---------------------------------------------------------------------------
  #
  # A folded `compact_boundary_content/1` message already tells the model to
  # "resume directly" — but that instruction only reaches the model on the
  # *same* LLM call that immediately follows compaction (OSA's proactive
  # path runs compact/3 mid-turn, inside `do_iteration`, right before the
  # request is built — there's no idle gap there for the loop to stall in).
  #
  # The genuine stall boundary is different: it's whichever point *hands
  # control back* (the loop is about to return to the caller / go idle)
  # immediately after a compaction happened in that turn. At that boundary a
  # freshly-compacted, terser context can make the model produce a premature
  # "wrap-up" reply and stop a multi-step task early — exactly what opencode's
  # auto-continue turn exists to prevent. This function builds that synthetic
  # continuation turn; it does NOT decide *whether* to inject it (see
  # `continuation_enabled?/0` and the react_loop hook description below) —
  # the caller must only splice it in at a genuine stall boundary, not on
  # every compaction.

  @continue_text "Continue from where you left off — carry on with the next concrete step rather than re-planning or recapping. If the task is genuinely finished, say so; if you are unsure how to proceed, stop and ask."

  # Enough to re-orient, not enough to re-inflate the window we just shrank.
  @max_plan_items_in_continuation 10

  @overflow_prefix "The previous request exceeded the provider's context window. The conversation was compacted (older messages summarized, and any large media attachments were removed) to free up space. If you were in the middle of a multi-step task, resume it using the summary above; if the user was asking about attachments that are no longer in view, explain that they were too large and ask them to resend if still needed.\n\n"

  @doc """
  Build the synthetic post-compaction continuation turn (opencode
  `session/compaction.ts:472-502`, overflow variant at `:481`).

  Returns a `role: "user"` message map with `synthetic: true` and a
  `metadata.compaction_continue` marker (mirrors opencode's internal marker)
  so downstream consumers — providers, telemetry, transcript rendering — can
  distinguish this from a real user prompt.

  ## Options

    * `:overflow` (boolean, default `false`) — when `true`, prepends the
      overflow-specific preamble explaining that context was compacted (and
      media stripped) because the request exceeded the provider's size
      limit. Mirrors opencode's `input.overflow` branch at `:481`. Use this
      variant for the reactive `ContextCollapse` / media-overflow recovery
      path; use the plain variant for the proactive threshold-crossing path.

    * `:session_id` (string) — when given, the open items on the session's
      plan (`Agent.Tasks`, `:pending` / `:in_progress`) are stated ahead of
      the continue instruction.

  ## Why the plan is stated, not the compaction narrated

  A bare "continue if you have next steps" asks a model whose history was just
  rewritten to work out, unaided, what its next step *was*. The open plan is the
  cheapest possible statement of where it left off, so it is quoted here
  verbatim rather than described. The message stays about the TASK; the fact
  that a compaction happened is already carried by the compact-boundary message
  at the head of the rebuilt history and does not need repeating.

  This composes with — does NOT replace — `CompactionSafety.build_reminder_message/2`.
  The reminder is a `role: "system"` message describing *what* is still
  active (background tasks, TODOs, subagents); this is a `role: "user"`
  message telling the model *to act* on that state. When both fire for the
  same compaction, append the reminder first, then this continuation turn.
  """
  @spec continuation_message(keyword()) :: map()
  def continuation_message(opts \\ []) when is_list(opts) do
    overflow? = Keyword.get(opts, :overflow, false)

    text =
      if overflow? do
        @overflow_prefix <> @continue_text
      else
        @continue_text
      end

    text = open_plan_preamble(Keyword.get(opts, :session_id)) <> text

    %{
      role: "user",
      content: text,
      synthetic: true,
      metadata: %{compaction_continue: true, overflow: overflow?}
    }
  end

  # The open items on the session plan, as one short block. "" when there is no
  # plan, no session, or nothing open — never a header with nothing under it.
  @spec open_plan_preamble(term()) :: String.t()
  defp open_plan_preamble(session_id) when is_binary(session_id) and session_id != "" do
    open =
      session_id
      |> safe_tasks()
      |> Enum.filter(&(Map.get(&1, :status) in [:pending, :in_progress]))
      |> Enum.take(@max_plan_items_in_continuation)
      |> Enum.map(&CompactRestore.task_subject/1)

    case open do
      [] ->
        ""

      items ->
        "You are mid-task. These items are still open on your plan:\n" <>
          Enum.map_join(items, "\n", &("- " <> &1)) <> "\n\n"
    end
  end

  defp open_plan_preamble(_), do: ""

  defp safe_tasks(session_id) do
    case OptimalSystemAgent.Agent.Tasks.get_tasks(session_id) do
      list when is_list(list) -> list
      _ -> []
    end
  rescue
    _ -> []
  catch
    _, _ -> []
  end

  @doc """
  Whether the post-compaction auto-continue turn should be built/injected at
  all. Config-gated separately from `enabled?/0` (proactive compaction can
  stay on while auto-continue is off, e.g. for callers that want the context
  savings but not the extra synthetic turn / LLM round trip).

      config :optimal_system_agent, proactive_compaction_auto_continue: true

  Defaults to `true`. The caller (react_loop) is still responsible for only
  invoking `continuation_message/1` at a genuine stall boundary — this flag
  is a global kill switch, not a per-call stall detector.
  """
  @spec continuation_enabled? :: boolean()
  def continuation_enabled? do
    Application.get_env(:optimal_system_agent, :proactive_compaction_auto_continue, true) == true
  end

  # ── Circuit breaker ────────────────────────────────────────────────────────
  #
  # The breaker exists to stop a session from burning an LLM call on every
  # iteration when summarization is persistently failing. Two properties are
  # load-bearing and were both wrong:
  #
  #   1. It must be able to RE-CLOSE. `should_compact?/2` gates on
  #      `not breaker_open?/1`, and the only thing that cleared the counter was
  #      the success branch of `compact/3` — which the gate makes unreachable
  #      once open. Three transient failures therefore disabled proactive
  #      compaction for the rest of the VM's life, and the session then grew
  #      unchecked into a hard provider overflow. Hence probation: after
  #      `breaker_probation_ms/0` has elapsed since the breaker opened, ONE
  #      trial is allowed through. If that trial also fails, `record_failure/1`
  #      re-stamps the open time and the next window begins — so a persistent
  #      failure still costs at most one attempt per window, while a transient
  #      one heals on its own.
  #
  #   2. It must be keyed per caller. The key was
  #      `{:compact_failures, session_id || :global}`, so every id-less path
  #      (cron, subagent, anonymous) shared ONE counter: three failures spread
  #      across three unrelated callers opened the breaker for all of them, and
  #      one caller's success closed it for all of them. With no session id the
  #      calling process is the only honest identity available, so that is what
  #      is used.
  #
  # The counter lives in VM-local ETS, so a restart also disarms the breaker.
  # That is a deliberate trade: state that survives a restart would have to be
  # persisted per session, and a restart is already the strongest possible
  # signal that whatever was failing may no longer be.

  # How long the breaker stays shut before allowing one trial attempt.
  @default_breaker_probation_ms 5 * 60_000

  @doc false
  def breaker_open?(session_id) do
    if failure_count(session_id) < @max_consecutive_failures do
      false
    else
      # Tripped. Still open only while inside the probation window.
      elapsed_since_open(session_id) < breaker_probation_ms()
    end
  end

  defp breaker_key(session_id) when is_binary(session_id) and session_id != "",
    do: {:compact_failures, session_id}

  # No session id: the calling process is the only real identity available.
  # Never collapse to a shared `:global` bucket — that lets unrelated callers
  # open and close each other's breakers.
  defp breaker_key(_), do: {:compact_failures, {:pid, self()}}

  defp opened_at_key(session_id) do
    {:compact_failures, id} = breaker_key(session_id)
    {:compact_breaker_opened_at, id}
  end

  defp elapsed_since_open(session_id) do
    case :ets.lookup(:osa_compactor_state, opened_at_key(session_id)) do
      [{_key, at}] when is_integer(at) -> System.monotonic_time(:millisecond) - at
      # Tripped but unstamped (pre-upgrade row) — treat as freshly opened rather
      # than as infinitely old, so an unstamped breaker still protects.
      _ -> 0
    end
  rescue
    _ -> 0
  end

  defp breaker_probation_ms do
    case Application.get_env(
           :optimal_system_agent,
           :proactive_compaction_breaker_probation_ms,
           @default_breaker_probation_ms
         ) do
      n when is_integer(n) and n >= 0 -> n
      _ -> @default_breaker_probation_ms
    end
  end

  defp failure_count(session_id) do
    case :ets.lookup(:osa_compactor_state, breaker_key(session_id)) do
      [{_key, n}] when is_integer(n) -> n
      _ -> 0
    end
  rescue
    _ -> 0
  end

  @doc false
  def record_failure(session_id) do
    key = breaker_key(session_id)
    count = :ets.update_counter(:osa_compactor_state, key, {2, 1}, {key, 0})

    # (Re-)stamp the open time on every failure at or past the threshold, so a
    # failed probation trial starts a fresh window instead of leaving the
    # breaker permanently eligible for retry.
    if count >= @max_consecutive_failures do
      :ets.insert(
        :osa_compactor_state,
        {opened_at_key(session_id), System.monotonic_time(:millisecond)}
      )
    end

    count
  rescue
    _ -> 0
  end

  @doc false
  def reset_failures(session_id) do
    safe_delete_precompute({:failures, precompute_id(session_id)})
    :ets.delete(:osa_compactor_state, breaker_key(session_id))
    :ets.delete(:osa_compactor_state, opened_at_key(session_id))
    :ok
  rescue
    _ -> :ok
  end

  defp session_of(state), do: Map.get(state, :session_id)

  # Threaded into `CompactionThresholds` for the flash/small-tier earlier
  # ceiling — see that module's moduledoc. `nil` (no model on `state`, or not
  # a map) reproduces the pre-existing flat-ceiling behavior unchanged.
  defp model_of(state) when is_map(state), do: Map.get(state, :model)
  defp model_of(_), do: nil

  defp keep_turns do
    case Application.get_env(
           :optimal_system_agent,
           :proactive_compaction_keep_turns,
           @default_keep_turns
         ) do
      n when is_integer(n) and n >= 0 -> n
      _ -> @default_keep_turns
    end
  end

  defp min_older_tokens do
    case Application.get_env(
           :optimal_system_agent,
           :proactive_compaction_min_older_tokens,
           @default_min_older_tokens
         ) do
      n when is_integer(n) and n >= 0 -> n
      _ -> @default_min_older_tokens
    end
  end

  # ── Background precompute helpers ──────────────────────────────────────

  # Build a fold without announcing it: same summarizer, same fold assembly,
  # no started/completed events, no Flush.reset_cycle, no breaker update. The
  # caller stores the candidate and applies side effects only when it is used.
  defp build_fold(messages, session_id, instructions, opts) do
    announce? = Keyword.get(opts, :announce, true)
    {older, recent} = split_recent(messages, Keyword.get(opts, :context_window))
    older_tokens = Compactor.estimate_tokens(older)

    {total_before, overhead} =
      AgentCompactor.total_and_overhead(messages, Keyword.get(opts, :known_tokens))

    cond do
      older == [] ->
        :noop

      older_tokens < min_older_tokens() ->
        :noop

      true ->
        if announce? do
          fire_compact_hook(:pre_compact, %{
            phase: :pre,
            strategy: :proactive,
            tokens_before: total_before
          })

          CompactionEvents.started(session_id, Keyword.get(opts, :trigger, :auto), total_before)
        end

        started_at = System.monotonic_time(:millisecond)
        prior_compact_sid = Process.get(:osa_compact_session_id)
        if is_binary(session_id), do: Process.put(:osa_compact_session_id, session_id)

        result = summarize_with_retries(older, @summary_retries, instructions)

        restore_compact_session_id(prior_compact_sid)

        case result do
          {:ok, summary} ->
            fold =
              assemble_compacted(
                messages,
                older,
                recent,
                summary,
                session_id,
                total_before,
                overhead
              )
              |> Map.put(:started_at, started_at)

            {:ok, fold}

          {:error, reason} ->
            {:error, reason, started_at}
        end
    end
  end

  defp apply_precomputed_side_effects(sid, candidate, before_count, after_count) do
    Flush.reset_cycle(sid)
    reset_failures(sid)

    fire_compact_hook(:post_compact, %{
      phase: :post,
      strategy: :proactive_precomputed,
      session_id: sid,
      tokens_before: candidate.tokens_before,
      tokens_after: candidate.tokens_after,
      tokens_saved: candidate.tokens_before - candidate.tokens_after
    })

    emit_event(before_count, after_count, candidate.tokens_before, candidate.tokens_after)

    CompactionEvents.completed(sid,
      tokens_before: candidate.tokens_before,
      tokens_after: candidate.tokens_after,
      messages_before: before_count,
      messages_after: after_count,
      duration_ms: candidate.build_ms
    )

    Logger.info(
      "[proactive_compaction] applied background precomputed fold " <>
        "(~#{candidate.tokens_before} → ~#{candidate.tokens_after} tokens; " <>
        "built in #{candidate.build_ms}ms)"
    )
  end

  defp ensure_precompute_table do
    case :ets.whereis(@precompute_table) do
      :undefined ->
        try do
          :ets.new(@precompute_table, [:named_table, :public, :set, read_concurrency: true])
        rescue
          ArgumentError -> :ok
        end

      _ ->
        :ok
    end
  end

  defp safe_delete_precompute(key) do
    if :ets.whereis(@precompute_table) != :undefined do
      :ets.delete(@precompute_table, key)
    end

    :ok
  rescue
    _ -> :ok
  end

  defp lookup_candidate(key) do
    ensure_precompute_table()

    case :ets.lookup(@precompute_table, {:candidate, key}) do
      [{_, candidate}] -> candidate
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp precompute_id(sid) do
    case breaker_key(sid) do
      {:compact_failures, id} -> id
    end
  end

  defp precompute_inflight?(sid) do
    ensure_precompute_table()

    case :ets.lookup(@precompute_table, {:inflight, precompute_id(sid)}) do
      [{_, started}] when is_integer(started) ->
        System.monotonic_time(:millisecond) - started < 300_000

      _ ->
        false
    end
  rescue
    _ -> false
  end

  defp candidate_present?(sid) do
    ensure_precompute_table()

    case :ets.lookup(@precompute_table, {:candidate, precompute_id(sid)}) do
      [_] -> true
      _ -> false
    end
  rescue
    _ -> false
  end

  defp precompute_failures(sid) do
    ensure_precompute_table()

    case :ets.lookup(@precompute_table, {:failures, precompute_id(sid)}) do
      [{_, n}] when is_integer(n) -> n
      _ -> 0
    end
  rescue
    _ -> 0
  end

  @doc false
  def record_precompute_failure(sid) do
    ensure_precompute_table()
    key = {:failures, precompute_id(sid)}
    :ets.update_counter(@precompute_table, key, {2, 1}, {key, 0})
  rescue
    _ -> 0
  end

  @doc false
  def reset_precompute_failures(sid) do
    safe_delete_precompute({:failures, precompute_id(sid)})
  end

  @doc false
  @spec precompute_ready?(term()) :: boolean()
  def precompute_ready?(sid), do: candidate_present?(sid)

  @doc "Drop any precomputed candidate/in-flight/failure state for `sid` (test seam)."
  @spec clear_precompute(term()) :: :ok
  def clear_precompute(sid) do
    key = precompute_id(sid)
    safe_delete_precompute({:candidate, key})
    safe_delete_precompute({:inflight, key})
    safe_delete_precompute({:failures, key})
    :ok
  end

  defp prefix_hash(messages, count), do: :erlang.phash2(Enum.take(messages, count))

  defp valid_candidate?(candidate, messages) do
    length(messages) >= candidate.source_count and
      prefix_hash(messages, candidate.source_count) == candidate.prefix_hash
  end

  defp expired?(candidate) do
    System.monotonic_time(:millisecond) - Map.get(candidate, :created_at, 0) > precompute_ttl_ms()
  end

  defp precompute_ttl_ms do
    case Application.get_env(
           :optimal_system_agent,
           :compaction_precompute_ttl_ms,
           @default_precompute_ttl_ms
         ) do
      n when is_integer(n) and n > 0 -> n
      _ -> @default_precompute_ttl_ms
    end
  end

  defp precompute_ratio do
    case Application.get_env(
           :optimal_system_agent,
           :compaction_precompute_ratio,
           @default_precompute_ratio
         ) do
      f when is_float(f) and f > 0.0 and f < 1.0 -> f
      n when is_integer(n) and n > 0 and n < 100 -> n / 100
      _ -> @default_precompute_ratio
    end
  end

  defp max_precompute_failures do
    case Application.get_env(
           :optimal_system_agent,
           :compaction_precompute_max_failures,
           @default_precompute_max_failures
         ) do
      n when is_integer(n) and n > 0 -> n
      _ -> @default_precompute_max_failures
    end
  end

  defp precompute_enabled? do
    Application.get_env(:optimal_system_agent, :proactive_compaction_precompute, false) == true
  end
end
