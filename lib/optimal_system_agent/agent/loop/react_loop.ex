defmodule OptimalSystemAgent.Agent.Loop.ReactLoop do
  @moduledoc """
  Core ReAct iteration logic for the agent loop.

  Implements the bounded Reason-Act cycle:
  1. Check cancel flag and iteration budget
  2. Build context (with frozen system-prompt cache)
  3. Inject memory on first iteration
  4. Resolve tool selection and the per-step pacing note (`TurnBudget`)
     against the SESSION's real effort, then call the LLM inside a
     turn-scoped effort override (`with_turn_effort/2`) that only ever
     touches request-level, cache-safe params (thinking depth,
     reasoning_effort) — never `tools` or `context.messages`
  5. Call LLM via `LLMClient.llm_chat_stream/3`
  6. Handle result:
     - No tool calls → apply behavioural nudges or return final response
     - Tool calls    → execute in parallel, run doom-loop detection, recurse
     - Error         → compact and retry up to 3 times

  All state is immutable and passed through explicit arguments.
  The `run/1` and helper functions are pure (aside from ETS, Process dict,
  and side-effect calls that are clearly labelled).
  """
  require Logger

  alias OptimalSystemAgent.Agent.Context
  alias OptimalSystemAgent.Agent.Scratchpad
  alias OptimalSystemAgent.Agent.Loop
  alias OptimalSystemAgent.Agent.Loop.StreamingToolExecutor
  alias OptimalSystemAgent.Events.Bus
  alias OptimalSystemAgent.Observability

  alias OptimalSystemAgent.Agent.Loop.Guardrails
  alias OptimalSystemAgent.Agent.Loop.LLMClient
  alias OptimalSystemAgent.Agent.Loop.Checkpoint
  alias OptimalSystemAgent.Agent.Loop.ContextReduce
  alias OptimalSystemAgent.Agent.Loop.ToolDiscovery
  alias OptimalSystemAgent.Agent.Loop.ToolError
  alias OptimalSystemAgent.Agent.Loop.ToolExecutor
  alias OptimalSystemAgent.Agent.Loop.ToolFilter
  alias OptimalSystemAgent.Agent.Loop.ToolArgValidator
  alias OptimalSystemAgent.Agent.Loop.ToolOrchestrator
  alias OptimalSystemAgent.Agent.Loop.DoomLoop
  alias OptimalSystemAgent.Agent.Loop.DoomLoop.Resample
  alias OptimalSystemAgent.Agent.Loop.TerminalSource
  alias OptimalSystemAgent.Agent.Loop.Telemetry
  alias OptimalSystemAgent.Agent.Loop.Accounting
  alias OptimalSystemAgent.Agent.Loop.Limits
  alias OptimalSystemAgent.Agent.Loop.VerificationGate
  alias OptimalSystemAgent.Agent.Loop.GoalVerifier
  alias OptimalSystemAgent.Agent.Loop.GoalTracker
  alias OptimalSystemAgent.Agent.Loop.ProactiveCompaction
  alias OptimalSystemAgent.Agent.Loop.TurnBudget
  alias OptimalSystemAgent.Agent.Effort
  alias OptimalSystemAgent.Agent.FastPath
  alias OptimalSystemAgent.Agent.Cancellation
  alias OptimalSystemAgent.Providers.StopReason

  @cancel_table :osa_cancel_flags

  # Max auto-continues when a token-budget output target is set (token_target_unmet?/1).
  @max_target_continues 5

  # P0-3: iteration budget for satisfying ONE verification-gate directive. Once
  # the gate injects a directive, the model may run this many more iterations
  # chasing it; past that we stop re-driving via the gate (treated like the
  # NO_RUNNABLE_TEST escape) and let the turn finish, so one gate directive can
  # never drive an unbounded rabbit hole.
  @max_gate_directive_iterations 25

  # Bound on the zero-successful-tools verification gate (`needs_verification_gate?/1`).
  #
  # That predicate reads iteration count, task context and "no tool has
  # succeeded" — none of which the gate's own nudge changes. Firing it therefore
  # did not make it stop firing, and unlike every other continuation clause it
  # carried no counter: it re-fired on every subsequent text-only answer, and
  # because it RESET `auto_continues` to 2 while the code-in-text clause accepts
  # anything under 3, the two ping-ponged (gate → 2, code-in-text → 3, gate → 2,
  # …) until the global iteration cap. Measured at exactly `max_iterations + 1`
  # round-trips for a single text-only answer — 101 at the default effort.
  @max_zero_tool_gate_prompts 1

  # Bound on the announcement backstop (see the clause in `handle_result/3` for
  # the full note). One: the defect is a turn that ended one step early, and one
  # step is what it gives back.
  @max_announcement_continues 1

  # P4 (v1057): bound on the empty-answer continuation nudge (Hermes parity —
  # see the clause in `handle_result/3`). When a generation trims to no visible
  # answer AND calls no tools BUT carried internal reasoning, the model thought
  # and then stopped without writing its conclusion; re-ask for the final answer
  # up to this many times before falling through to the reasoning-only halt.
  # Two: enough to recover a model that just needs one push, few enough that it
  # can never become a spin (per-turn, reset at turn start).
  @max_empty_answer_nudges 2

  # Should a text-only answer (visible content, no tool calls) be nudged back
  # into the loop on the strength of how its PROSE reads?
  #
  # Default **false**, which makes a text-only answer end the turn — the same
  # thing Codex, grok-build and Claude Code do. When the model returns visible
  # text and calls no tools, that text IS the answer; it has already streamed to
  # the user (`LLMClient.llm_chat_stream` broadcasts every `:text_delta` live),
  # so a continuation cannot un-present it, it can only bolt a second ending
  # onto the turn at the price of a full-context round-trip.
  #
  # The three clauses this gates all key on wording rather than on anything the
  # model actually did:
  #
  #   * `Guardrails.wants_to_continue?/1` — "Let me check…" / "I'll look at…".
  #     A perfectly ordinary sentence in an explanatory answer.
  #   * `Guardrails.code_in_text?/1` — a fenced block of 5+ lines. Also the
  #     correct answer to "show me what this function looks like".
  #   * `Guardrails.needs_verification_gate?/1` — any action verb anywhere in
  #     the user's message plus no successful tool. Fires on "check how the
  #     retry budget is configured and explain it to me", which is answerable
  #     in prose and needs no tool at all.
  #
  # Continuation that keys on something REAL is unaffected and stays on:
  # a genuinely empty generation (the reasoning-only backstop below), pending
  # unverified writes from tools that actually ran (`VerificationGate`), an
  # explicit output-token target, a just-crossed compaction boundary, and stop
  # hooks / goal tracking forcing continuation from `finish_turn/2`.
  #
  # Opt back in for a weak local model that narrates instead of acting:
  #   config :optimal_system_agent, :continue_on_text_only, true
  # or per-session by setting `:continue_on_text_only` on the loop state.
  defp prose_continue?(state) do
    case Map.get(state, :continue_on_text_only) do
      flag when is_boolean(flag) ->
        flag

      _ ->
        Application.get_env(:optimal_system_agent, :continue_on_text_only, false) == true
    end
  end

  # Unlimited unless an operator asks for a limit.
  #
  # Effort governs how hard the model thinks per step - thinking budget,
  # response ceiling, temperature. It has no business governing how LONG a task
  # may take. Tying the two together meant an autonomous run was halted for
  # being long rather than for being wrong: the same task, at the same quality,
  # succeeded or failed purely on which effort tier happened to be selected.
  #
  # For a proactive agent that is expected to work unattended for hours, an
  # iteration count is a clock that eventually fires on healthy work. Runaway is
  # a SHAPE - repeating the same call, making no progress, failing the same way -
  # and the DoomLoop detectors read that shape directly, in seconds, regardless
  # of how many iterations have elapsed. Those are the stop condition. This is
  # not.
  #
  # `config :optimal_system_agent, :max_iterations, <int>` still imposes one for
  # callers that want a bounded run (single-shot CI jobs, evals, sandboxes).
  #
  # The default is a very large finite number rather than `:infinity`. Codex,
  # for reference, ships no iteration, turn or step limit at all - its config
  # surface is model, approval policy, sandbox mode and reasoning effort, and
  # the loop simply runs until the model stops. A finite ceiling keeps the value
  # printable, comparable and assertable, and still stops a true runaway
  # eventually instead of burning forever; at a brisk 30 iterations a minute
  # this is roughly 23 days of continuous work, so nothing real reaches it.
  @unbounded_iterations 1_000_000

  # A PER-RUN cap on `state` wins (a delegated subagent whose agent def or call
  # set `max_iterations` — e.g. `researcher` at 30 — so it can't crawl 187 pages
  # in one turn). Absent that, the global config, else the effectively-unbounded
  # default. The top-level interactive loop sets no per-run cap, so it is
  # unchanged. Hitting the cap runs `forced_wrapup` (a real handoff), not a
  # silent halt.
  defp max_iterations(state) do
    case Map.get(state, :max_iterations) do
      n when is_integer(n) and n > 0 -> n
      _ -> Application.get_env(:optimal_system_agent, :max_iterations) || @unbounded_iterations
    end
  end

  # Explicit rather than leaning on Elixir term ordering, under which
  # `5 >= :infinity` happens to be false. That is true but accidental, and a
  # reader should not have to know it to be sure the loop cannot stop early.
  defp iteration_cap_reached?(_iter, :infinity), do: false
  defp iteration_cap_reached?(iter, max) when is_integer(max), do: iter >= max
  defp iteration_cap_reached?(_iter, _max), do: false

  # Per-turn effort shaping. Planning turns are floored UP so a read-only plan
  # gets real reasoning even if the session is on :fast; tool-loop continuations
  # are dropped to :fast so digesting a tool result and firing the next call
  # stays snappy (the bulk of a coding turn). The first response of a turn keeps
  # the user's global effort - that is where their intent lives. A session that
  # deliberately runs :high/:xhigh is never lowered; we only speed up the
  # default (:medium). Override is process-scoped and auto-restored, so it never
  # touches the session/global setting or a concurrent session - the same
  # guarantee Resample relies on.
  defp with_turn_effort(state, fun) do
    case turn_effort(state) do
      nil -> fun.()
      level -> Effort.with_process_override(level, fun)
    end
  end

  @doc false
  def turn_effort(state) do
    cond do
      planning_turn?(state) and not Effort.current_at_least?(:high) ->
        :high

      not planning_turn?(state) and continuation_turn?(state) and
          not Effort.current_at_least?(:high) ->
        :fast

      true ->
        nil
    end
  end

  defp planning_turn?(state) do
    Map.get(state, :permission_mode) == :plan or Map.get(state, :plan_mode, false) == true
  end

  defp continuation_turn?(state), do: (Map.get(state, :iteration) || 0) >= 1

  defp max_response_tokens do
    # Check for bumped max_tokens from output token recovery.
    # Default raised from 8K → 32K so OSA can produce longer, more detailed
    # responses without truncation by default. Override via:
    #   config :optimal_system_agent, :max_response_tokens, <int>
    # if a provider's ceiling is tighter (e.g. some Ollama cloud models).
    # Explicit config wins (same "config over effort clamp" fix as
    # max_iterations); otherwise fall back to the effort ceiling.
    Process.get(:osa_bumped_max_tokens) ||
      Application.get_env(:optimal_system_agent, :max_response_tokens) ||
      Effort.max_response_tokens()
  end

  # Cooperative pause flag (WS pause parity) — set by POST /agents/:id/pause,
  # cleared by /resume. Checked once per iteration; when set the loop soft-stops
  # and returns instead of hanging on :sys.suspend.
  defp paused?(sid) when is_binary(sid) do
    match?([{^sid, true}], :ets.lookup(:osa_agent_pause_flags, sid))
  rescue
    ArgumentError -> false
  end

  defp paused?(_), do: false

  # A goal is `:paused` for one of several reasons — a cross-turn stall
  # (identical gaps, no work landing), a spent lifetime verification-run cap,
  # a spent token budget, or simply the user asking for it (a manual `/goal
  # pause`, or the TUI's own interrupt-driven pause). A turn that walks into
  # an already-paused goal must say which one — a single hardcoded "no
  # measurable progress" string here used to claim a stall on EVERY pause,
  # including ones the user caused themselves (self-contradictory when
  # `reason` is `:user`, and simply wrong for `:run_cap` / `:usage_limits`,
  # neither of which is a stall). Mirrors the TUI's own reason-branching in
  # `continue_goal_from` (`handle_actions.rs`) so both surfaces agree.
  # `gaps` is the panel's own last recorded finding list (`snap.last_gaps`) —
  # WHAT is unresolved, not just that something is. Before this, every reason
  # (including a genuine stall) rendered a fixed, gap-free sentence, so a user
  # walking back into a paused goal learned only its CATEGORY ("no measurable
  # progress") and had to go dig through `/goal status` or the ledger to find
  # out what the panel had actually been citing round after round. A manual
  # pause (`:user`) never carries panel gaps and omits the block entirely.
  @spec goal_pause_halt_message(GoalTracker.pause_reason(), [String.t()]) :: String.t()
  defp goal_pause_halt_message(:no_progress, gaps) do
    "Goal auto-paused: no measurable progress across turns — the same gap(s) kept coming " <>
      "back with no new work landing:\n" <>
      goal_gaps_block(gaps) <>
      "\nReview the goal and resume, refine it, or send a new instruction."
  end

  defp goal_pause_halt_message(:off_track, gaps) do
    "Goal auto-paused: an independent skeptic panel repeatedly judged this goal NOT " <>
      "achievable as currently framed (not merely unfinished):\n" <>
      goal_gaps_block(gaps) <>
      "\nReconsider the approach, refine the goal, or send a new instruction."
  end

  defp goal_pause_halt_message(:run_cap, gaps) do
    "Goal auto-paused: hit its lifetime verification-run cap while still incomplete." <>
      goal_pause_gaps_suffix(gaps) <>
      " The goal is kept — resume it, refine it, or send a new instruction."
  end

  defp goal_pause_halt_message(:usage_limits, gaps) do
    "Goal auto-paused: spent its token budget before the panel verified it complete." <>
      goal_pause_gaps_suffix(gaps) <>
      " The goal is kept — resume it, refine it, or send a new instruction."
  end

  defp goal_pause_halt_message(:user, _gaps) do
    "Goal paused (by you, or an interrupt) — not a stall. Resume it, refine it, or " <>
      "send a new instruction."
  end

  defp goal_pause_halt_message(:blocked_on_human, gaps) do
    "Goal auto-paused: the same blocker repeated across consecutive turns and it needs " <>
      "something only you can do:\n" <>
      goal_gaps_block(gaps) <>
      "\nDo that, then resume it, refine it, or send a new instruction."
  end

  defp goal_pause_halt_message(:verification_unavailable, _gaps) do
    "Goal auto-paused: the independent skeptic panel could not return a verdict this round " <>
      "(a provider failure or timeout, not a finding about your work). The goal is kept — " <>
      "resume it, refine it, or send a new instruction."
  end

  defp goal_pause_halt_message(reason, gaps) do
    "Goal auto-paused (#{reason})." <>
      goal_pause_gaps_suffix(gaps) <>
      " Review the goal and resume, refine it, or send a new instruction."
  end

  defp goal_pause_gaps_suffix([]), do: ""

  defp goal_pause_gaps_suffix(gaps) do
    " Still unresolved:\n" <> goal_gaps_block(gaps)
  end

  defp goal_gaps_block([]), do: "  (no structured findings recorded)"
  defp goal_gaps_block(gaps), do: Enum.map_join(gaps, "\n", &"  - #{&1}")

  @doc """
  Run the agent loop for the given state.

  Returns `{response_string, updated_state}`.
  """
  @spec run(map()) :: {String.t(), map()}
  def run(%{iteration: 0} = state) do
    case take_halt(state) do
      {kind, payload} ->
        {halt_response(kind, payload), state}

      nil ->
        with true <- reflex_enabled?(state),
             {:handled, decision} <- OptimalSystemAgent.Agent.ReflexFastPath.intercept(state) do
          handle_reflex(decision, state)
        else
          _ -> run_loop(state)
        end
    end
  end

  def run(%{iteration: _} = state) do
    case take_halt(state) do
      {kind, payload} -> {halt_response(kind, payload), state}
      nil -> run_loop(state)
    end
  end

  # Off by default. The reflex turns short phrases into desktop input without
  # asking the model, and phrases like "undo that", "copy that" or "press enter"
  # are ordinary coding messages: the keys would land in the user's terminal.
  # It also never applies to subagents, whose "user message" is model-written.
  @doc false
  def reflex_enabled?(state) do
    Application.get_env(:optimal_system_agent, :reflex_fast_path_enabled, false) === true and
      Application.get_env(:optimal_system_agent, :computer_use_enabled) === true and
      Map.get(state, :permission_tier) != :subagent and
      Map.get(state, :channel) in [:cli, :http, :tui, nil]
  end

  # Tier-0 reflex handled the utterance without the LLM. Execute the mapped
  # computer_use call (or cancel the session for "stop"); when there is no
  # executable mapping, fall through to the normal loop so nothing is claimed
  # as done without being done.
  defp handle_reflex(%{action: "stop"}, state) do
    sid = Map.get(state, :session_id)
    if is_binary(sid), do: OptimalSystemAgent.Agent.Loop.cancel(sid)
    {"Stopped.", state}
  end

  defp handle_reflex(decision, state) do
    sid = Map.get(state, :session_id)

    # Same approval gate as a model-issued call: plan mode, tiers, deny rules.
    # Anything short of an outright allow goes to the model, which can ask.
    with %{} = call <- OptimalSystemAgent.Agent.ReflexFastPath.to_computer_use_call(decision),
         :allow <-
           ToolExecutor.approve_tool_call(
             %{id: "reflex", name: "computer_use", arguments: call},
             state
           ),
         args = Map.put(call, "__session_id__", sid),
         {:ok, _} <- OptimalSystemAgent.Tools.Registry.execute("computer_use", args) do
      {OptimalSystemAgent.Agent.ReflexFastPath.fast_response(decision), state}
    else
      _ -> run_loop(state)
    end
  end

  # A tool (e.g. computer_finished) declared the task complete. The signal may
  # sit in this process's dictionary or in the cross-process ETS table when the
  # tool ran inside a ToolOrchestrator task.
  defp take_halt(state) do
    case Process.delete(:osa_halt) do
      {kind, payload} ->
        {kind, payload}

      _ ->
        OptimalSystemAgent.Agent.HaltSignal.take(Map.get(state, :session_id))
    end
  end

  defp halt_response(:finished, %{summary: summary}) when is_binary(summary), do: summary
  defp halt_response(kind, payload), do: "[#{kind}] #{inspect(payload, limit: 20)}"

  defp run_loop(%{iteration: iter, session_id: sid} = state) do
    # `truncations` is a PER-TURN count — `Observability.turn_end/2` reports it
    # beside `effort` and `reasoning`, which are per-turn conditions. The loop
    # state lives in the `Loop` GenServer across turns, so without this the
    # count would accumulate for the life of the session and the number on a
    # clean turn would be the previous turn's. Zeroed on turn entry only
    # (`run/1` recurses with `iteration + 1`).
    state =
      if iter == 0 do
        # P0-3: the gate-directive iteration budget is per-turn; clear any marker
        # left by a prior turn so a fresh turn starts with a full budget.
        # P4 (v1057): `:empty_answer_nudges` is per-turn too — the loop state
        # lives in the `Loop` GenServer across turns, so a fresh turn must start
        # with the full empty-answer nudge budget rather than a spent one.
        #
        # `:goal_was_driving_at_turn_start?` — captured ONCE, here, before this
        # turn has called the model even once — is what the `awaiting_user?`/
        # `paused?` halt clauses below actually gate on now, replacing a bare
        # `iter > 0` check. `iter > 0` alone only exempted a turn's FIRST
        # iteration: a plain user message that needed more than one model
        # round trip to answer (any tool call at all) still hit the SAME halt
        # on iteration 2+, discarding the model's real, on-topic answer and
        # re-emitting the stale "waiting for your decision" notice instead —
        # reported live with a plain "okay so waht" that got nothing back but
        # the pending decision, twice. Capturing it once, at turn start, and
        # threading it through every iteration of the SAME turn fixes that:
        # a turn that begins while ALREADY awaiting a decision (or paused)
        # never halts on this, no matter how many iterations it takes to
        # answer; a turn that was genuinely driving and only THEN, mid-turn,
        # ran into a freshly-raised decision/pause still stops there, exactly
        # as before.
        state
        |> Map.put(:truncations, 0)
        |> Map.put(:empty_answer_nudges, 0)
        |> Map.delete(:gate_directive_iteration)
        |> Map.put(:goal_was_driving_at_turn_start?, GoalTracker.continue?(sid))
      else
        state
      end

    # Missing key (a synthetic/direct-constructed state that never passed
    # through the `iter == 0` branch above, as some tests do to simulate a
    # turn already in flight) defaults to `true` — the ORIGINAL "still halts"
    # behavior for exactly that shape of caller.
    turn_was_driving? = Map.get(state, :goal_was_driving_at_turn_start?, true)

    cancelled? =
      try do
        case :ets.lookup(@cancel_table, sid) do
          [{^sid, true}] -> true
          _ -> false
        end
      rescue
        ArgumentError -> false
      end

    max_iter = max_iterations(state)

    cond do
      cancelled? ->
        Logger.info("[loop] Cancelled by user at iteration #{iter}")
        # `Loop.clear_cancel/1`, not a bare `:ets.delete/2`: `Loop.cancel/1`
        # sets the flag across the whole subtree (this session + descendants +
        # any `agent:<sid>:` keys), so clearing only the parent key stranded
        # child flags in the table and a re-used child id started life already
        # cancelled. Clearing must be the exact inverse of setting.
        Loop.clear_cancel(sid)

        Bus.emit(:system_event, %{
          event: :agent_cancelled,
          session_id: sid,
          iteration: iter
        })

        finalize_interrupt(state, nil)

      # Goal awaiting a human decision (`update_goal` requested one, or the
      # panel's own triage classified the next useful action as a human
      # gate — see `GoalVerifier`'s `:awaiting_user` triage outcome). This
      # used to fire unconditionally — so a BRAND NEW top-level turn, which
      # is exactly what a user's freshly-typed message looks like, got
      # swallowed by this halt's canned "waiting for your decision" notice
      # instead of ever reaching the model. Confirmed live: an anchored goal
      # asked a decision question, and every ordinary message the user typed
      # afterward — not `/goal approve` or `/goal reject`, just normal chat —
      # came back with nothing but the same static notice, with no way to
      # redirect the agent short of clearing the goal outright.
      #
      # The fix mirrors the `:paused` clause a few lines down, for the exact
      # same reason: the TUI's own auto-continue driver already stops
      # submitting another goal-continuation turn the moment it learns the
      # goal is no longer `active` (`continue_goal_from` in
      # `handle_actions.rs` treats `:awaiting_user` exactly like `:paused` —
      # `GoalTracker.goal_loop?/1` is false for both), so a NEW top-level turn
      # arriving while awaiting a decision is, by construction, the user
      # talking, not the goal talking to itself.
      #
      # `turn_was_driving?` (captured once, at `iter == 0`, before this
      # turn's own work) scopes the halt to what it can still legitimately be
      # for. A bare `iter > 0` check exempted only a turn's FIRST iteration —
      # a plain message that took more than one model round trip to answer
      # (any tool call at all) still hit this halt on iteration 2+, discarding
      # the model's real answer for the SAME stale notice. `turn_was_driving?`
      # stays false for every iteration of a turn that started already
      # awaiting a decision, however many it takes to answer; it stays true,
      # and so still halts, for a turn that was genuinely driving and only
      # THEN — mid-turn — ran into a freshly-raised decision.
      turn_was_driving? and GoalTracker.awaiting_user?(sid) ->
        TerminalSource.halt(GoalTracker.waiting_message(sid), state, :control)

      paused?(sid) ->
        Logger.info("[loop] Paused at iteration #{iter} — soft-stopping until resumed")

        Bus.emit(:system_event, %{
          event: :agent_paused,
          session_id: sid,
          iteration: iter
        })

        TerminalSource.halt(
          "Paused at iteration #{iter}. The agent stopped cooperatively; resume it or send a new message to continue.",
          state,
          :control
        )

      # Goal auto-pause: the cross-turn GoalTracker tripped stall detection
      # (identical gap fingerprints), the run cap, the token budget, a
      # durably-blocked human-only blocker (`:blocked_on_human`), an
      # unavailable verification round (`:verification_unavailable`), or the
      # goal was paused by the user (a manual `/goal pause`, or the TUI's own
      # interrupt-driven pause) — the goal's OWN auto-continuation must not
      # keep driving turns toward a paused goal.
      #
      # A genuine USER prompt must NEVER be swallowed by this, though — and a
      # BRAND NEW top-level turn is exactly what a user's freshly-typed
      # message looks like. The TUI's own auto-continue driver already never
      # submits another goal-continuation turn once it learns the goal is
      # paused (see `continue_goal_from`/`maybe_continue_goal` in
      # `handle_actions.rs`), so by construction a NEW top-level turn
      # arriving while paused is the user, not the goal talking to itself —
      # reported live: two consecutive ordinary messages ("what's the
      # status", "EXCUSE ME") both got NOTHING but this halt's canned notice
      # instead of an answer.
      #
      # `turn_was_driving?` (see its capture above, and the `awaiting_user?`
      # clause's comment for the fuller "why not just `iter > 0`" rationale)
      # scopes the halt to what it can actually still be for: a turn that was
      # genuinely driving before it started and only THEN, mid-turn, ran
      # into this SAME goal's own machinery pausing it — stopping ITS further
      # self-driven continuation, never a turn — however many iterations it
      # needs to answer — that started already paused.
      turn_was_driving? and GoalTracker.enabled?(state) and GoalTracker.paused?(sid) ->
        snap = GoalTracker.snapshot(sid)
        reason = Map.get(snap || %{}, :pause_reason, :no_progress)
        gaps = Map.get(snap || %{}, :last_gaps, []) || []
        Logger.info("[loop] Goal auto-paused (#{reason}) at iteration #{iter}")

        Bus.emit(:system_event, %{
          event: :goal_auto_paused,
          session_id: sid,
          iteration: iter,
          reason: reason,
          gaps: gaps
        })

        TerminalSource.halt(goal_pause_halt_message(reason, gaps), state, :control)

      # Real budget cap (primitive #29) — abort a single runaway turn mid-loop,
      # not just at the next turn boundary. Only fires when a caller set
      # `max_budget_usd`; default nil = OFF, so long runs are never killed.
      Limits.budget_exceeded?(state) ->
        cost = Float.round(Map.get(state, :session_cost_usd, 0.0) / 1, 4)
        limit = Map.get(state, :max_budget_usd)
        Logger.warning("[loop] Budget cap reached ($#{cost}/$#{limit}) for session #{sid}")

        Bus.emit(:system_event, %{
          event: :budget_limit_reached,
          session_id: sid,
          current_cost: cost,
          limit: limit
        })

        TerminalSource.halt(
          "Stopped: budget cap reached ($#{cost} / $#{limit}). Raise max_budget_usd to continue.",
          state,
          :control
        )

      iteration_cap_reached?(iter, max_iter) ->
        Logger.warning("Agent loop hit max iterations (#{max_iter}) for session #{sid}")

        # Typed terminal event (item 9) so consumers render the iteration-cap stop
        # distinctly rather than as a plain agent_response. Parallels the
        # :budget_limit_reached / :tool_call_cap_exceeded stop events.
        Bus.emit(:system_event, %{
          event: :max_iterations_reached,
          session_id: sid,
          iteration: iter,
          max_iterations: max_iter
        })

        # Forced model-authored wrap-up turn (opencode MAX_STEPS_PROMPT parity):
        # instead of a canned string, make ONE final tools-disabled model call so
        # the user gets a real handoff — what was accomplished, what remains, and
        # a recommended next step — authored from the actual conversation. Falls
        # back to a static line if that call fails.
        forced_wrapup(state, max_iter)

      true ->
        do_iteration(state)
    end
  end

  # --- Private ---

  defp do_iteration(state) do
    Logger.debug(
      "[loop] do_iteration entered for #{state.session_id}, iteration=#{state.iteration}"
    )

    # Mid-turn steer (primitive #32): fold any steer directives queued for this
    # session into history at this step boundary — BEFORE compaction and context
    # build — so the agent adapts on the very next LLM call without the turn
    # being cancelled and in-flight work lost. Persisted into state.messages (not
    # just one-shot context) so the directive is visible for the rest of the turn.
    state = inject_pending_steer(state)

    # Send-now (item 1): this drain is exactly the boundary a send-now was
    # racing to reach. The queued steer is now folded in, so lower the yield
    # flag — the tool collectors and stream watcher stop treating this turn as
    # one to interrupt.
    OptimalSystemAgent.Agent.Loop.SendNow.clear(state.session_id)

    # WS6: drain background task-notifications at the same step boundary — a
    # BUSY turn sees background completions here; an IDLE loop is handled by
    # Loop.poke/1 instead. The drain is destructive → exactly-once either way.
    state = inject_pending_task_notifications(state)

    # Proactive context compaction: shrink history before building context /
    # calling the model so the window stays under threshold. Complementary to
    # the reactive ContextCollapse fallback in handle_result/3 (413 retry).
    #
    # The window must be the EFFECTIVE one (`effective_context_window/2`), not
    # the trained one. For a LOCAL provider (ollama/lmstudio/llamacpp) the usable
    # window is min(:ollama_num_ctx, trained) — e.g. a qwen3.5 tag advertises a
    # 262k trained window but is served at the 32k num_ctx ceiling. Budgeting
    # against the trained number puts `compact_at` at ~229k, so compaction NEVER
    # fires before Ollama silently truncates the prompt at 32k and the session
    # degrades invisibly (the model just stops seeing its own history). The
    # status-bar meter already uses the effective window
    # (`Loop.Telemetry.provider_context_window/1`); this makes the compaction
    # DECISION agree with the meter instead of drifting ~8x above it.
    state =
      case effective_context_window(state) do
        cw when is_integer(cw) and cw > 0 ->
          cond do
            ProactiveCompaction.should_compact?(state, cw) ->
              before_count = length(state.messages)

              # Prefer a background-precomputed fold (SP-8): it was built while
              # usage sat above the high-water mark, so applying it here is
              # microseconds instead of a blocking summarizer round trip. Any
              # messages appended since it was built stay verbatim on the tail.
              case ProactiveCompaction.take_precomputed(state) do
                {:ok, pre} ->
                  changed? = length(pre.messages) != before_count

                  if changed? do
                    Observability.compaction(state, %{
                      strategy: :proactive_precomputed,
                      messages_before: before_count,
                      messages_after: length(pre.messages),
                      iteration: state.iteration
                    })
                  end

                  %{state | messages: pre.messages}
                  |> refresh_tokens_after_fold(changed?, pre.overhead)
                  |> Map.put(:just_compacted, changed?)
                  |> Map.put(:just_compacted_overflow, false)
                  |> Accounting.absorb_side_spend()

                :miss ->
                  known_tokens = Map.get(state, :last_input_tokens, 0)

                  # `overhead` - the system prompt + tool schemas the message-only
                  # estimate cannot see (`Agent.Compactor.total_and_overhead/2`) -
                  # is measured against the PRE-fold message list, then reapplied
                  # to the post-fold one in `refresh_tokens_after_fold/3` below. It
                  # stays constant across a fold, so this is what keeps the
                  # refreshed `last_input_tokens` equal to what the next request
                  # will actually carry instead of silently dropping tens of
                  # thousands of tokens for exactly one reading of the meter.
                  {_tokens_before, overhead} =
                    OptimalSystemAgent.Agent.Compactor.total_and_overhead(
                      state.messages,
                      known_tokens
                    )

                  compacted =
                    ProactiveCompaction.compact(
                      state.messages,
                      state.session_id,
                      nil,
                      :auto,
                      # The RAW resolve, not `cw` above. `cw` already substituted
                      # `CompactionThresholds.fallback_window/0` when the real
                      # window is unknown, which is correct for the COMPACT
                      # DECISION (a safety mechanism must not fail open just
                      # because a model is unrecognised) but wrong for sizing the
                      # kept-tail BUDGET: it would size the budget against a
                      # guessed 200k window for a model that might have a much
                      # smaller real one, keeping far more "verbatim" history than
                      # such a model could afford and under-compacting exactly
                      # the sessions this fallback exists to protect. Passing the
                      # honest `{:ok, _} | :unknown` here — the same thing every
                      # other `context_window:` call site in this codebase passes
                      # (`Loop`'s `/compact` handlers, `ModelSwap`) — falls back
                      # to the fixed-turn-count split when genuinely unknown.
                      context_window: OptimalSystemAgent.Agent.Loop.ContextWindow.resolve(state),
                      known_tokens: known_tokens
                    )

                  changed? = length(compacted) != before_count

                  if changed? do
                    Observability.compaction(state, %{
                      strategy: :proactive,
                      messages_before: before_count,
                      messages_after: length(compacted),
                      iteration: state.iteration
                    })
                  end

                  # Flag a real compaction boundary so the terminal handler can inject a
                  # post-compaction continuation (cleared when the model continues with a
                  # tool call — see the tool-calls branch). Map.put, since the loop state
                  # is a plain map that may not have this key at every entry point.
                  # `ProactiveCompaction.compact/2` just made one or more summarizer
                  # round-trips. They cost real money and used to be recorded
                  # nowhere; they now stage into `Accounting`'s side ledger and are
                  # billed to this session here. A no-op when nothing was staged.
                  %{state | messages: compacted}
                  |> refresh_tokens_after_fold(changed?, overhead)
                  |> Map.put(:just_compacted, changed?)
                  |> Map.put(:just_compacted_overflow, false)
                  |> Accounting.absorb_side_spend()
              end

            true ->
              # Not compacting yet: once usage crosses the high-water mark
              # (~70% of compact_at) start the summary in the background so the
              # fold is ready when the threshold is actually crossed.
              maybe_start_precompute(state, cw)

              cond do
                ProactiveCompaction.should_microcompact?(state, cw) ->
                  # Warning band: cheap standalone microcompact pass (truncate
                  # stale tool results, no LLM call) to delay full compaction.
                  # CC parity: apiMicrocompact pre-request pass.
                  #
                  # `maybe_flush/2` first: the memory flush band is a sub-band of
                  # this one, and durable notes must be harvested while the
                  # evidence is still verbatim in the window — microcompaction is
                  # already lossy. Once per compaction cycle (latched inside
                  # Memory.Flush), side-effecting pass-through.
                  state
                  |> ProactiveCompaction.maybe_flush(cw)
                  |> then(
                    &%{
                      &1
                      | messages: OptimalSystemAgent.Agent.Compactor.micro_compact(&1.messages)
                    }
                  )

                true ->
                  clear_stale_tool_results(state)
              end
          end

        _ ->
          state
      end

    # Start async prefetches while we build context. In fast mode this also
    # grabs cheap workspace/git hints so the first model call is less blind.
    fast_prefetch_task = FastPath.prefetch_async(state)

    # Advance the cross-turn goal tracker once per new top-level turn (iteration 0)
    # so its reverify cadence + stall detection track real turn progress.
    if state.iteration == 0 do
      GoalTracker.tick_turn(state.session_id)
      TurnBudget.start_turn(state.session_id)
      # Fresh advisor spend bucket per top-level turn (see `Advisor`
      # moduledoc) — mirrors GoalTracker's own turn-boundary tick above.
      OptimalSystemAgent.Agent.Loop.Advisor.reset_turn_budget(state.session_id)
    end

    # Start async memory prefetch on iteration 0 (fires search while we build context)
    memory_task =
      if state.iteration == 0 do
        Task.Supervisor.async_nolink(OptimalSystemAgent.TaskSupervisor, fn ->
          try do
            OptimalSystemAgent.Memory.Synthesis.search_relevant(state.messages)
          rescue
            _ -> nil
          end
        end)
      else
        nil
      end

    # TEMP measurement instrumentation (OSA_TTFT_TRACE=1) — pre-LLM breakdown.
    # No-op / near-zero cost when unset.
    ctx_t0 = System.monotonic_time(:millisecond)
    context = cached_context(state)
    ctx_ms = System.monotonic_time(:millisecond) - ctx_t0

    if System.get_env("OSA_TTFT_TRACE") == "1" do
      Logger.info("[ttft] Context.build took #{ctx_ms}ms (iteration #{state.iteration})")
    end

    Logger.debug("[loop] context built, #{length(context.messages)} messages")
    context = FastPath.inject_context(context, FastPath.await_prefetch(fast_prefetch_task))

    # Consume prefetched memory. The prefetch starts before context build, so a
    # fast memory search is already done by the time we get here and costs no
    # wait. A slow one gets 2 s: answering without the user's memory is worse
    # than a late first token.
    context =
      if memory_task do
        case Task.yield(memory_task, 2_000) || Task.shutdown(memory_task, :brutal_kill) do
          {:ok, memories} when is_list(memories) and memories != [] ->
            inject_prefetched_memory(context, memories)

          _ ->
            Logger.warning("[loop] memory prefetch missed its 2s budget; continuing without it")
            context
        end
      else
        maybe_inject_memory(context, state)
      end

    context = inject_pending_agent_messages(context, state)

    max_iter = max_iterations(state)

    Logger.debug(
      "[loop] About to call LLM for #{state.session_id}, iteration #{state.iteration + 1}/#{max_iter}"
    )

    # Per-step model routing (opt-in, off by default — see `StepRouter`
    # moduledoc): decide ONCE, before either user-visible event fires, and
    # thread the same decision through the request event, the call itself,
    # accounting, and the response event, so all four ever agree on which
    # model actually ran this step. `restore_route` puts the user's chosen
    # provider/model back on `state` right before this function returns —
    # every OTHER field this call mutated (messages, tokens, ledger) survives.
    routing = OptimalSystemAgent.Providers.ComputerUseRouter.decide(state)
    {state, restore_route} = OptimalSystemAgent.Providers.ComputerUseRouter.apply(state, routing)

    if routing.route == :fast do
      Logger.info(
        "[route] step #{state.iteration + 1} → #{routing.provider}:#{routing.model} " <>
          "(#{routing.reason}: #{routing.explain})"
      )
    end

    Bus.emit(
      :llm_request,
      %{
        session_id: state.session_id,
        iteration: state.iteration,
        # Per-turn iteration ceiling so the TUI can render "iter N/max" and warn
        # as the loop approaches the cap (item 6). max_iter computed just above.
        max_iterations: max_iter,
        model: state.model,
        agent: state.session_id,
        # Which model is ACTUALLY about to run this step, and why — `model`
        # above stays byte-identical when routing kept the strong model, so
        # existing consumers see no change.
        routed_provider: to_string(routing.provider),
        routed_model: routing.model,
        routing_reason: to_string(routing.reason)
      },
      Observability.annotate(state, source: "agent.react_loop")
    )

    # OpenTelemetry GenAI chat-request span (no-op unless otel_enabled).
    Observability.otel_model_request(state)

    start_time = System.monotonic_time(:millisecond)

    # The instant this request is ISSUED — the clock that prices it. Taken here,
    # before the call, and never after it: a turn that streams for four minutes
    # across a DeepSeek peak boundary must be billed at the tier it was sent in,
    # not the tier it happened to land in. `System.monotonic_time/1` above cannot
    # serve — it is a duration source with no calendar. See `Accounting.record/3`
    # and `Pricing`'s moduledoc for why the wall clock at accounting time is the
    # wrong answer for every stored turn.
    requested_at = DateTime.utc_now()

    # Initialize streaming tool executor — tools can start running mid-stream.
    # Kept in the OUTER scope (not the effort closure below): it does not read
    # effort, and the drain further down needs `streaming_ctx` in scope.
    streaming_ctx = StreamingToolExecutor.start(state)
    Process.put(:osa_streaming_tool_ctx, streaming_ctx)

    # Tool selection is resolved OUTSIDE `with_turn_effort`, deliberately.
    # `ToolFilter.filter/2` (via `FastPath.select_tools/2` and
    # `Effort.tool_budget/0`) reads `Effort.current()`, and tool definitions
    # sit at the front of the CACHED prefix on every provider that honours
    # `cache_control`. `with_turn_effort` floors a continuation turn down to
    # `:fast` for snappier tool-loop digestion — a legitimate depth choice for
    # `thinking_config`/`reasoning_decision`, both request-level params that
    # never touch `messages` or `tools` — but resolving the TOOL LIST inside
    # that same override meant which tools were sent changed with iteration
    # position, busting the tools-array cache breakpoint on every single
    # continuation. Computing it here, once, against the SESSION's real
    # effort, is the fix: a continuation still thinks less, it just never
    # changes what it can call. See `Agent.Loop.TurnBudget` for the sibling
    # fix to the same class of bug (a per-step note that must not touch the
    # cached region either).
    tools_for_call = ToolFilter.filter(state.tools, state)

    # Per-step pacing note (a compact, cache-safe countdown -- steps, output
    # tokens against a turn target, elapsed time). Also resolved outside the
    # effort closure: it is unrelated to thinking depth and travels through
    # `opts[:budget_note]`, appended to the wire messages only AFTER
    # `Providers.PromptCache.restructure/3` has placed its cache_control
    # breakpoint (`Providers.Registry.append_budget_note/2`) -- never inside
    # `context.messages`, which would risk being the message that breakpoint
    # lands on.
    budget_note = TurnBudget.note(state, max_iter)

    # The effort read by thinking_config and the provider's reasoning_decision
    # must both see the same per-turn level, so the override wraps the LLM
    # call itself -- but NOT tool selection or the budget note above, both
    # resolved against the session's real settings a moment ago.
    result =
      with_turn_effort(state, fn ->
        thinking_opts = LLMClient.thinking_config(state)

        llm_opts = [
          tools: tools_for_call,
          temperature: LLMClient.temperature(),
          max_tokens: max_response_tokens(),
          # Set by the reasoning-exhaustion recovery below. Process-scoped and
          # cleared when a generation ends on its own, exactly like
          # `:osa_bumped_max_tokens` - see `max_response_tokens/0`.
          thinking_disabled: Process.get(:osa_disable_thinking, false)
        ]

        llm_opts =
          if thinking_opts, do: Keyword.put(llm_opts, :thinking, thinking_opts), else: llm_opts

        llm_opts =
          if budget_note,
            do: Keyword.put(llm_opts, :budget_note, budget_note),
            else: llm_opts

        # A fast-routed step's answer may yet be discarded and re-asked of the
        # strong model (`maybe_reroute_fast_final_answer/4`). Streamed live, the
        # discarded answer was already on screen — and settled into the
        # terminal's scrollback, where nothing can take it back — so the strong
        # answer printed after it: the final answer twice. Hold it until the
        # verdict; `release_fast_step_text/3` puts it out when it stands.
        llm_opts =
          if routing.route == :fast,
            do: Keyword.put(llm_opts, :hold_text, true),
            else: llm_opts

        LLMClient.llm_chat_stream(state, context.messages, llm_opts)
      end)

    # Collect any streaming tool blocks that arrived during the LLM call
    streaming_ctx =
      drain_streaming_tool_blocks(Process.get(:osa_streaming_tool_ctx, streaming_ctx), state)

    Process.put(:osa_streaming_tool_ctx, streaming_ctx)

    duration_ms = System.monotonic_time(:millisecond) - start_time

    usage =
      case result do
        {:ok, resp} -> Map.get(resp, :usage, %{})
        _ -> %{}
      end

    # Siblings of `:usage`, not fields inside it, and they were being dropped
    # here. `ClaudeCli` publishes the CLI's authoritative `total_cost_usd` as
    # `:provider_cost_usd` and `CopilotCli` publishes `:provider_quota`; this
    # was the only point that held them, so accounting priced every CLI turn
    # from the rate card instead — `tokens x list price`, which is the wrong
    # number on a Max plan.
    billing_opts =
      case result do
        {:ok, resp} ->
          [
            provider_cost_usd: Map.get(resp, :provider_cost_usd),
            provider_quota: Map.get(resp, :provider_quota),
            requested_at: requested_at
          ]

        # A failed round-trip was still issued, and Anthropic bills the prompt
        # from `message_start` before the failure. The instant it was issued is
        # known either way, so it goes through either way.
        _ ->
          [requested_at: requested_at]
      end

    input_tokens = Map.get(usage, :input_tokens, 0)

    # TEMP measurement instrumentation (OSA_CONTEXT_TRACE=1). No-op when unset.
    OptimalSystemAgent.Agent.Loop.ContextTrace.usage(state.session_id, usage,
      iteration: state.iteration,
      duration_ms: duration_ms,
      state_message_count: length(state.messages || [])
    )

    # Record real token usage + cost for this LLM round-trip and accumulate it
    # into the per-session accounting (primitive #29). Also refreshes
    # last_input_tokens for context-pressure telemetry.
    cost_before = Map.get(state, :session_cost_usd) || 0.0
    state = Accounting.record(state, usage, billing_opts)
    # Same round-trip's output tokens, into the PER-TURN pacing counter
    # (`TurnBudget`) that the NEXT iteration's budget note reads. Separate
    # from `Accounting`, which is session-cumulative and never resets.
    TurnBudget.record(state.session_id, usage)

    # `/trace`: the same measured duration and usage as the `:llm_response`
    # emit below, plus what this round-trip added to the session's bill.
    OptimalSystemAgent.Agent.TurnTrace.record_llm(state.session_id, %{
      duration_ms: duration_ms,
      model: state.model,
      usage: usage,
      cost_usd: (Map.get(state, :session_cost_usd) || 0.0) - cost_before,
      ok: match?({:ok, _}, result)
    })

    # This generation's wall-clock time, for the regulation core's
    # reasoning-overflow signal (`Regulation.Signals`) — a reasoning-only
    # generation that ran unusually long and produced nothing is a shape none
    # of the tool-call-keyed doom-loop detectors can see, and the loop only
    # has ONE point where `duration_ms` is known: here.
    state = Map.put(state, :last_generation_ms, duration_ms)

    # A request that died mid-stream returns no usage (the `_ -> %{}` above is
    # right about what it was handed), but it was still billed: Anthropic
    # delivers the whole prompt cost in `message_start`, before the failure.
    # The provider stages that into the side ledger keyed on session id
    # (`Anthropic.stage_failed_request_spend/1`); this is the first point after
    # the call where we hold both the state and the session id, so bill it
    # here. A no-op when nothing was staged, which is every successful turn.
    state = Accounting.absorb_side_spend(state)

    Bus.emit(
      :llm_response,
      %{
        session_id: state.session_id,
        # `state.provider`/`state.model` are the ROUTED pair while this
        # request is in flight (see `StepRouter.apply/2` above) — the model
        # that genuinely answered, restored to the user's chosen pair right
        # after this block.
        provider: state.provider,
        model: state.model,
        routing_reason: to_string(routing.reason),
        duration_ms: duration_ms,
        usage: usage,
        agent: state.session_id
      },
      Observability.annotate(state, source: "agent.react_loop")
    )

    # Bridge REAL per-iteration token usage to the SSE topic the TUI listens on
    # (BUG: the live token counter never populated mid-turn). The streaming
    # `:done` path in LLMClient only bridges usage when the provider includes it
    # in the streaming terminator — many providers (and every non-streaming
    # round-trip) don't, so the TUI saw only the char-estimate. This fires for
    # EVERY completed round-trip with usage. `activity.set_tokens` accumulates by
    # delta and is idempotent for a repeated same-value emit, so a provider that
    # ALSO bridged via the streaming path is not double-counted.
    if is_map(usage) and usage != %{} do
      Phoenix.PubSub.broadcast(
        OptimalSystemAgent.PubSub,
        "osa:session:#{state.session_id}",
        {:osa_event,
         %{
           type: :llm_response,
           session_id: state.session_id,
           duration_ms: duration_ms,
           usage: %{
             input_tokens: Map.get(usage, :input_tokens, 0),
             output_tokens: Map.get(usage, :output_tokens, 0)
           }
         }}
      )
    end

    # OpenTelemetry GenAI chat-response span carrying real token usage
    # (no-op unless otel_enabled).
    Observability.otel_model_response(state, usage)

    Logger.info("[loop] LLM call completed in #{duration_ms}ms (#{input_tokens} input tokens)")

    # Put the user's chosen provider/model back now that the call, its
    # billing, and both `:llm_request`/`:llm_response` events are done —
    # every other mutation this call made to `state` (messages, tokens, the
    # accounting ledger) survives. From here on `state.provider`/`state.model`
    # are the session's real identity again, exactly as if routing had never
    # fired, so tool capability checks, the next iteration's context build,
    # and the status bar all see the model the user actually picked.
    state = restore_route.(state)

    # A fast-routed step must never DELIVER the turn's final answer — the
    # spec is "reading files, choosing the next read" on the cheap model,
    # "the final answer" on the model the user chose. A mechanical-looking
    # run of reads can still end in the model deciding it has everything it
    # needs and answering right there with no further tool call, and that
    # answer came from the wrong model. Discard it (it is never shown to the
    # user or folded into history) and re-ask the SAME messages of the
    # strong model — same prefix, so its cache still applies — before this
    # result reaches the normal truncation/stream-incomplete/handle_result
    # pipeline. The fast attempt is still billed and reported above (it
    # really ran); the strong re-ask is billed and logged here as the extra
    # cost this correction costs.
    {result, state} = maybe_reroute_fast_final_answer(routing, result, state, context)

    # A fast-routed call that flat-out FAILED (bad credentials, an
    # unavailable/retired model for this account, …) must not surface as a
    # user-visible error on a step that only exists to save money — re-ask
    # the strong model instead. See `maybe_reroute_fast_error/4`.
    {result, state} = maybe_reroute_fast_error(routing, result, state, context)

    # A stream that ended without its provider's own terminal marker (P2 audit
    # gap A) is handled FIRST and can short-circuit the rest of this pipeline
    # (a fresh retry or a marked-incomplete delivery) — see
    # `canonicalize_stream_incomplete/2`.
    case canonicalize_stream_incomplete(result, state) do
      {:continue, result, state} ->
        # Canonicalize the provider's stop reason BEFORE dispatch — see
        # `canonicalize_stop_reason/2`. Every truncation clause below matches on
        # OSA's canonical `"max_tokens"`, and without this only Anthropic ever
        # reached them.
        {result, state} = canonicalize_stop_reason(result, state, usage)

        handle_result(result, state, context)

      {:halted, outcome} ->
        outcome
    end
  end

  # ── Fast-routed final answer must come from the strong model ─────────────
  #
  # See `StepRouter` — routing only ever fires between iterations, on
  # EVIDENCE from the previous step's tool mix, because nothing before the
  # call knows what the model is about to do. Most of the time "mechanical
  # tool mix" evidence holds and the fast model asks for another read. It is
  # not guaranteed to: the fast model can just as validly decide it now has
  # enough to answer, with no further tool call — and that answer is the
  # turn's user-facing result, which the spec keeps on the strong model
  # unconditionally. This is the backstop for that case.
  defp maybe_reroute_fast_final_answer(
         %{route: :fast} = routing,
         {:ok, resp} = result,
         state,
         context
       )
       when is_map(resp) do
    if fast_final_answer_without_tools?(resp) do
      # The fast answer was held (`hold_text`), never shown: discarding it here
      # leaves nothing on screen to contradict the strong model's answer.
      Logger.info(
        "[route] #{routing.provider}:#{routing.model} answered with no tool calls — " <>
          "discarding it and re-asking #{state.provider}:#{state.model} (the strong model " <>
          "must produce the final answer, not the fast one)"
      )

      {redo_result, state, redo_duration_ms, redo_usage, redo_cost_usd} =
        redo_on_strong_model(state, context)

      emit_fast_reroute(
        state,
        routing,
        :final_answer,
        redo_duration_ms,
        redo_usage,
        redo_cost_usd
      )

      {redo_result, state}
    else
      # The fast step stands (it asked for tools, or was cut off): its held
      # narration goes on screen now, before the tool calls it precedes.
      release_fast_step_text(resp, state)
      {result, state}
    end
  end

  defp maybe_reroute_fast_final_answer(_routing, result, state, _context), do: {result, state}

  defp release_fast_step_text(resp, state) do
    case Map.get(resp, :content) do
      text when is_binary(text) -> LLMClient.release_held_text(state.session_id, text)
      _ -> :ok
    end
  end

  # A CLEAN final answer: real text, no tool calls, and not a cut-off stream
  # (`:stream_incomplete` responses are not "an answer" yet — the EXISTING
  # stream-incomplete/truncation recovery already owns those, downstream of
  # this check, and must run on whatever `result` this function returns).
  defp fast_final_answer_without_tools?(resp) do
    tool_calls = Map.get(resp, :tool_calls) || []
    content = Map.get(resp, :content)

    tool_calls == [] and
      not Map.get(resp, :stream_incomplete, false) and
      is_binary(content) and String.trim(content) != ""
  end

  # ── Fast-routed model unavailable (bad credentials/model, plan gap, …) ────
  #
  # By the time `result` reaches here, `LLMClient.llm_chat_stream`'s OWN
  # same-provider retry/backoff (`Resilience.with_retry` inside
  # `Registry.stream_with_fallback/5`) has already exhausted itself on the
  # fast model — this is not a transient blip the caller has not tried to
  # ride out. Redo the step on the strong model so the operator sees an
  # answer, not an error, on a step that was only routed to save money in the
  # first place. A NON-retryable reason (auth, model-not-found, the same
  # categories `FallbackChain.retryable_error?/1` already treats as config
  # errors rather than provider hiccups) additionally marks the pairing
  # unavailable — see `StepRouter.mark_unavailable/3` — so routing stops
  # spending a wasted attempt (plus this redo's latency) on it every
  # mechanical step for the rest of the run. A genuinely transient reason is
  # NOT marked: the pairing is worth trying again next time.
  defp maybe_reroute_fast_error(
         %{route: :fast} = routing,
         {:error, reason} = result,
         state,
         context
       ) do
    unless OptimalSystemAgent.Providers.FallbackChain.retryable_error?(reason) do
      OptimalSystemAgent.Providers.StepRouter.mark_unavailable(
        routing.provider,
        routing.model,
        reason
      )
    end

    Logger.info(
      "[route] #{routing.provider}:#{routing.model} failed (#{inspect(reason)}) — " <>
        "re-asking #{state.provider}:#{state.model} on the strong model for this step"
    )

    {redo_result, state, redo_duration_ms, redo_usage, redo_cost_usd} =
      redo_on_strong_model(state, context)

    emit_fast_reroute(
      state,
      routing,
      :fast_model_error,
      redo_duration_ms,
      redo_usage,
      redo_cost_usd
    )

    {redo_result, state}
  rescue
    e ->
      Logger.warning(
        "[route] fast-error reroute itself crashed: #{Exception.message(e)} — surfacing the " <>
          "original error instead of masking it with a second failure"
      )

      {result, state}
  end

  defp maybe_reroute_fast_error(_routing, result, state, _context), do: {result, state}

  # Shared by both reroutes above: re-ask the SAME messages of `state`'s
  # CURRENT provider/model (the strong pair — `restore_route` already ran
  # before either reroute is checked) and bill the extra round-trip for real.
  defp redo_on_strong_model(state, context),
    do: redo_step_on(state, context, state.provider, state.model)

  # General "re-ask the same messages on a DIFFERENT provider/model" — the
  # same mechanics `redo_on_strong_model/2` uses (billed for real, cache-safe
  # via `context.messages`), generalized so `watchdog_escalate/3` can send
  # one step to the advisor pair instead of the fast->strong pair those two
  # callers use. `state.provider`/`state.model` are restored to whatever they
  # were on ENTRY right after the call — this redo is scoped to ONE step, not
  # a permanent switch. For `redo_on_strong_model/2`'s own callers `provider`/
  # `model` already equal `state.provider`/`state.model`, so the restore is a
  # no-op there and this generalization changes nothing about their behavior.
  defp redo_step_on(state, context, provider, model) do
    restore_provider = state.provider
    restore_model = state.model
    call_state = %{state | provider: provider, model: model}

    redo_start = System.monotonic_time(:millisecond)
    redo_requested_at = DateTime.utc_now()

    redo_result =
      with_turn_effort(call_state, fn ->
        thinking_opts = LLMClient.thinking_config(call_state)
        tools_for_call = ToolFilter.filter(call_state.tools, call_state)

        llm_opts = [
          tools: tools_for_call,
          temperature: LLMClient.temperature(),
          max_tokens: max_response_tokens(),
          thinking_disabled: Process.get(:osa_disable_thinking, false)
        ]

        llm_opts =
          if thinking_opts, do: Keyword.put(llm_opts, :thinking, thinking_opts), else: llm_opts

        # SAME messages the previous attempt just saw (`context.messages`, not
        # rebuilt) — the point is that the new model's own prefix cache (if
        # any) still applies to this re-ask.
        LLMClient.llm_chat_stream(call_state, context.messages, llm_opts)
      end)

    redo_duration_ms = System.monotonic_time(:millisecond) - redo_start

    redo_usage =
      case redo_result do
        {:ok, redo_resp} -> Map.get(redo_resp, :usage, %{})
        _ -> %{}
      end

    redo_billing_opts =
      case redo_result do
        {:ok, redo_resp} ->
          [
            provider_cost_usd: Map.get(redo_resp, :provider_cost_usd),
            provider_quota: Map.get(redo_resp, :provider_quota),
            requested_at: redo_requested_at
          ]

        _ ->
          [requested_at: redo_requested_at]
      end

    # Billed for real — the redo is a genuine second round-trip, not just a
    # log line. `absorb_side_spend/1` mirrors the primary call's handling of
    # a request billed on the wire before it errored.
    state = Accounting.record(call_state, redo_usage, redo_billing_opts)
    state = Accounting.absorb_side_spend(state)
    state = %{state | provider: restore_provider, model: restore_model}

    redo_cost_usd = OptimalSystemAgent.Agent.Pricing.cost(model, redo_usage)

    {redo_result, state, redo_duration_ms, redo_usage, redo_cost_usd}
  end

  # Second-trip escalation for the reasoning watchdog — resolve the advisor
  # pair (falls back to the session's own model at high effort when no
  # separate advisor is configured — see `Advisor.resolve_pair/1`) and redo
  # THIS step on it, then run the redo through the SAME normalization
  # (`canonicalize_stream_incomplete/2`, `canonicalize_stop_reason/3`) the
  # primary call in `do_iteration/1` gets before handing the result back into
  # `handle_result/3` — this call happens deep inside `handle_result/3`
  # itself, past the point `do_iteration/1` would normally do that.
  defp watchdog_escalate(state, context, cause) do
    # Respect the SAME `advisor_enabled` toggle `Advisor.consult/3` and
    # `maybe_auto_consult/3` already honor — an operator who turned the
    # advisor off must not have this path reach for it anyway (`resolve_pair/1`
    # itself does not gate on that setting; `enabled?/1` is the check).
    pair =
      if OptimalSystemAgent.Agent.Loop.Advisor.enabled?(state) do
        OptimalSystemAgent.Agent.Loop.Advisor.resolve_pair(state)
      end

    {esc_provider, esc_model, source} = pair || {state.provider, state.model, :none}

    if {esc_provider, esc_model} != {state.provider, state.model} do
      Logger.warning(
        "[loop] Escalating iteration #{state.iteration} to the advisor model " <>
          "#{esc_provider}:#{esc_model} (#{source}) after a repeated reasoning loop (#{cause})"
      )
    else
      Logger.warning(
        "[loop] No distinct advisor model available — retrying #{state.provider}:#{state.model} " <>
          "once more (thinking off) after a repeated reasoning loop (#{cause})"
      )
    end

    {redo_result, state, _duration_ms, _usage, _cost_usd} =
      redo_step_on(state, context, esc_provider, esc_model)

    case canonicalize_stream_incomplete(redo_result, state) do
      {:continue, redo_result, state} ->
        usage =
          case redo_result do
            {:ok, redo_resp} -> Map.get(redo_resp, :usage, %{})
            _ -> %{}
          end

        {redo_result, state} = canonicalize_stop_reason(redo_result, state, usage)
        handle_result(redo_result, state, context)

      {:halted, outcome} ->
        outcome
    end
  end

  defp emit_fast_reroute(state, routing, reroute_reason, duration_ms, usage, cost_usd) do
    payload = %{
      event: :fast_final_answer_reroute,
      reroute_reason: reroute_reason,
      session_id: state.session_id,
      iteration: state.iteration,
      fast_provider: to_string(routing.provider),
      fast_model: routing.model,
      strong_provider: to_string(state.provider),
      strong_model: state.model,
      duration_ms: duration_ms,
      usage: usage,
      cost_usd: cost_usd
    }

    Bus.emit(:system_event, payload)

    if is_binary(state.session_id) and state.session_id != "" do
      Phoenix.PubSub.broadcast(
        OptimalSystemAgent.PubSub,
        "osa:session:#{state.session_id}",
        {:osa_event, Map.put(payload, :type, :system_event)}
      )
    end

    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  # ── Truncation ingest ─────────────────────────────────────────────────────
  #
  # Seven providers, seven spellings of "you ran out of output tokens":
  # Anthropic `max_tokens`, OpenAI-compat `length`, OpenAI Responses
  # `max_output_tokens`, Ollama `length` (as `done_reason`), Gemini
  # `MAX_TOKENS`, Bedrock `max_tokens`, Cohere `MAX_TOKENS`. The clauses below
  # were written against Anthropic's spelling alone, so on OSA's DEFAULT
  # provider (Ollama) truncation recovery was unreachable — measured on
  # `bench/terminalbench/runs/osa-tb20-full89-f6981b61`, where `regex-chess`
  # delivered a mid-sentence fragment as its final answer after a generation
  # that stopped at exactly the 32,768-token ceiling.
  #
  # One place translates the dialect into OSA's canonical `"max_tokens"`; the
  # provider's own word is preserved in `:stop_reason_raw` so telemetry and
  # logs can name what actually came back. Pattern matching stays exhaustive
  # and guard-safe (no function calls in guards) because the value is
  # normalized before dispatch rather than during it.
  defp canonicalize_stop_reason({:ok, resp}, state, usage) when is_map(resp) do
    # A ceiling stop reason (Anthropic "max_tokens" / OpenAI-compat "length" /
    # Gemini "MAX_TOKENS" / …) routes into the BOUNDED recovery below (the
    # handle_result max_tokens clauses): up to two budget-doubling retries, then
    # a terminal INCOMPLETE / no-answer message.
    #
    # This now covers the EMPTY case too — a reasoning model (grok-4.6, the
    # OpenRouter reasoners) that burns its whole output budget on hidden
    # reasoning and returns no visible content. That case used to be excluded
    # here so the reasoning-only doom-loop guard would count it — but in an
    # ATTENDED session that guard's halt is suppressed, so an empty+`length`
    # generation nudge-looped forever at the same starved budget (reported:
    # "grok thinks for a bit then just stops"). Routing it through the bounded
    # recovery raises the ceiling (the model may then have room to answer) and,
    # failing that, terminates with an honest message — a halt that the
    # suppression cannot defeat, and which the empty-aware branches in the
    # max_tokens clauses tailor for "no answer produced". Content-ful truncation
    # (a long answer cut off mid-output) is unchanged.
    if StopReason.truncated?(resp) do
      raw = StopReason.raw(resp) || "unknown"
      output_tokens = Map.get(usage || %{}, :output_tokens, 0)

      # LOUD, not debug. Every defect found in this arm of the codebase had
      # been silent; a generation that was cut off is the single condition
      # under which OSA is most likely to present a wrong answer confidently.
      Logger.warning(
        "[loop] TRUNCATED generation — provider stopped at the output ceiling " <>
          "(stop_reason=#{raw}, output_tokens=#{output_tokens}, " <>
          "max_tokens=#{max_response_tokens()}, effort=#{Effort.current()}, " <>
          "iteration=#{state.iteration}, session=#{state.session_id}). " <>
          "This is NOT a complete answer."
      )

      Bus.emit(:system_event, %{
        event: :response_truncated,
        session_id: state.session_id,
        reason: :detected,
        stop_reason: raw,
        output_tokens: output_tokens,
        max_tokens: max_response_tokens(),
        effort: to_string(Effort.current()),
        iteration: state.iteration
      })

      resp =
        resp
        |> Map.put(:stop_reason, "max_tokens")
        |> Map.put(:stop_reason_raw, raw)

      # Counted on state so `turn_end` can report it next to `effort` and
      # `reasoning`, and so the reasoning-only doom-loop guard can tell "the
      # model stopped calling tools" from "the model was cut off".
      state =
        state
        |> Map.put(:turn_truncated, true)
        |> Map.put(:truncations, Map.get(state, :truncations, 0) + 1)

      {{:ok, resp}, state}
    else
      # A generation that ended on its own clears the flag — the guard must
      # only excuse the generation that was ACTUALLY cut off, not every
      # generation after the first truncation of the turn.
      #
      # It also RETIRES any bumped output ceiling. `Process.put(:osa_bumped_
      # max_tokens, …)` is process-scoped and had no expiry, so a single
      # truncation doubled the ceiling for the rest of the session — every
      # subsequent generation, truncated or not, billed at up to 64,000 output
      # tokens. The bump exists to recover a specific cut-off generation; once
      # the model has produced a complete one, the recovery is over and the
      # configured ceiling is the right one again.
      Process.delete(:osa_bumped_max_tokens)
      Process.delete(:osa_disable_thinking)

      # The reasoning watchdog's retry/escalation just landed — this
      # generation ended on its own, with no further trip. Tell the user it
      # resolved (`watchdog_trips` names WHICH mode got it there) and let a
      # later, unrelated step in this same turn earn a fresh "just retry"
      # attempt instead of jumping straight to escalation again.
      state =
        case Map.get(state, :watchdog_trips, 0) do
          0 ->
            state

          trips ->
            mode =
              if trips == 1,
                do: "retrying with thinking off",
                else: "escalating to a stronger model"

            OptimalSystemAgent.Agent.Loop.Regulation.Pain.reasoning_loop_recovered(
              state.session_id,
              "resolved: the reasoning loop cleared after #{mode}"
            )

            Map.put(state, :watchdog_trips, 0)
        end

      {{:ok, resp}, Map.put(state, :turn_truncated, false)}
    end
  end

  defp canonicalize_stop_reason(result, state, _usage), do: {result, state}

  # ── Gap A: a stream that ended without its provider's terminal marker ─────
  #
  # `providers/ollama.ex`, `providers/openai_compat.ex` and
  # `providers/anthropic.ex` each now flag `:stream_incomplete` on the `:done`
  # result when their connection closed cleanly (no HTTP/transport error)
  # WITHOUT ever seeing the protocol's own confirmation the response was
  # finished — Ollama's `done: true`, OpenAI-compatible's `data: [DONE]`,
  # Anthropic's `message_stop`. Before that, all three finalized identically
  # to a clean stop: a dropped connection, a proxy timeout or a truncating
  # gateway was indistinguishable from the model finishing on its own, and the
  # fragment was delivered as the answer.
  #
  # Recovery mirrors the one-way-door rule the rest of the loop already lives
  # by (`Resilience.output_observed?/0`, `mark_output_observed/0`): if NOTHING
  # reached the user yet — no visible text, no reasoning, no tool call — the
  # request is retried once, fresh, because there is nothing to duplicate.
  # Once anything has been shown, a blind retry would re-run the request
  # against a transcript the user already partly saw (and could re-execute a
  # tool that already ran), so the answer is instead delivered MARKED as cut
  # short — the same delivery contract `deliver_truncated_incomplete/2` uses
  # for a token-ceiling truncation, a different cause.
  #
  # A response that also carries tool calls is a third case: those calls
  # finished streaming and parsed as complete, well-formed JSON before the
  # connection died (a mid-argument cutoff never produces one), so they are
  # trustworthy and are NOT discarded — dropping them here would be the same
  # data-loss defect the truncated-tool-call guard below exists to prevent.
  # They are let through to the normal tool-call path unless the shared
  # recovery budget is already spent.
  #
  # Every branch spends the shared per-turn recovery budget
  # (`spend_recovery/2`, P2 audit gap C) — this is one more way a turn can
  # fail to converge, and it must count against the same ceiling as every
  # other failure-recovery path.
  defp canonicalize_stream_incomplete({:ok, resp}, state) when is_map(resp) do
    if Map.get(resp, :stream_incomplete, false) do
      content = Map.get(resp, :content) || ""
      tool_calls = Map.get(resp, :tool_calls) || []
      reasoning = Map.get(resp, :reasoning) || ""
      thinking_blocks = Map.get(resp, :thinking_blocks) || []

      nothing_shown? =
        String.trim(to_string(content)) == "" and tool_calls == [] and
          String.trim(to_string(reasoning)) == "" and thinking_blocks == []

      Logger.warning(
        "[loop] Stream ended WITHOUT its provider's terminal marker (no done:true / " <>
          "[DONE] / message_stop) — treating as CUT OFF, not a clean finish " <>
          "(iteration #{state.iteration}, session #{state.session_id}, " <>
          "nothing_shown=#{nothing_shown?}, tool_calls=#{length(tool_calls)})"
      )

      Bus.emit(:system_event, %{
        event: :response_truncated,
        session_id: state.session_id,
        reason: :stream_incomplete,
        nothing_shown: nothing_shown?,
        tool_calls: length(tool_calls),
        iteration: state.iteration
      })

      case spend_recovery(state, "a stream that ended without its terminal marker") do
        {:exhausted, state} ->
          {:halted, deliver_stream_cut_short(resp, state)}

        {:ok, state} ->
          cond do
            nothing_shown? ->
              Logger.info(
                "[loop] Stream-incomplete retry — nothing reached the user yet, reissuing " <>
                  "the request fresh (session #{state.session_id})"
              )

              {:halted, run(state)}

            tool_calls != [] ->
              {:continue, {:ok, resp}, state}

            true ->
              {:halted, deliver_stream_cut_short(resp, state)}
          end
      end
    else
      {:continue, {:ok, resp}, state}
    end
  end

  defp canonicalize_stream_incomplete(result, state), do: {:continue, result, state}

  # Deliver a stream-cut-short response MARKED as incomplete, exactly like
  # `deliver_truncated_incomplete/2` does for a token-ceiling truncation — the
  # partial text already reached the user (or the recovery budget ran out), so
  # it is preserved, not discarded, with the cut-off noted for both the reader
  # and the model's own next turn.
  defp deliver_stream_cut_short(resp, state) do
    content = Map.get(resp, :content) || ""

    Logger.error(
      "[loop] Stream cut off without a terminal marker — delivering it MARKED as " <>
        "incomplete rather than as a finished answer (session: #{state.session_id})"
    )

    marked =
      if String.trim(content) == "" do
        "[INCOMPLETE: the connection to the model ended before it confirmed the response " <>
          "was finished, and no answer had reached you yet. Please retry the request.]"
      else
        String.trim_trailing(content) <>
          "\n\n[INCOMPLETE: the connection to the model ended before it confirmed this " <>
          "response was finished. Treat it as a fragment, not a completed answer.]"
      end

    finish_turn(marked, state)
  end

  # ── Gap C: one shared per-turn recovery budget ─────────────────────────────
  #
  # Every failure-recovery path in this module used to own its own counter, or
  # none: `overflow_retries` bounds a token-ceiling truncation at 2,
  # `ToolArgValidator`'s reask cap bounds ONE tool's malformed arguments at 2
  # and resets to zero the moment that tool validates cleanly once, the idle-
  # timeout retry is bounded at 2 — and the truncated-tool-calls path (below)
  # carried NO counter at all, recursing straight into `run/1` and never
  # touching `continue_after_tools/4`, where the doom-loop detectors
  # (`DoomLoop.check/3`) actually run. A model that alternates between two
  # DIFFERENT malformed tool calls, or between a truncation and an invalid
  # call, could recover-and-fail indefinitely: each individual counter resets
  # on its own success and none of them see the others.
  #
  # `recovery_attempts` is ONE counter, spent by EVERY recovery path: a
  # truncation with or without tool calls, a cut-off stream (see
  # `canonicalize_stream_incomplete/2` above), and a REASK/terminal tool-
  # argument error surfacing out of `ToolArgValidator` (counted in
  # `continue_after_tools/4`, where every tool result already passes through).
  # Reset once per user turn in `TurnPipeline.reset_per_turn_fields/1` — never
  # mid-turn, so an attempt spent recovering from one failure kind is never
  # "given back" by succeeding at something unrelated.
  @max_recovery_attempts 6

  @spec spend_recovery(map(), String.t()) :: {:ok, map()} | {:exhausted, map()}
  defp spend_recovery(state, kind) do
    used = Map.get(state, :recovery_attempts, 0)
    OptimalSystemAgent.Agent.TurnTrace.record_recovery(state.session_id, :loop_recovery, kind)

    if used >= @max_recovery_attempts do
      Logger.warning(
        "[loop] Per-turn recovery budget EXHAUSTED (#{used}/#{@max_recovery_attempts}, " <>
          "attempting to recover from: #{kind}) — ending the turn instead of another " <>
          "recovery attempt (session #{state.session_id})"
      )

      {:exhausted, state}
    else
      {:ok, Map.put(state, :recovery_attempts, used + 1)}
    end
  end

  # Generic "the shared recovery budget ran out" halt — used where there is no
  # single fragment of partial content worth preserving verbatim (unlike
  # `deliver_stream_cut_short/2` / `deliver_truncated_incomplete/2`, which
  # mark and keep the model's partial text).
  defp halt_recovery_exhausted(state, reason_text) do
    Bus.emit(:system_event, %{
      event: :recovery_budget_exhausted,
      session_id: state.session_id,
      reason: reason_text,
      recovery_attempts: Map.get(state, :recovery_attempts, 0),
      iteration: state.iteration
    })

    TerminalSource.halt(
      "Stopped: hit the per-turn recovery limit (#{@max_recovery_attempts} attempts) while " <>
        "trying to recover from #{reason_text}. Repeated attempts were not converging, so " <>
        "this turn is ending instead of continuing to retry.",
      state,
      :control
    )
  end

  # Max tokens recovery — response was truncated, bump limit and retry.
  #
  # GUARD (finding-1 data-loss fix): only handle the no-tool-call truncation
  # here. If the truncated turn ALSO carries tool calls, those may have already
  # run eagerly via the StreamingToolExecutor; injecting only the assistant
  # content and re-running would orphan the completed task and re-execute the
  # side effect. Let that case fall through to the reconciliation clause below,
  # which keeps already-streamed results and fails only the truncated call.
  defp handle_result({:ok, %{stop_reason: "max_tokens"} = resp}, state, _context)
       when state.overflow_retries < 2 and
              (not is_map_key(resp, :tool_calls) or
                 is_nil(:erlang.map_get(:tool_calls, resp)) or
                 :erlang.map_get(:tool_calls, resp) == []) do
    content = Map.get(resp, :content, "")

    # P2-18: an EMPTY (reasoning-only) generation that hit the output ceiling
    # gets ONE overflow retry, not two. A model that spent its whole budget
    # thinking and produced no answer rarely converges on a second doubling, so
    # hand it straight to the incomplete-delivery path instead of paying for
    # another max-length round. Content-ful truncation still gets both retries.
    cond do
      String.trim(to_string(content)) == "" and state.overflow_retries >= 1 ->
        deliver_truncated_incomplete(resp, state)

      true ->
        # Shared per-turn recovery budget (P2 audit gap C): this clause's own
        # `overflow_retries < 2` guard bounds THIS failure kind alone. A turn
        # that also spent recovery attempts on OTHER kinds this turn (a
        # cut-off stream, an invalid tool call) can still be at its shared
        # ceiling even though `overflow_retries` has room left.
        case spend_recovery(state, "a response truncated at the output ceiling") do
          {:exhausted, state} -> deliver_truncated_incomplete(resp, state)
          {:ok, state} -> handle_max_tokens_continuation(resp, state, content)
        end
    end
  end

  # TRUNCATION, CONTINUATION BUDGET EXHAUSTED — the last honest stop.
  #
  # The clause above continues a truncated generation twice, doubling the
  # ceiling each time (32,768 → 64,000, the cap). Past that, continuing again
  # is an unbounded spend on a generation that has already shown it will not
  # converge — output tokens are the expensive half, and this is the exact
  # shape of a runaway.
  #
  # But the alternative is NOT to hand the fragment over as the answer. That is
  # precisely the defect: on `regex-chess` the delivered "final answer" was one
  # mid-sentence clause — "Let me investigate the en-passant behavior in
  # python-chess…" — after a 350,880-character thinking block, and the
  # deliverable was never written. A truncated fragment presented as complete
  # is worse than no answer, because nothing downstream can tell.
  #
  # So the content is delivered MARKED. The marker is appended, never
  # substituted: the partial text is often most of a real answer and throwing
  # it away loses genuine work. What must not survive is the impression that it
  # is finished.
  defp handle_result({:ok, %{stop_reason: "max_tokens"} = resp}, state, _context)
       when not is_map_key(resp, :tool_calls) or
              (is_map_key(resp, :tool_calls) and
                 (is_nil(:erlang.map_get(:tool_calls, resp)) or
                    :erlang.map_get(:tool_calls, resp) == [])) do
    deliver_truncated_incomplete(resp, state)
  end

  # TRUNCATED-MESSAGE tool-call guard (PI primitive — correctness).
  #
  # When a model response is cut off by the token limit, the provider can hand
  # back tool-call JSON that happens to parse as valid while its arguments are
  # actually partial. Executing it would run a tool with WRONG/partial input.
  # Per PI's pattern, when the stop reason signals truncation (Anthropic
  # "max_tokens" / OpenAI-compat "length") and the message carries tool calls,
  # FAIL every tool call instead of executing any, then return a continuation
  # directive so the model re-emits complete calls.
  #
  # Ordered after the max_tokens bump-and-retry clause above: a first-pass
  # "max_tokens" truncation still gets a larger budget there (it drops the
  # partial tool calls); this clause catches the tool-call cases that one does
  # not — OpenAI-compat "length", or "max_tokens" past the overflow-retry cap.
  defp handle_result(
         {:ok, %{tool_calls: tool_calls, stop_reason: stop_reason} = resp},
         state,
         _context
       )
       when is_list(tool_calls) and tool_calls != [] and stop_reason in ["max_tokens", "length"] do
    Logger.warning(
      "[loop] Truncated response (stop_reason=#{stop_reason}) carried #{length(tool_calls)} " <>
        "tool call(s) — failing all to avoid executing partial arguments; requesting re-emit"
    )

    # Typed observability event (item 7) so the truncated-tool-call re-emit path
    # is visible to the TUI/analytics instead of a silent re-call.
    Bus.emit(:system_event, %{
      event: :response_truncated,
      session_id: state.session_id,
      reason: :tool_call_reemit,
      stop_reason: stop_reason,
      iteration: state.iteration
    })

    # Shared per-turn recovery budget (P2 audit gap C). This path used to
    # carry NO counter of its own at all — a model that kept re-truncating
    # over the same tool call could re-emit forever.
    case spend_recovery(state, "a response truncated mid tool-call") do
      {:exhausted, state} ->
        halt_recovery_exhausted(state, "a response repeatedly truncated mid tool-call")

      {:ok, state} ->
        handle_truncated_tool_calls(resp, tool_calls, stop_reason, state)
    end
  end

  # No tool calls — final response or behavioural nudge

  # Mid-conversation steering is sent as `user`, not `system`.
  #
  # Anthropic rejects a `system` message that follows assistant TEXT:
  #
  #     messages.N: role 'system' must follow a 'user' message or an
  #     assistant message ending in a server tool result
  #
  # Bisected against the live API: after a tool result it is accepted; after an
  # assistant text answer it is a hard 400. Gemini behaves the same way. Every
  # site below appends `[assistant(text), steer]`, so on those two families the
  # request failed — meaning OSA's auto-continue, zero-tool gate and
  # verification gate NEVER RAN AT ALL there. The harness had been developed
  # against model families that happen to tolerate an invalid shape.
  #
  # `user` is also the honest role: these are instructions injected into the
  # conversation, not part of the system prompt. The same correction was made
  # to the compaction boundary for a related reason — a leading `system`
  # message was being absorbed into Anthropic's system block behind the cache
  # breakpoints.
  #
  # Note for compaction: turn boundaries are counted at `role: "user"`, so
  # these injected steers now register as boundaries. That is consistent with
  # how the compact boundary is already handled.
  #
  # All handle_result/3 clauses are grouped before the supporting helpers.
  defp handle_result({:ok, %{content: content, tool_calls: []} = resp}, state, _context) do
    # Capture whether the model produced NO visible answer (pure reasoning / an
    # empty generation) BEFORE we substitute a "..." placeholder. This is what
    # distinguishes a genuine reasoning-only spin (wasted generation) from a
    # normal final text answer — the reasoning-only doom-loop guard keys on it.
    visible_empty? = is_nil(content) or String.trim(content) == ""
    content = if is_nil(content) or String.trim(content) == "", do: "...", else: content

    content =
      if Scratchpad.inject?(state) do
        Scratchpad.process_response(content, state.session_id)
      else
        content
      end

    content = if String.trim(content) == "", do: "...", else: content

    # Computed once, before the `cond`, because the clause needs BOTH the
    # boolean and the reason it fired, and a `cond` clause cannot bind.
    announcement = Guardrails.announcement_continue(content, state.messages)
    announcement_spent = Map.get(state, :announcement_continues, 0)

    # Captured BEFORE `maybe_wait_for_user/2` so the halt clause below can tell
    # a goal this call JUST paused (real news, worth surfacing) apart from one
    # that was already dormant-paused before this turn even started (a
    # unrelated Q&A turn must not have its own answer stomped by a stale
    # pause notice — see the halt clause's own comment).
    goal_was_driving? = GoalTracker.continue?(state.session_id)

    state =
      if not Cancellation.cancelled?(state.session_id) do
        GoalVerifier.maybe_wait_for_user(state, content)
      else
        state
      end

    # An exhausted cap must be LOUD. One nudge is the whole budget, so this
    # backstop is done — and "the model announced again after being told" and
    # "the model reported a result" are different endings that used to look
    # identical from outside. Emitted before the `cond` so it is recorded even
    # though the announcement clause below will decline; a LATER clause
    # (`VerificationGate`, the reasoning-only backstop) may still continue the
    # turn for a reason of its own, which is why this says only that the
    # announcement budget is spent, not that the turn is over.
    if match?({:continue, _}, announcement) and
         announcement_spent >= @max_announcement_continues do
      {:continue, reason} = announcement

      Logger.info(
        "[loop] Announcement backstop EXHAUSTED (#{reason}) — the answer still announces " <>
          "the next action after #{announcement_spent} nudge(s); this backstop will not " <>
          "continue it again (iteration #{state.iteration})"
      )

      Bus.emit(:system_event, %{
        event: :announcement_continue_exhausted,
        session_id: state.session_id,
        reason: reason,
        iteration: state.iteration,
        nudges_spent: announcement_spent,
        answer_preview: String.slice(content, 0, 200)
      })
    end

    # P0-2: the user asked to stop mid-turn (typed a dominant stop, Esc, or
    # POST /cancel). The current generation has already streamed; do NOT re-drive
    # it through any continuation clause below. Computed once so the guard clause
    # at the top of the `cond` short-circuits every re-driving branch in one
    # place. `run/1`'s own cancel check finalises the interrupt if `finish_turn`
    # then tries to continue via a stop hook.
    cancelled? = Cancellation.cancelled?(state.session_id)

    cond do
      cancelled? ->
        Logger.info(
          "[loop] Cancelled during final generation - finishing on the answer in hand " <>
            "instead of re-driving (iteration #{state.iteration})"
        )

        finish_turn(content, state)

      # The triage above (`maybe_wait_for_user/2`) decided the next useful action
      # belongs to the human, so the turn stops here and returns the waiting
      # notice instead of the answer.
      #
      # `content` is appended FIRST, because the answer has already streamed to
      # the user and `Loop.run_and_reply/1` records only the RETURNED string as
      # this turn's assistant message. Halting on the bare state wrote
      # "Waiting for your decision - not complete." into the transcript in the
      # place of the answer the user had just read: it was absent from
      # `state.messages`, absent from the persisted session, and absent from
      # context after `/goal approve` — the model resumed with no record of what
      # it had proposed, asked to act on an approval of something it could no
      # longer see. Every sibling clause in this `cond` appends the answer before
      # it continues; a clause that stops must do the same before it stops.
      #
      # `goal_was_driving?` scopes this to a FRESH transition — the SAME guard
      # the sibling `:paused` clause below already uses, for the identical
      # reason. Unscoped, this fired whenever the goal was ALREADY
      # `:awaiting_user` from an EARLIER turn too, so a genuine new user
      # message — one directly answering the pending question in plain chat,
      # not `/goal approve`/`/goal reject` — got its own on-topic reply
      # discarded and replaced with the same static "waiting for your
      # decision" notice every time, no matter what it said. A goal already
      # dormant-awaiting before this turn even started must let THIS turn's
      # real answer through; the pending decision is unaffected either way
      # (only `/goal approve`/`/goal reject` resolves it).
      goal_was_driving? and GoalTracker.awaiting_user?(state.session_id) ->
        state = %{state | messages: state.messages ++ [%{role: "assistant", content: content}]}

        TerminalSource.halt(GoalTracker.waiting_message(state.session_id), state, :control)

      # `maybe_wait_for_user/2` (just above) is the ONE reverify path that can
      # transition a goal to `:paused` without ever passing back through the
      # top of `run/1` — its sibling, the tool-called path, always re-enters
      # `run/1` after `GoalVerifier.maybe_gate/1`, where the `iter > 0 and
      # GoalTracker.paused?/1` clause already halts with the reason and gaps.
      # This one does not recurse: it falls straight through this SAME `cond`
      # toward `finish_turn`, so before this clause a goal the panel just
      # auto-paused (a real, unresolved-gaps stall or a persistently off-track
      # verdict) surfaced NOTHING but the model's own last line of text — the
      # exact silent-circling defect this halt closes.
      #
      # Scoped to a FRESH transition (`goal_was_driving?`, captured before
      # `maybe_wait_for_user/2` ran): a goal already dormant-paused before this
      # turn started must not have this turn's real answer to an unrelated
      # question stomped by a stale pause notice — see the "never swallows a
      # fresh turn" precedent in `goal_pause_halt_message/2`'s call site.
      goal_was_driving? and GoalTracker.paused?(state.session_id) ->
        snap = GoalTracker.snapshot(state.session_id)
        reason = Map.get(snap || %{}, :pause_reason, :no_progress)
        gaps = Map.get(snap || %{}, :last_gaps, []) || []

        Logger.info(
          "[loop] Goal auto-paused (#{reason}) after a tool-call-free reverify round " <>
            "(iteration #{state.iteration})"
        )

        Bus.emit(:system_event, %{
          event: :goal_auto_paused,
          session_id: state.session_id,
          iteration: state.iteration,
          reason: reason,
          gaps: gaps
        })

        state = %{state | messages: state.messages ++ [%{role: "assistant", content: content}]}

        TerminalSource.halt(goal_pause_halt_message(reason, gaps), state, :control)

      prose_continue?(state) and state.auto_continues < 2 and
          Guardrails.wants_to_continue?(content) ->
        Logger.info(
          "[loop] Auto-continue: model described intent without tool calls (nudge #{state.auto_continues + 1}/2)"
        )

        nudge = %{
          role: "user",
          content:
            "[System: You described what you would do but did not call any tools. " <>
              "EXECUTE by calling the appropriate tools NOW. " <>
              "Give a brief 1-line status of what you're doing, then call the tools. " <>
              "Do NOT narrate step-by-step — just act. Example: " <>
              "\"Checking project structure.\" then call dir_list + file_read.]"
        }

        state = %{
          state
          | messages: state.messages ++ [%{role: "assistant", content: content}, nudge],
            auto_continues: state.auto_continues + 1,
            iteration: state.iteration + 1
        }

        # P0-4: this continuation follows a COMPLETE answer, so mint a fresh
        # message segment before the next generation streams - otherwise the two
        # generations weld into one buffer with no boundary for the TUI.
        LLMClient.start_new_message_segment()
        run(state)

      prose_continue?(state) and state.auto_continues < 3 and Guardrails.code_in_text?(content) ->
        Logger.info(
          "[loop] Coding nudge: model wrote code in markdown instead of calling file_write/file_edit (nudge #{state.auto_continues + 1}/3)"
        )

        nudge = %{
          role: "user",
          content:
            "[CRITICAL: You wrote code in markdown instead of using a tool. " <>
              "You MUST call file_write with the code as content to create the file. " <>
              "Do NOT output code in your response text — call the file_write tool NOW.]"
        }

        state = %{
          state
          | messages: state.messages ++ [%{role: "assistant", content: content}, nudge],
            auto_continues: state.auto_continues + 1,
            iteration: state.iteration + 1
        }

        # P0-4: fresh message segment before the next generation - see the
        # auto-continue clause above.
        LLMClient.start_new_message_segment()
        run(state)

      prose_continue?(state) and
        Map.get(state, :zero_tool_gate_prompts, 0) < @max_zero_tool_gate_prompts and
          Guardrails.needs_verification_gate?(state) ->
        Logger.info(
          "[loop] Verification gate: iteration #{state.iteration}, task context present, zero successful tools — injecting verification"
        )

        verification = %{
          role: "user",
          content:
            "[System: VERIFICATION REQUIRED — You completed #{state.iteration} iterations with a task/goal " <>
              "but executed zero tools successfully. Before returning a final response, verify your answer: " <>
              "use at least one tool (e.g. file_read, dir_list, shell_execute) to confirm your response is accurate. " <>
              "Do NOT return a final answer without tool-backed evidence.]"
        }

        state =
          %{
            state
            | messages: state.messages ++ [%{role: "assistant", content: content}, verification],
              iteration: state.iteration + 1,
              auto_continues: 2
          }
          |> Map.put(
            :zero_tool_gate_prompts,
            Map.get(state, :zero_tool_gate_prompts, 0) + 1
          )

        # P0-4: fresh message segment before the next generation - see the
        # auto-continue clause above.
        LLMClient.start_new_message_segment()
        run(state)

      # `content` is passed so the gate can read the explicit
      # `NO_RUNNABLE_TEST:` escape out of the answer the turn would end on.
      #
      # P1-12: if the answer is a user-directed question/choice, it is a genuine
      # finish - do NOT re-drive it through the gate, let the user answer.
      # P0-3: once the gate has spent its per-directive iteration budget, stop
      # re-driving via the gate (like the NO_RUNNABLE_TEST escape) and let the
      # turn finish - one directive can never fuel an unbounded rabbit hole.
      VerificationGate.needs_verification?(state, content) and
        not user_directed_question?(content) and
          not gate_budget_exhausted?(state) ->
        {directive, state} = VerificationGate.build_directive(state, content)

        # Record the iteration the FIRST gate directive of this (unsatisfied)
        # sequence fired at, so `gate_budget_exhausted?/1` can bound how long the
        # model may chase it. `put_new` keeps the original marker across re-fires;
        # it is cleared on an accepted finish and at turn start.
        state = Map.put_new(state, :gate_directive_iteration, state.iteration)

        state = %{
          state
          | messages: state.messages ++ [%{role: "assistant", content: content}, directive],
            iteration: state.iteration + 1
        }

        # P0-4: fresh message segment before the next generation - see the
        # auto-continue clause above.
        LLMClient.start_new_message_segment()
        run(state)

      # Announcement backstop: the answer ANNOUNCES the next action instead of
      # reporting a result — "I have enough understanding. Let me write the
      # implementation now." — and then the turn ends and nothing writes it.
      #
      # This is NOT `prose_continue?`. That flag gates three clauses that key on
      # wording alone and fire on ordinary explanatory prose, which is why it is
      # off by default and stays off. `announcement_only?/1` is the conjunction
      # of that wording with brevity, and that conjunction is the shipped
      # `announced_next_action` detector: 9 of 34 model failures, 0 of 49 solves
      # on the reference run (`docs/research/failure-taxonomy.md` §7).
      #
      # WHICH sessions is decided by `Guardrails.announcement_continue/2`, which
      # admits exactly two shapes and names the one that fired:
      #
      #   * `:interrupted_task` — the session ran real work and then announced
      #     the next step. `torch-pipeline-parallelism` had 29 turns of tool
      #     calls behind its announcement.
      #   * `:unstarted_task` — a coding request whose first answer announces
      #     the first action with NO tool call anywhere in the session.
      #     `path-tracing` in `runs/VOID-contended-probe-minimal-04061c68`:
      #     one generation, zero tools, $0.00174, "I'll start by examining the
      #     image…", `[DONE]`. That run's binary already had this backstop; it
      #     was blocked by the `not talked_only?` conjunct, which a session that
      #     has never called a tool trivially fails.
      #
      # A conversation is neither. "Let me check the configuration: the value
      # lives in config/runtime.exs and is read at boot" is a complete answer to
      # a question, and `TextOnlyTurnTerminationTest` pins it at exactly one
      # round trip — the `:unstarted_task` shape stays off it because the
      # request asks for an explanation, not a code change.
      #
      # ONE nudge per turn. The failure it addresses is a turn that ended one
      # step early, and one step is what it gives back; a model that announces
      # again after being told is choosing to (and says so on the wire —
      # `:announcement_continue_exhausted`, emitted above), and the answer has
      # already streamed to the user either way.
      # P1-12: a user-directed question/choice is a genuine finish - do NOT fire
      # the backstop past it, even in overdrive; the turn should pause so the
      # user can answer rather than the model auto-continuing over its own
      # question.
      announcement_spent < @max_announcement_continues and
        match?({:continue, _}, announcement) and
          not user_directed_question?(content) ->
        {:continue, reason} = announcement

        Logger.info(
          "[loop] Announcement backstop (#{reason}): answer announces the next action " <>
            "instead of reporting a result — continuing once (iteration #{state.iteration})"
        )

        Bus.emit(:system_event, %{
          event: :announcement_continue,
          session_id: state.session_id,
          reason: reason,
          iteration: state.iteration,
          answer_preview: String.slice(content, 0, 200)
        })

        nudge = %{
          role: "user",
          content:
            "[System: your answer announced what you were about to do rather than " <>
              "reporting what you did, and you called no tools — so nothing happened. " <>
              "This may be the last turn of this session; there is no guarantee anything " <>
              "will run after it. DO THE THING NOW by calling the tools, then report the " <>
              "result. If you genuinely are finished, say what you produced and where it " <>
              "is, without announcing further steps.]"
        }

        state = %{
          state
          | messages: state.messages ++ [%{role: "assistant", content: content}, nudge],
            iteration: state.iteration + 1
        }

        state = Map.put(state, :announcement_continues, announcement_spent + 1)

        # P0-4: fresh message segment before the next generation - see the
        # auto-continue clause above.
        LLMClient.start_new_message_segment()
        run(state)

      # P4 (v1057): bounded empty-answer continuation nudge (Hermes parity).
      # The generation trimmed to NO visible answer AND called no tools BUT
      # carried internal reasoning (`reasoning_present?/1`) — the model thought
      # and then stopped without writing its conclusion. Re-ask for the final
      # answer directly, up to @max_empty_answer_nudges times, BEFORE falling
      # through to the reasoning-only halt below.
      #
      # Bounded three ways so it can never spin: a per-turn counter
      # (`:empty_answer_nudges`, reset at turn start), the reasoning gate (a
      # generation with no reasoning is not a "thought-then-stopped" case and
      # declines here), and the fact that a TRUNCATED empty generation never
      # reaches this clause at all — it carries `stop_reason: "max_tokens"` and
      # is handled by the max_tokens clauses far above, so this cannot fight the
      # overflow/truncation-retry logic. Once the cap is hit we STOP nudging and
      # fall through to `visible_empty?`, which owns the reasoning-only halt.
      visible_empty? and reasoning_present?(resp) and
          Map.get(state, :empty_answer_nudges, 0) < @max_empty_answer_nudges ->
        spent = Map.get(state, :empty_answer_nudges, 0)

        Logger.info(
          "[loop] Empty-answer nudge: generation produced only internal reasoning and no " <>
            "final answer — re-asking for the answer (nudge #{spent + 1}/#{@max_empty_answer_nudges}, " <>
            "iteration #{state.iteration})"
        )

        Bus.emit(:system_event, %{
          event: :empty_answer_nudge,
          session_id: state.session_id,
          iteration: state.iteration,
          nudge: spent + 1,
          max_nudges: @max_empty_answer_nudges
        })

        nudge = %{
          role: "user",
          content:
            "[System: your previous response contained only internal reasoning and no " <>
              "final answer. Provide your final answer now.]"
        }

        state =
          %{
            state
            | messages: state.messages ++ [%{role: "assistant", content: content}, nudge],
              iteration: state.iteration + 1
          }
          |> Map.put(:empty_answer_nudges, spent + 1)

        run(state)

      # Reasoning-only spin backstop: the model produced NO visible answer AND no
      # tool calls — a wasted, pure-reasoning generation. A real text answer
      # (non-empty content) is normal termination and MUST NOT count, so this is
      # guarded on `visible_empty?`; the streak resets on any tool call (see the
      # tool-calls clause). Bounded by ReasoningOnly.threshold/0: below it we
      # nudge for concrete progress and loop; at it we stop with an honest handoff
      # rather than burning the budget in thought.
      visible_empty? ->
        # Tell the guard this generation produced NO visible content, so it is
        # not mistaken for a conversation and suppressed in an attended session
        # (the "grok thinks then just stops" nudge-spin). The flag is one-shot —
        # `check/2` clears it.
        case DoomLoop.ReasoningOnly.check([], Map.put(state, :generation_empty, true)) do
          {:halt, msg, state} ->
            Bus.emit(:system_event, %{
              event: :reasoning_only_halt,
              session_id: state.session_id,
              iteration: state.iteration
            })

            # THE schemelike join point. `msg` is the guard's advisory —
            # "3 consecutive generations produced no tool calls" — a note the
            # harness wrote to itself about its own control flow. It was
            # delivered to the user as the model's final answer. Marked, so it
            # can never again be rendered as one.
            TerminalSource.halt(msg, state, :guard)

          {:ok, state} ->
            nudge = %{
              role: "user",
              content:
                "[System: your last generation produced no answer and called no tools. " <>
                  "Either give a concrete answer now, or call a specific tool to make " <>
                  "progress. Do not respond with only reasoning.]"
            }

            state = %{
              state
              | messages: state.messages ++ [%{role: "assistant", content: content}, nudge],
                iteration: state.iteration + 1
            }

            run(state)
        end

      # NOTE — the goal-level verifier used to re-enter `run/1` from HERE, after a
      # text-only response. That produced the double-ending defect: the model's
      # "Done. Here's what I set up: …" had ALREADY streamed to the user
      # (`LLMClient.llm_chat_stream` broadcasts every `:text_delta` live, so a
      # presented conclusion cannot be un-presented), the panel then ran, gated,
      # and the turn worked on and delivered a SECOND closing summary. One turn,
      # two endings.
      #
      # The gate now runs at the TOOL-RESULT boundary instead — see
      # `continue_after_tools/4`. Verification therefore happens BEFORE the model
      # writes its conclusion, and its findings are in context when that single
      # conclusion is generated. Nothing re-enters the loop after a response has
      # been shown.

      # CC token-budget "work to target": when an explicit output-token target is
      # set and the accumulated output is under it, auto-continue instead of
      # stopping early. Default OFF (no target → never fires). Bounded by
      # @max_target_continues and the iteration cap.
      token_target_unmet?(state) ->
        target = target_output_tokens(state)

        Logger.info(
          "[loop] Token-budget continue: output " <>
            "#{Map.get(state, :session_output_tokens, 0)}/#{target} " <>
            "(nudge #{Map.get(state, :target_continues, 0) + 1}/#{@max_target_continues})"
        )

        nudge = %{
          role: "user",
          content:
            "[System: You have an output-token target of #{target} tokens for this task and are " <>
              "under it. Keep working toward it — continue with the next concrete step or add depth/" <>
              "verification; do not stop early. If the task is genuinely complete, say so explicitly.]"
        }

        state =
          %{
            state
            | messages: state.messages ++ [%{role: "assistant", content: content}, nudge],
              iteration: state.iteration + 1
          }
          |> Map.put(:target_continues, Map.get(state, :target_continues, 0) + 1)

        # P0-4: fresh message segment before the next generation - see the
        # auto-continue clause above.
        LLMClient.start_new_message_segment()
        run(state)

      # Post-compaction auto-continue (opencode parity): a turn that just crossed a
      # compaction boundary and then produced no tool calls gets one synthetic
      # "continue or ask" turn so a long task doesn't stall at the boundary. The
      # flag is cleared here so it fires exactly once PER COMPACTION — and the
      # per-turn budget below bounds how many compactions may buy one.
      just_compacted?(state) and ProactiveCompaction.continuation_enabled?() and
          turn_continues_left?(state) ->
        spent = Map.get(state, :compaction_continues, 0) + 1

        Logger.info(
          "[loop] Post-compaction continue: resuming the turn across the fold " <>
            "(#{spent}/#{max_turn_continues()}, iteration #{state.iteration})"
        )

        Observability.emit(
          :system_event,
          %{
            event: :compaction_continue,
            continues_spent: spent,
            max_continues: max_turn_continues(),
            overflow: Map.get(state, :just_compacted_overflow, false),
            iteration: state.iteration
          },
          state,
          source: "agent.compaction"
        )

        cont =
          ProactiveCompaction.continuation_message(
            overflow: Map.get(state, :just_compacted_overflow, false),
            session_id: state.session_id
          )

        state =
          %{
            state
            | messages: state.messages ++ [%{role: "assistant", content: content}, cont],
              iteration: state.iteration + 1
          }
          |> Map.put(:just_compacted, false)
          |> Map.put(:just_compacted_overflow, false)
          |> Map.put(:compaction_continues, spent)

        run(state)

      # Budget spent. End the turn on the model's own answer rather than
      # continuing it again — and SAY that the budget is what ended it, so a
      # turn that stopped mid-task is distinguishable from one that finished.
      just_compacted?(state) and ProactiveCompaction.continuation_enabled?() ->
        spent = Map.get(state, :compaction_continues, 0)

        Logger.warning(
          "[loop] Post-compaction continue EXHAUSTED — the turn has crossed " <>
            "#{spent} compaction boundary/ies and will not be continued again " <>
            "(iteration #{state.iteration}). If the task is unfinished, the next " <>
            "user turn resumes it from the compacted history."
        )

        Observability.emit(
          :system_event,
          %{
            event: :compaction_continue_exhausted,
            continues_spent: spent,
            max_continues: max_turn_continues(),
            iteration: state.iteration,
            answer_preview: String.slice(to_string(content), 0, 200)
          },
          state,
          source: "agent.compaction"
        )

        state =
          state
          |> Map.put(:just_compacted, false)
          |> Map.put(:just_compacted_overflow, false)

        finish_turn(content, state)

      # Goal-anchored re-entry. The model produced a final, tool-call-free answer,
      # but an explicitly anchored goal (`GoalTracker.start/2`, via `/goal` or the
      # `progress_note` goal path) is still live and has NOT been judged complete.
      # Continue toward the goal instead of ending the turn.
      #
      # Why this is not the double-ending defect described above: that defect was
      # the goal VERIFIER re-entering here to bolt a second closing summary onto a
      # conclusion the user had already been shown, unasked. This clause fires only
      # when the operator explicitly anchored a goal, and "keep working past an
      # intermediate answer" is the entire thing they asked for. It is opt-in, it
      # spends the shared per-turn budget above, and the tracker — not the model —
      # decides when to stop.
      #
      # The stop condition is deliberately NOT the model saying it is done.
      # `GoalTracker.continue?/1` is false only for `:completed` (which only
      # `GoalVerifier`'s independent skeptic panel can set, via `advance/2`) or
      # `:paused` (stall fingerprint / lifetime run cap / manual). A model that
      # writes "the goal is complete" in its answer does not end this loop.
      goal_continue_due?(state) and turn_continues_left?(state) ->
        sid = state.session_id
        spent = Map.get(state, :compaction_continues, 0) + 1
        snap = GoalTracker.snapshot(sid)

        Logger.info(
          "[loop] Goal continue: resuming toward the anchored goal " <>
            "(#{spent}/#{max_turn_continues()}, iteration #{state.iteration})"
        )

        Observability.emit(
          :system_event,
          %{
            event: :goal_continue,
            session_id: sid,
            continues_spent: spent,
            max_continues: max_turn_continues(),
            goal_id: Map.get(snap || %{}, :goal_id),
            status: Map.get(snap || %{}, :status),
            iteration: state.iteration
          },
          state,
          source: "agent.goal"
        )

        state =
          %{
            state
            | messages:
                state.messages ++
                  [
                    %{role: "assistant", content: content},
                    goal_continuation_message(snap)
                  ],
              iteration: state.iteration + 1
          }
          |> Map.put(:compaction_continues, spent)

        run(state)

      # Budget spent. End the turn on the model's own answer rather than driving
      # it again, and SAY that the budget is what ended it — a goal left unfinished
      # by an exhausted budget must be distinguishable from a goal judged complete.
      # The goal itself stays `:active` on disk, so the next turn resumes it.
      goal_continue_due?(state) ->
        sid = state.session_id
        spent = Map.get(state, :compaction_continues, 0)

        Logger.warning(
          "[loop] Goal continue EXHAUSTED — #{spent} synthetic continuation(s) spent " <>
            "this turn (iteration #{state.iteration}); the goal is still active and the " <>
            "next turn resumes it."
        )

        Observability.emit(
          :system_event,
          %{
            event: :goal_continue_exhausted,
            session_id: sid,
            continues_spent: spent,
            max_continues: max_turn_continues(),
            iteration: state.iteration,
            answer_preview: String.slice(to_string(content), 0, 200)
          },
          state,
          source: "agent.goal"
        )

        finish_turn(content, state)

      true ->
        # P2-17: a real (non-empty) answer is a content-ful finish, so it clears
        # the empty-generation streak the reasoning-only backstop counts.
        state =
          if visible_empty? do
            state
          else
            Map.put(state, :reasoning_only_streak, 0)
          end

        # P0-3: reaching here with no continuation clause firing is an accepted
        # finish, so drop the gate-directive iteration marker - a later gate
        # directive this turn gets a fresh budget.
        state = Map.delete(state, :gate_directive_iteration)

        finish_turn(content, state)
    end
  end

  # Tool calls — execute in parallel and loop.
  #
  # All handle_result/3 clauses are grouped before the supporting helpers.
  defp handle_result({:ok, %{content: content, tool_calls: tool_calls} = resp}, state, _context)
       when is_list(tool_calls) do
    # Doom-loop resample snapshot: the loop state BEFORE this turn's assistant
    # response (and its tool results) is appended. If a doom-loop is detected
    # below, `Resample` rewinds to this snapshot to DISCARD the offending
    # response and re-roll the turn, up to a bounded budget, before falling back
    # to the existing halt behavior.
    resample_snapshot = state

    # DUPLICATE-ID REPAIR — must happen HERE, before `assistant_msg` is built and
    # before either id-keyed map below (`all_results_map` at the merge, and
    # `ToolOrchestrator.dispatch/3`'s own order-restoring map). Two tool calls
    # sharing an id collapse in both maps, losing one result and orphaning a
    # `tool_use` block, which a strict provider rejects on the NEXT request.
    # Single canonical repair, applied once, upstream of everything.
    tool_calls = ToolOrchestrator.uniquify_ids(tool_calls)

    # Forward progress: a tool call resets the reasoning-only spin streak (the
    # reasoning-only doom-loop backstop counts only wasted, tool-less, empty
    # generations — see the no-tool-call clause above) AND clears the
    # just-compacted flag (the model continued on its own, so no post-compaction
    # continuation is needed). Map.put mirrors the detectors' own state access.
    state =
      %{state | iteration: state.iteration + 1}
      |> Map.put(:reasoning_only_streak, 0)
      |> Map.put(:just_compacted, false)

    content =
      if Scratchpad.inject?(state) do
        Scratchpad.process_response(content, state.session_id)
      else
        content
      end

    assistant_msg = %{role: "assistant", content: content, tool_calls: tool_calls}

    assistant_msg =
      case Map.get(resp, :thinking_blocks) do
        blocks when is_list(blocks) and blocks != [] ->
          Map.put(assistant_msg, :thinking_blocks, blocks)

        _ ->
          assistant_msg
      end

    state = %{state | messages: state.messages ++ [assistant_msg]}

    # Check if any tools were already started via streaming execution
    streaming_ctx = Process.get(:osa_streaming_tool_ctx)

    streaming_started_ids =
      if streaming_ctx, do: MapSet.new(streaming_ctx.order), else: MapSet.new()

    # Split: tools already started streaming vs tools that need fresh execution
    {already_streaming, need_execution} =
      Enum.split_with(tool_calls, fn tc -> tc.id in streaming_started_ids end)

    # Phase 2: per-input parallel/serial split via ToolOrchestrator. The
    # orchestrator routes through LegacyAdapter so structured tools are
    # checked per-input via `concurrency_safe?/2` while flat tools fall
    # back to the module-level `concurrent?/0`.
    fresh_results =
      ToolOrchestrator.dispatch(need_execution, state,
        max_concurrency: 10,
        # 20-minute absolute backstop (was :infinity). A tight cap (the old 60s,
        # then a 5-min attempt) killed multi-agent dispatches mid-flight while
        # the agents they launched kept running in the background, so the turn
        # lost its own work. But :infinity let a single wedged tool freeze the
        # whole turn forever - the reported multi-minute hangs. 20 minutes is
        # beyond any legitimate interactive dispatch (the tool-level bounds -
        # delegate/orchestrate foreground waits, shell per-command, provider
        # receive timeouts - all fire well before it), so this only catches a
        # genuine wedge. Set :tool_timeout_ms to override.
        timeout_ms: Application.get_env(:optimal_system_agent, :tool_timeout_ms, 1_200_000)
      )

    # Collect streaming tool results (these may already be done). Pair by
    # tool_call_id — NOT by position: collect_results returns results in stream
    # (parse-completion) order, which can differ from the model's final
    # tool_calls order. A positional zip would stamp one tool_call's result with
    # another tool_call's id (one id gets two results, another gets none).
    streaming_results =
      if streaming_ctx && StreamingToolExecutor.has_in_flight?(streaming_ctx) do
        collected = StreamingToolExecutor.collect_results(streaming_ctx)

        results_by_id =
          Map.new(collected, fn result ->
            # `result` is {tool_msg, str} or the fatal {tool_msg, str, {:fatal, _}}
            tool_msg = elem(result, 0)
            {tool_msg[:tool_call_id] || tool_msg["tool_call_id"], result}
          end)

        Enum.map(already_streaming, fn tc ->
          result =
            Map.get(
              results_by_id,
              tc.id,
              {%{role: "tool", tool_call_id: tc.id, content: "Error: Tool not executed"},
               "Error: Tool not executed"}
            )

          {tc, result}
        end)
      else
        []
      end

    # Merge results in original tool_call order
    all_results_map =
      Map.new(streaming_results ++ fresh_results, fn {tc, result} -> {tc.id, {tc, result}} end)

    results =
      Enum.map(tool_calls, fn tc ->
        Map.get(
          all_results_map,
          tc.id,
          {tc,
           {%{role: "tool", tool_call_id: tc.id, content: "Error: Tool not executed"},
            "Error: Tool not executed"}}
        )
      end)

    # Clean up streaming context
    Process.delete(:osa_streaming_tool_ctx)

    # NON-FATAL TOOL ERROR contract (Codex parity). Every ordinary tool failure
    # — a raise, a crash, a timeout, a denial, an {:error, _} — has already been
    # synthesized into a readable tool result by ToolExecutor, so the turn just
    # continues below. Only an explicit FATAL result carries the third tuple
    # element; strip it here, keep its tool message (so the assistant's
    # tool_calls are never orphaned in history), and end the turn.
    {results, fatal_message} = ToolError.normalize_results(results)

    tool_messages = Enum.map(results, fn {_tc, {tool_msg, _result_str}} -> tool_msg end)
    state = %{state | messages: state.messages ++ tool_messages}

    if is_binary(fatal_message) do
      handle_fatal_tool_error(fatal_message, state)
    else
      continue_after_tools(results, tool_calls, state, resample_snapshot)
    end
  end

  # WS5 — hard interrupt: LLMClient killed the in-flight stream. Kill any tool
  # tasks the streaming executor had started (their tool_use blocks were never
  # persisted, so discarding keeps history valid), persist the partial text and
  # the interrupt marker, and end the turn.
  defp handle_result({:cancelled, %{content: partial}}, state, _context) do
    Logger.info("[loop] Hard interrupt at iteration #{state.iteration} — aborting turn")

    case Process.get(:osa_streaming_tool_ctx) do
      nil -> :ok
      ctx -> StreamingToolExecutor.discard(ctx)
    end

    Process.delete(:osa_streaming_tool_ctx)

    # Subtree-wide clear — the exact inverse of `Loop.cancel/1`. See the
    # matching call in `run/1`.
    Loop.clear_cancel(state.session_id)

    Bus.emit(:system_event, %{
      event: :agent_cancelled,
      session_id: state.session_id,
      iteration: state.iteration
    })

    finalize_interrupt(state, partial)
  end

  # Send-now: the stream was cut so the user's queued message could be read
  # now, not at the end of the current generation. Unlike a cancel, the turn
  # KEEPS GOING: commit the partial text (so its already-executed streamed
  # tool_use ids are owned by a real assistant message) and re-enter run/1,
  # whose next `do_iteration` drains the queued steer at the top and folds the
  # user's message in before the model's next action.
  defp handle_result({:send_now, %{content: partial}}, state, _context) do
    Logger.info("[loop] Send-now at iteration #{state.iteration} — pausing to read a new message")

    {state, _names} = commit_streamed_tool_results(state, :send_now)

    state =
      if is_binary(partial) and String.trim(partial) != "" and
           not last_message_is_this_assistant?(state.messages, partial) do
        %{state | messages: state.messages ++ [%{role: "assistant", content: partial}]}
      else
        state
      end

    # Fresh segment: the paused generation is closed, and the continuation the
    # steer drives is a new assistant message, not a weld onto the cut one.
    LLMClient.start_new_message_segment()

    run(%{state | iteration: state.iteration + 1})
  end

  # Reasoning watchdog abort (`Agent.Loop.ReasoningWatchdog` /
  # `LLMClient.llm_chat_stream/3`'s `{:llm_stream_watchdog_abort}` clause):
  # the in-flight generation was looping on its reasoning or text channel and
  # LLMClient already killed the stream. Unlike `:cancelled`, the turn does
  # NOT end here — this is a RETRYABLE failure of one step with a two-stage
  # recovery ladder, both stages spending the SAME shared per-turn recovery
  # budget every other recovery path spends (`spend_recovery/2` — the one
  # hard stop that keeps this from ever looping forever):
  #
  #   1st trip this turn → retry the SAME step, thinking disabled (reuses
  #      `opts[:thinking_disabled]`, the exact lever the 1.0.202 reasoning
  #      stop-loss already wired through `do_iteration`/`redo_step_on/4` —
  #      `Process.put(:osa_disable_thinking, true)` below).
  #   2nd+ trip this turn → the thinking-disabled retry ALSO degenerated, so
  #      escalate this one step to the advisor pair (`Advisor.resolve_pair/1`
  #      — the same resolution `/advisor` already trusts). Scoped to THIS
  #      step only (`redo_step_on/4` restores `state.provider`/`state.model`
  #      right after), so a flaky model never silently becomes the session's
  #      model for the rest of the turn.
  defp handle_result({:watchdog_abort, %{content: partial, cause: cause}}, state, context) do
    Logger.warning(
      "[loop] Reasoning watchdog aborted the stream at iteration #{state.iteration}: #{cause}"
    )

    {state, _executed_tools} =
      commit_streamed_tool_results(state, {:watchdog_abort, %{content: partial}})

    state =
      if is_binary(partial) and String.trim(partial) != "" and
           not last_message_is_this_assistant?(state.messages, partial) do
        %{state | messages: state.messages ++ [%{role: "assistant", content: partial}]}
      else
        state
      end

    trips = Map.get(state, :watchdog_trips, 0) + 1
    state = Map.put(state, :watchdog_trips, trips)

    OptimalSystemAgent.Agent.TurnTrace.record_recovery(
      state.session_id,
      :reasoning_watchdog,
      cause
    )

    if trips == 1 do
      OptimalSystemAgent.Agent.Loop.Regulation.Pain.reasoning_loop_trip(state.session_id, cause)
    else
      OptimalSystemAgent.Agent.Loop.Regulation.Pain.reasoning_loop_escalated(
        state.session_id,
        cause
      )
    end

    case spend_recovery(state, "a reasoning loop (#{cause})") do
      {:exhausted, state} ->
        halt_recovery_exhausted(state, "repeated reasoning loops (#{cause})")

      {:ok, state} ->
        LLMClient.start_new_message_segment()
        state = Map.put(state, :iteration, state.iteration + 1)

        if trips == 1 do
          Process.put(:osa_disable_thinking, true)
          run(state)
        else
          watchdog_escalate(state, context, cause)
        end
    end
  end

  # Turn-level retry budget for a stream idle timeout. Small on purpose: each
  # attempt costs a full generation, and the committed tool results mean the
  # retry resumes rather than restarts.
  @max_idle_timeout_retries 2

  # LLM error — compact and retry or surface error
  defp handle_result({:error, reason}, state, _context) do
    alias OptimalSystemAgent.Agent.Loop.ContextCollapse

    reason_str = if is_binary(reason), do: reason, else: inspect(reason)

    # DURABILITY (defect: executed tool work discarded on the error path).
    # Tools stream-execute EAGERLY, so by the time the LLM call fails their side
    # effects have already happened. Commit their results to message history
    # BEFORE erroring or retrying — Codex's turn retry RESUMES from history
    # rather than replaying, and that is only possible if the outputs are in
    # history first. Without this a retry re-runs `git push` / re-writes files.
    # A no-op when no tool ever streamed (the common case, incl. overflow).
    {state, executed_tools} = commit_streamed_tool_results(state, reason)

    if context_overflow?(reason_str) and state.overflow_retries < 3 do
      retry_num = state.overflow_retries + 1

      Logger.warning(
        "Context overflow — attempting recovery (retry #{retry_num}/3, iteration #{state.iteration})"
      )

      # Try the shrink ladder first (opencode SHRINK_STEPS: 0.85/0.7/0.5/0.35
      # of the rejected request), then context collapse, then full compaction.
      collapsed_messages =
        case ContextCollapse.recover(state.messages, retry_num) do
          {:ok, collapsed} ->
            collapsed

          {:error, _} ->
            # Collapse failed — fall back to full compaction
            Logger.info("[loop] Context collapse insufficient, running full compaction")

            # `force: true` — the provider has ALREADY returned a
            # context-length error, so this is the real overflow signal the
            # compactor's `:unknown`-window deferral policy waits for. Compact
            # even when the window cannot be resolved; the threaded window
            # still sizes the target when it CAN be.
            OptimalSystemAgent.Agent.ContextEngine.Router.maybe_compact(
              state.messages,
              Map.get(state, :last_input_tokens, 0),
              state.session_id,
              context_window: OptimalSystemAgent.Agent.Loop.ContextWindow.resolve(state),
              force: true
            )
        end

      # Media-strip replay (opencode compaction.ts replay parity): a media-driven
      # overflow won't shrink from tool-result collapse alone, so rewrite any
      # image/video/audio/file blocks in the history to "[Attached <type>]" text
      # placeholders before retrying. Idempotent (placeholders are plain text) and
      # a no-op when there is no media.
      state =
        %{
          state
          | messages: strip_media_from_messages(collapsed_messages),
            overflow_retries: retry_num
        }
        |> Map.put(:just_compacted, true)
        |> Map.put(:just_compacted_overflow, true)

      run(state)
    else
      if context_overflow?(reason_str) do
        # Last resort, one shot only: `collapse/2` and full compaction above
        # have both already failed 3 times, which only happens when the
        # overflow survives everything that can be dropped or summarized —
        # i.e. the single latest user message is, on its own, too large.
        # Guarded by `latest_message_trimmed` so a turn can never attempt this
        # twice (a repaired message that STILL overflows has a different
        # problem, and re-trimming an already-trimmed excerpt would eat the
        # excerpt itself).
        trimmed =
          if state.latest_message_trimmed do
            :error
          else
            ContextCollapse.trim_oversized_latest_message(
              state.messages,
              OptimalSystemAgent.Agent.Loop.ContextWindow.resolve(state),
              state.session_id
            )
          end

        case trimmed do
          {:ok, trimmed_messages} ->
            state
            |> Map.put(:messages, trimmed_messages)
            |> Map.put(:latest_message_trimmed, true)
            |> run()

          :error ->
            Logger.error(
              "Context overflow after 3 recovery attempts (iteration #{state.iteration})"
            )

            Observability.emit(
              :system_event,
              %{event: :error, kind: :context_overflow, iteration: state.iteration},
              state,
              source: "agent.react_loop"
            )

            TerminalSource.halt(
              "I've exceeded the context window. Try breaking your request into smaller parts.",
              state,
              :error
            )
        end
      else
        idle_attempt = Map.get(state, :idle_timeout_retries, 0) + 1

        if idle_timeout?(reason) and idle_attempt <= @max_idle_timeout_retries do
          # RETRYABLE (Codex parity), not terminal. The provider connection went
          # silent; killing the stream task also destroyed the in-task
          # Resilience retries, so the retry decision is re-made here — where the
          # already-executed tool results have just been committed to history, so
          # the retry RESUMES from that history and never re-runs a tool.
          Logger.warning(
            "[loop] Stream idle timeout — retrying turn " <>
              "(#{idle_attempt}/#{@max_idle_timeout_retries}, iteration #{state.iteration}" <>
              if(executed_tools == [],
                do: ")",
                else: ", resuming after #{length(executed_tools)} already-executed tool(s))"
              )
          )

          Observability.emit(
            :system_event,
            %{
              event: :error,
              kind: :llm_idle_timeout,
              category: :timeout,
              retryable: true,
              attempt: idle_attempt,
              max_attempts: @max_idle_timeout_retries,
              resumed_tools: executed_tools,
              iteration: state.iteration
            },
            state,
            source: "agent.react_loop"
          )

          state
          |> Map.put(:idle_timeout_retries, idle_attempt)
          |> Map.put(:iteration, state.iteration + 1)
          |> run()
        else
          Logger.error("LLM call failed: #{reason_str}")

          category = OptimalSystemAgent.Providers.ErrorCatalog.classify(reason)

          # `kind` is ATTRIBUTION, and it was a lie for a whole class of
          # failures. Not every reason that reaches here is the provider's: an
          # encoding fault (a tool result carrying non-UTF-8 bytes, which
          # `Jason` refuses before any HTTP call), a body OSA assembled wrong,
          # a crash inside a provider module — all arrive as
          # `{:error, "Provider error: …"}` and all used to be stamped
          # `:llm_error`.
          #
          # Downstream that is not cosmetic. The benchmark driver keys on this
          # to set `status: "provider_error"`, so every OSA defect in this
          # class inflated the measured MODEL failure rate and hid itself in
          # the process — in exactly the numbers the current work is being
          # judged by.
          owner = OptimalSystemAgent.Providers.ErrorCatalog.fault_owner(reason)
          kind = if owner == :osa, do: :harness_error, else: :llm_error

          Observability.emit(
            :system_event,
            %{
              event: :error,
              kind: kind,
              category: category,
              # Additive, and the field a consumer should actually read: `kind`
              # keeps its old values for old consumers, `owner` answers the
              # only question attribution cares about.
              owner: owner,
              reason: reason_str,
              iteration: state.iteration
            },
            state,
            source: "agent.react_loop"
          )

          message =
            OptimalSystemAgent.Providers.ErrorCatalog.user_message(reason) <>
              executed_tools_note(executed_tools)

          # Record that this turn ended in a PROVIDER failure, not an answer.
          #
          # Without this the turn is indistinguishable from a successful one:
          # the reply is a human-readable error string, `process_message`
          # returns `{:ok, message}`, and the `done` frame is clean. Measured
          # directly during benchmarking — a turn with 11 retries, the fallback
          # chain exhausted and ZERO tokens exchanged still reported
          # `status: ok` with `saw_done: true`.
          #
          # That is right for a human reading the TUI, who wants to see the
          # error text. It is wrong for anything programmatic: two benchmark
          # harnesses independently scored these as the MODEL failing to
          # produce output, and one nearly published a fake result because the
          # instances that died were the ones the baseline had solved.
          #
          # Carried on state and surfaced as an additive field on the
          # agent_response event, so existing consumers are unaffected and new
          # ones can tell an outage from an answer.
          #
          # `owner` rides along for the same reason it is on the system_event:
          # the driver currently maps ANY `turn_error` to
          # `status: "provider_error"`, which is wrong when the fault is ours.
          # Additive, so a driver that ignores it behaves exactly as before.
          state =
            Map.put(state, :turn_error, %{
              category: category,
              owner: owner,
              reason: reason_str
            })

          # The turn ended in a provider OUTAGE, not an answer. `turn_error`
          # above already says so in a field, but it is dropped by the Rust
          # client (never declared in the SSE struct); the source mark is the
          # carrier that actually reaches a renderer.
          TerminalSource.halt(message, state, :error)
        end
      end
    end
  end

  # Extracted from the no-tool-call `stop_reason: "max_tokens"` clause above so
  # its shared-budget `cond` reads as one decision, not two nested branches.
  defp handle_max_tokens_continuation(_resp, state, content) do
    current_max = max_response_tokens()
    # Clamp so recovery NEVER shrinks the budget below what the model just had
    # (the default max_response_tokens is now 32_768; a hardcoded 16_384 ceiling
    # would HALVE it and make truncation loop). Grow-only, doubling up to 64_000.
    bumped = max(current_max, min(current_max * 2, 64_000))

    Logger.info(
      "[loop] Response truncated (stop_reason=max_tokens), bumping max_tokens #{current_max} → #{bumped}"
    )

    # Typed observability event (item 7) so the truncate-and-continue path is
    # visible instead of a silent re-call.
    Bus.emit(:system_event, %{
      event: :response_truncated,
      session_id: state.session_id,
      reason: :max_tokens_bump,
      old_max_tokens: current_max,
      new_max_tokens: bumped,
      iteration: state.iteration
    })

    # Inject the continuation directive. Two shapes: a partial answer gets
    # replayed so the model resumes from it; an EMPTY generation (a reasoning
    # model that spent the whole budget thinking and produced no content) has
    # nothing to resume — replaying an empty assistant message would also break
    # role-alternation on stricter providers — so it gets only a budget-raise
    # directive telling it to answer within the larger ceiling and keep its
    # internal reasoning brief.
    # A reasoning-only exhaustion: the model spent the WHOLE ceiling
    # thinking and emitted nothing to deliver. Named here because the
    # recovery below branches on it twice.
    reasoning_only? = String.trim(to_string(content)) == ""

    injected =
      if reasoning_only? do
        [
          %{
            role: "system",
            content:
              "[Your previous attempt reached the output-token limit while reasoning and " <>
                "produced no answer. The output budget has been raised to #{bumped} and " <>
                "extended thinking has been TURNED OFF for this attempt. Answer directly, " <>
                "without a reasoning preamble.]"
          }
        ]
      else
        [
          %{role: "assistant", content: content},
          %{
            role: "system",
            content:
              "[Your previous response was truncated due to length. Continue from where you left off.]"
          }
        ]
      end

    state = %{
      state
      | messages: state.messages ++ injected,
        overflow_retries: state.overflow_retries + 1,
        iteration: state.iteration + 1
    }

    # Store bumped max_tokens for this session
    Process.put(:osa_bumped_max_tokens, bumped)

    # A reasoning-only exhaustion is NOT recovered by a bigger ceiling alone,
    # and the old directive asked the model to "keep internal reasoning
    # brief" - a polite request against a model that had just spent 64,000
    # tokens thinking. MEASURED 2026-09-10 on a live 21-minute session: the
    # ceiling bump took the attempt from 32,768 all-reasoning tokens to
    # 64,000 all-reasoning tokens and still delivered nothing, so the retry
    # cost 2x and recovered zero. Thinking is now switched off for the
    # recovery attempt, which is the lever that actually works on a provider
    # that will not accept a reasoning budget (see
    # `[OI]Compat.maybe_disable_thinking/2` for the per-provider evidence).
    #
    # Scoped to the reasoning-only case on purpose: a content-ful truncation
    # is a real answer that ran long, and disabling thinking there would
    # discard reasoning the model is mid-way through for no reason.
    if reasoning_only?, do: Process.put(:osa_disable_thinking, true)

    run(state)
  end

  # Extracted from the truncated-tool-calls `handle_result/3` clause above —
  # the shared-budget decision stays a one-line `case` there, and this keeps
  # the (unchanged) reconciliation logic readable on its own.
  defp handle_truncated_tool_calls(resp, tool_calls, _stop_reason, state) do
    # Captured before this turn's assistant/tool messages are appended below —
    # same snapshot semantics as the normal tool-calls clause's own
    # `resample_snapshot = state`, so a doom-loop halt can rewind to discard
    # this turn's response exactly like it does there.
    resample_snapshot = state

    # Same duplicate-id repair as the normal tool-call path: `tool_msgs` below is
    # built one-per-tool_call, so a collision would emit two `tool_result`s
    # carrying the same `tool_call_id` against a single `tool_use` block.
    tool_calls = ToolOrchestrator.uniquify_ids(tool_calls)

    content = Map.get(resp, :content) || ""
    assistant_msg = %{role: "assistant", content: content, tool_calls: tool_calls}

    # Reconcile with the streaming tool executor. Complete tool_use blocks are
    # executed EAGERLY as they stream — BEFORE the terminal stop_reason is known.
    # So some of this turn's tool calls may have ALREADY run (real side effects
    # like file_write / shell_execute). Failing them all and asking the model to
    # re-emit would DUPLICATE those side effects and orphan any still-running
    # task. Instead: keep the real results for calls that already streamed, and
    # only fail the trailing call(s) whose arguments the token limit actually cut
    # off (those never started). Best-effort: on any error, fall back to the
    # original "fail all + re-emit" behavior.
    {streamed_msgs_by_id, streamed_ids} =
      try do
        case Process.get(:osa_streaming_tool_ctx) do
          nil ->
            {%{}, MapSet.new()}

          streaming_ctx ->
            collected = StreamingToolExecutor.collect_results(streaming_ctx)

            by_id =
              streaming_ctx.order
              |> Enum.zip(collected)
              |> Map.new(fn {id, {tool_msg, _result_str}} -> {id, tool_msg} end)

            {by_id, MapSet.new(streaming_ctx.order)}
        end
      rescue
        _ -> {%{}, MapSet.new()}
      catch
        :exit, _ -> {%{}, MapSet.new()}
      end

    Process.delete(:osa_streaming_tool_ctx)

    truncated_fail = fn tc ->
      %{
        role: "tool",
        tool_call_id: tc.id,
        content:
          "Error: tool call not executed — the assistant message was truncated by the token " <>
            "limit, so the arguments may be incomplete. Re-issue this call with complete arguments."
      }
    end

    {tool_msgs, kept_any?} =
      Enum.map_reduce(tool_calls, false, fn tc, kept? ->
        if MapSet.member?(streamed_ids, tc.id) do
          # Already executed during streaming — keep its real result.
          case Map.get(streamed_msgs_by_id, tc.id) do
            nil -> {truncated_fail.(tc), kept?}
            tool_msg -> {tool_msg, true}
          end
        else
          {truncated_fail.(tc), kept?}
        end
      end)

    directive = %{
      role: "user",
      content:
        if kept_any? do
          "[System: Your previous message was truncated by the token limit. Any tool call that " <>
            "had already completed was executed and its result is included above; the trailing " <>
            "call(s) marked with a truncation error were NOT executed. Re-emit ONLY those " <>
            "incomplete tool call(s) now.]"
        else
          "[System: Your previous message was truncated by the token limit before the tool " <>
            "call(s) finished. None were executed, because their arguments may be incomplete. " <>
            "Re-emit the complete tool call(s) now.]"
        end
    }

    state = %{
      state
      | messages: state.messages ++ [assistant_msg] ++ tool_msgs ++ [directive],
        iteration: state.iteration + 1
    }

    # P2 audit gap C: route through the SAME continuation join point every
    # other tool-call turn uses, instead of recursing into `run/1` directly.
    # `continue_after_tools/4` is where the doom-loop detectors
    # (`DoomLoop.check/3`) actually run; calling `run/1` here skipped them
    # entirely, so a model that kept re-truncating over the same tool call had
    # nothing watching for the repeat. `results` mirrors the shape every other
    # caller of `continue_after_tools/4` builds — `tool_msgs` pairs 1:1 with
    # `tool_calls` (both built by the same `Enum.map_reduce/3` above) — so the
    # doom-loop's failure-signature detector sees each truncation-fail /
    # kept-result exactly as it would from a normal tool round.
    results =
      Enum.zip(tool_calls, tool_msgs)
      |> Enum.map(fn {tc, tool_msg} ->
        result_str = Map.get(tool_msg, :content) || Map.get(tool_msg, "content") || ""
        {tc, {tool_msg, result_str}}
      end)

    continue_after_tools(results, tool_calls, state, resample_snapshot)
  end

  # Hand a truncated no-tool-call generation to the user MARKED as incomplete
  # (the last honest stop once the overflow-retry budget is spent). Shared by the
  # budget-exhausted clause above and the P2-18 empty-generation one-retry cap.
  defp deliver_truncated_incomplete(resp, state) do
    raw = Map.get(resp, :stop_reason_raw, "max_tokens")
    content = Map.get(resp, :content) || ""

    Logger.error(
      "[loop] Truncated response after #{state.overflow_retries} continuation attempt(s) " <>
        "(stop_reason=#{raw}, max_tokens=#{max_response_tokens()}) — delivering it MARKED " <>
        "as incomplete rather than as a final answer (session: #{state.session_id})"
    )

    Bus.emit(:system_event, %{
      event: :response_truncated,
      session_id: state.session_id,
      reason: :continuation_budget_exhausted,
      stop_reason: raw,
      overflow_retries: state.overflow_retries,
      max_tokens: max_response_tokens(),
      iteration: state.iteration
    })

    marked =
      if String.trim(content) == "" do
        # Reasoning-exhausted: no partial answer to hand back. Say WHY there is
        # nothing, and how to fix it, instead of the silent "..." + nudge-spin
        # this case used to fall into.
        "[INCOMPLETE: the model used its entire #{max_response_tokens()}-token output " <>
          "budget on internal reasoning and produced no answer (provider stop reason " <>
          "`#{raw}`) after #{state.overflow_retries} continuation attempt(s). Lower the " <>
          "reasoning effort (e.g. turn thinking off) or raise the output-token cap, then retry.]"
      else
        String.trim_trailing(content) <>
          "\n\n[INCOMPLETE: this response was cut off at the output-token limit " <>
          "(#{max_response_tokens()} tokens, provider stop reason `#{raw}`) after " <>
          "#{state.overflow_retries} continuation attempt(s). It is a fragment, not a " <>
          "finished answer, and any task it describes should be assumed unfinished.]"
      end

    finish_turn(marked, state)
  end

  # P4 (v1057): did THIS generation carry internal reasoning? A reasoner
  # surfaces it on the result map in one of two shapes — accumulated reasoning
  # TEXT under `:reasoning` (the OpenAI-compat / OpenRouter / Responses
  # spelling) or structured Anthropic thinking blocks under `:thinking_blocks`
  # (the same key `continue_after_tools/…` copies onto the assistant message).
  # Either present-and-non-empty means the model spent the generation thinking,
  # which is what distinguishes a "thought then stopped without answering" turn
  # (worth one bounded re-ask) from a generation that produced literally
  # nothing. When neither is present we cannot confirm reasoning, so the
  # empty-answer nudge declines and the existing reasoning-only halt handles it.
  #
  # NOTE(v1057): a LOCAL Ollama reasoner strips its `<think>` tokens from
  # `content` and surfaces reasoning only as live thinking deltas — it does not
  # populate `:reasoning`/`:thinking_blocks` on the done result — so this
  # predicate is conservatively false there and such a turn falls through to the
  # reasoning-only halt (no regression, just no extra nudge). Surfacing a
  # reasoning marker on the Ollama done result would extend coverage but lives
  # in the provider, outside this workstream's file.
  defp reasoning_present?(resp) when is_map(resp) do
    reasoning_text? =
      case Map.get(resp, :reasoning) do
        text when is_binary(text) -> String.trim(text) != ""
        _ -> false
      end

    thinking_blocks? =
      case Map.get(resp, :thinking_blocks) do
        list when is_list(list) -> list != []
        _ -> false
      end

    reasoning_text? or thinking_blocks?
  end

  defp reasoning_present?(_), do: false

  # Terminal finish for a no-tool-call turn: run stop hooks (which may override
  # the response or force continuation), else return the content as the final
  # answer. Extracted so both the clean `true ->` path and the GoalVerifier
  # `{:pass, _}` path share one copy of the stop-hook dispatch.
  defp finish_turn(content, state) do
    content =
      if VerificationGate.blocked_finish?(state, content) do
        VerificationGate.finish_receipt(state, content)
      else
        content
      end

    # Strip the `BACKGROUND_INTENTIONAL:` escape AFTER blocked_finish?/finish_receipt
    # have consumed it (it releases the gate) — otherwise the internal marker leaks
    # into the user's final answer.
    content = VerificationGate.strip_background_marker(content)

    case run_stop_hooks(content, state) do
      {:continue, inject_msg, state} ->
        state = %{
          state
          | messages: state.messages ++ [%{role: "assistant", content: content}, inject_msg],
            iteration: state.iteration + 1
        }

        run(state)

      {:override, new_content, state} ->
        {new_content, state}

      {:ok, state} ->
        # A steer that arrived DURING this turn's FINAL generation has no later
        # step boundary to be folded into — a text-only answer has a single
        # iteration, and `inject_pending_steer` only runs at an iteration START.
        # Ending here would strand the directive until the next turn (reported:
        # "I sent 'set the goal and lock it in' mid-response and it just ended
        # asking me to choose"). So if a steer is queued, commit the answer we
        # just produced and CONTINUE the turn — the next iteration drains the
        # steer and acts on it now. Destructive drain + max_iterations bound the
        # loop; a turn with no pending steer ends exactly as before.
        #
        # P0-2: a cancelled turn must NOT re-run here even if a steer is queued -
        # the user asked to stop. P1-10(b): consult the in-memory ETS steer lane
        # first (`live_count/1`, no disk read); a steer queued during a live turn
        # is always in ETS, so this avoids the synchronous durable read on every
        # ordinary no-steer finish. A steer that exists only on disk (queued
        # before a restart) is picked up at the next turn start, not here.
        if not Cancellation.cancelled?(state.session_id) and
             OptimalSystemAgent.Agent.Loop.Steer.live_count(state.session_id) > 0 do
          state = %{
            state
            | messages: state.messages ++ [%{role: "assistant", content: content}],
              iteration: state.iteration + 1
          }

          run(state)
        else
          {content, state}
        end
    end
  end

  # P0-3: true once the model has run more than @max_gate_directive_iterations
  # iterations since the first unsatisfied verification-gate directive without an
  # accepted finish. The marker is set in the gate clause and cleared on an
  # accepted finish / at turn start.
  defp gate_budget_exhausted?(state) do
    case Map.get(state, :gate_directive_iteration) do
      start when is_integer(start) ->
        Map.get(state, :iteration, 0) - start > @max_gate_directive_iterations

      _ ->
        false
    end
  end

  # P1-12: true when the model's final answer asks the user something or presents
  # a choice - a genuine finish the loop must not auto-continue past. Detects a
  # trailing question mark, a few explicit choice-offering phrases, or a numbered
  # option list framed as a choice. Conservative: an ordinary numbered plan (no
  # choice framing) is NOT treated as a question.
  defp user_directed_question?(content) when is_binary(content) do
    trimmed = String.trim(content)

    cond do
      trimmed == "" ->
        false

      String.ends_with?(trimmed, "?") ->
        true

      true ->
        lower = String.downcase(trimmed)

        Enum.any?(
          [
            "which do you want",
            "let me know",
            "your call",
            "would you like",
            "do you want me to",
            "which option",
            "which one",
            "shall i",
            "should i"
          ],
          &String.contains?(lower, &1)
        ) or numbered_choice?(trimmed)
    end
  end

  defp user_directed_question?(_), do: false

  # Two or more numbered list items AND explicit choice-framing language, so a
  # presented "1. … 2. …" set of OPTIONS trips it while a numbered work plan does
  # not (the latter is what the announcement backstop legitimately continues).
  defp numbered_choice?(text) do
    numbered = Regex.scan(~r/(?m)^\s*\d+[\.\)]\s+\S/, text) |> length()

    numbered >= 2 and
      Regex.match?(~r/\b(option|options|either|choose|pick|prefer|which)\b/i, text)
  end

  # Goal-level verifier gate — smart activation lives in `GoalVerifier` so this
  # sensitive file stays a thin delegation. Resolution precedence (operator
  # override wins): explicit `config :optimal_system_agent,
  # goal_verifier_enabled: true|false` is honored verbatim; otherwise `:auto`
  # (the default) turns the panel ON for autonomous/long-running work
  # (overdrive/bypass mode, an anchored goal loop, or a turn past
  # `goal_verifier_activate_after_iterations`) and OFF for cheap interactive
  # turns. The per-turn run cap / stall early-exit
  # (`GoalVerifier.needs_verification?/1`) and the reverify cadence
  # (`GoalTracker.reverify_due?/1`) still gate on top, so "active" never means
  # "runs every iteration".
  #
  # Public (not `defp`) so this decision is directly unit-testable without
  # spinning up a full loop/session — `@doc false` keeps it out of the
  # module's public docs.
  @doc false
  @spec goal_verifier_enabled?(map()) :: boolean()
  def goal_verifier_enabled?(state), do: GoalVerifier.activated?(state)

  # Rewrite image/video/audio/file content blocks to "[Attached <type>]" text
  # placeholders so a media-heavy history can be retried after a media-driven
  # overflow instead of dead-ending. Matches the compactor's summary-call strip
  # shape so the model sees an identical marker from either path. No-op for
  # plain-string content or non-media blocks.
  @media_block_types ~w(image video audio file)

  defp strip_media_from_messages(messages) when is_list(messages) do
    Enum.map(messages, fn msg ->
      case Map.get(msg, :content) do
        blocks when is_list(blocks) ->
          Map.put(msg, :content, Enum.map(blocks, &strip_media_block/1))

        _ ->
          msg
      end
    end)
  end

  defp strip_media_from_messages(messages), do: messages

  defp strip_media_block(%{"type" => t}) when t in @media_block_types do
    %{"type" => "text", "text" => "[Attached #{t}]"}
  end

  defp strip_media_block(%{type: t}) when t in @media_block_types do
    %{"type" => "text", "text" => "[Attached #{t}]"}
  end

  defp strip_media_block(block), do: block

  # CC token-budget "work to target". `target_output_tokens` comes from the state
  # (a caller can set it per-session) or the app env; nil/0 = off (never fires).
  defp token_target_unmet?(state) do
    case target_output_tokens(state) do
      target when is_integer(target) and target > 0 ->
        Map.get(state, :target_continues, 0) < @max_target_continues and
          Map.get(state, :session_output_tokens, 0) < target

      _ ->
        false
    end
  end

  defp target_output_tokens(state) do
    Map.get(state, :target_output_tokens) ||
      Application.get_env(:optimal_system_agent, :target_output_tokens)
  end

  defp just_compacted?(state), do: Map.get(state, :just_compacted, false) == true

  # THE per-turn continuation budget — ONE counter, shared by every clause that
  # re-enters `run/1` after the model already produced a final, tool-call-free
  # answer. Currently two such clauses: the post-compaction resume and the
  # goal-anchored resume.
  #
  # Compaction is supposed to be invisible to the work, so the turn resumes
  # across the fold — but "resumes across every fold, forever" is a different
  # failure with the same shape as the one it fixes. A session sitting just over
  # the threshold can re-cross it on each iteration, and each crossing used to
  # buy another synthetic turn with no counter of its own; the only thing that
  # ended such a turn was `max_iterations`, which on high effort is in the
  # hundreds. Three is enough for a genuinely long task to fold, resume, and
  # fold again; past that the turn is not making progress the fold caused.
  #
  # The goal clause deliberately spends the SAME counter rather than growing its
  # own. Two independent resume budgets multiply: a turn that may fold 3 times
  # AND resume 3 times toward a goal is 9 synthetic turns, and neither counter
  # can see the other reach its cap. Sharing makes the bound a real bound —
  # after N synthetic continuations from ANY cause, the turn ends on the model's
  # own answer.
  #
  # The field is still named `:compaction_continues` (and the override is still
  # `:compaction_max_continues`) because both predate the goal clause and are
  # asserted on by shipped tests; the NAME is historical, the ROLE is shared.
  @default_max_turn_continues 3

  defp max_turn_continues do
    case Application.get_env(
           :optimal_system_agent,
           :compaction_max_continues,
           @default_max_turn_continues
         ) do
      n when is_integer(n) and n >= 0 -> n
      _ -> @default_max_turn_continues
    end
  end

  defp turn_continues_left?(state),
    do: Map.get(state, :compaction_continues, 0) < max_turn_continues()

  # Should this turn be driven another step toward an anchored goal?
  #
  # Every conjunct is load-bearing:
  #
  #   * `enabled?/1` — honors the operator's `goal_tracker_enabled` override and
  #     the autonomous-posture default, so an ordinary interactive turn never
  #     silently gains a resume loop.
  #   * `goal_loop?/1` — a REAL goal was anchored by `start/2`. `tick_turn/1`
  #     lazily creates a bare row for EVERY session; without this, every session
  #     in the product would qualify.
  #   * `continue?/1` — `:active` or `:off_track`. False once the skeptic panel
  #     completed the goal, or the tracker paused it on a stall/run cap.
  #
  # Public for direct unit testing without spinning up a loop; `@doc false` keeps
  # it out of the module docs.
  @doc false
  @spec goal_continue_due?(map()) :: boolean()
  def goal_continue_due?(state) when is_map(state) do
    sid = Map.get(state, :session_id)

    is_binary(sid) and sid != "" and
      GoalTracker.enabled?(state) and
      GoalTracker.goal_loop?(sid) and
      GoalTracker.continue?(sid)
  end

  def goal_continue_due?(_), do: false

  # The synthetic turn that carries the goal back into context.
  #
  # It restates the goal verbatim rather than saying "continue": the answer that
  # just ended the turn may have concluded something narrow, and a bare "keep
  # going" invites re-planning from whatever the model last had in view. Same
  # reasoning as `ProactiveCompaction.continuation_message/1`, which states the
  # open plan verbatim for exactly this reason.
  #
  # The body is now Codex's `goals/continuation.md`, rendered by
  # `Agent.Loop.GoalPrompt` — see that module for what was ported verbatim
  # (objective-as-untrusted-data framing, XML escaping, the completion audit's
  # burden-of-proof wording) and what was adapted (Codex reports a token budget;
  # OSA reports verification rounds against the tracker's lifetime cap).
  defp goal_continuation_message(snap) do
    OptimalSystemAgent.Agent.Loop.GoalPrompt.continuation_message(
      snap,
      Map.get(snap || %{}, :session_id)
    )
  end

  # Re-estimate `last_input_tokens` from the freshly-folded history.
  #
  # `ProactiveCompaction.should_compact?/2` reads `last_input_tokens` in
  # preference to any local estimate, and that field is written in exactly one
  # place: `Accounting.maybe_put_last_input/2`, which writes only when the
  # provider reported a POSITIVE input count. A provider that reports no usage
  # at all (`Providers.Cohere`, `Providers.Replicate`, several OpenAI-compat and
  # local servers — the loop already warns about this for budget enforcement)
  # therefore leaves the PRE-compaction occupancy figure standing forever. The
  # threshold check then re-answers "yes" on the next iteration, and the one
  # after, each time buying a full summarizer round-trip to fold a history that
  # is already folded: a compaction loop that fires every iteration, bounded
  # only by the global iteration cap.
  #
  # `TurnPipeline.compact_and_refresh_tokens/1` already does exactly this at the
  # turn boundary (finding #8) — for the same reason and against the same field.
  # This is the missing half: the mid-turn fold.
  @spec refresh_tokens_after_fold(map(), boolean(), non_neg_integer()) :: map()
  # Stale tool output, cleared every step rather than only inside a fold.
  #
  # `ContextReduce` stubs tool results the model has already acted on (the
  # full text stays retrievable with `expand_output`), in prompt-cache-safe
  # batches. It used to run only as part of a compaction, which on a full 1M
  # window means almost never. MEASURED on a resumed session: 140 tool results
  # held 183k characters, 15 of them over 3k characters each (94k), all
  # carried verbatim in every request.
  defp clear_stale_tool_results(state) do
    {messages, stats} =
      ContextReduce.clear_stale_tool_results(state.messages, session_id: state.session_id)

    if stats.cleared > 0 do
      {_tokens, overhead} =
        OptimalSystemAgent.Agent.Compactor.total_and_overhead(
          state.messages,
          Map.get(state, :last_input_tokens, 0)
        )

      Logger.info(
        "[context_reduce] cleared #{stats.cleared} stale tool results " <>
          "(#{stats.bytes_saved} bytes) session=#{state.session_id}"
      )

      refresh_tokens_after_fold(%{state | messages: messages}, true, overhead)
    else
      state
    end
  end

  # Start background summary generation once usage crosses the precompute
  # high-water mark (~70% of compact_at). Fire-and-forget: `take_precomputed/1`
  # applies the candidate at the next threshold crossing. A no-op below the
  # mark, when a candidate/in-flight task already exists, or when the session's
  # precompute failure budget is spent.
  defp maybe_start_precompute(state, cw) do
    if ProactiveCompaction.should_precompute?(state, cw) do
      ProactiveCompaction.start_precompute_async(state,
        context_window: OptimalSystemAgent.Agent.Loop.ContextWindow.resolve(state),
        known_tokens: Map.get(state, :last_input_tokens, 0)
      )
    end

    :ok
  rescue
    _ -> :ok
  end

  defp refresh_tokens_after_fold(state, false, _overhead), do: state

  defp refresh_tokens_after_fold(state, true, overhead) do
    state
    |> Map.put(
      :last_input_tokens,
      overhead + OptimalSystemAgent.Agent.Compactor.estimate_tokens(state.messages)
    )
    |> Map.put(:last_input_message_count, length(state.messages))
  rescue
    _ -> state
  end

  # Usable context window for the state's model+provider, in tokens.
  #
  # Delegates to `Loop.ContextWindow.resolve/1` so the compaction DECISION, the
  # displayed context meter, and `Agent.Compactor` share ONE denominator —
  # resolved from `effective_context_window_info/2`, the variant that admits
  # ignorance.
  #
  # An UNKNOWN window resolves to `CompactionThresholds.fallback_window/0`, not
  # to 0.
  #
  # Returning 0 made the caller's `cw > 0` guard skip compaction entirely, and
  # that deferral was deliberate: the behaviour before it fell back to the flat
  # 128k config default, which on a 1M-window model fired a fidelity-destroying
  # summarization at ~11% occupancy, every turn, unrecoverably. Deferring was
  # the right call against that failure.
  #
  # It stopped being the right call once `CompactionThresholds` grew an
  # absolute ceiling. The old objection was that a guess can be an order of
  # magnitude wrong; with the clamp, EVERY window at or above the ceiling
  # produces identical thresholds, so for those models the guess is not
  # approximately right, it is exactly right — `compact_at` is 167,000 whether
  # we know the model has 200k, 1M, or nothing at all. Below the ceiling the
  # guess compacts later than ideal and the reactive ContextCollapse path in
  # handle_result/3 still catches the provider's context-length error, which is
  # a bounded, recoverable error.
  #
  # What it is no longer is fail-OPEN. MEASURED: `glm-4.7:cloud` resolves to
  # `:unknown` — Ollama's /api/show reports no context_length for that tag and
  # it was absent from the static table — so a model this machine is configured
  # to run had compaction silently disabled for the entire life of every
  # session. A safety mechanism must not switch itself off for the models
  # nobody remembered to enumerate.
  #
  # `ContextWindow.resolve/1` itself stays honest and keeps returning
  # `:unknown`; the status meter and every other consumer still see ignorance
  # as ignorance. Only the compaction DECISION substitutes a bounded default.
  @spec effective_context_window(map()) :: non_neg_integer()
  defp effective_context_window(state) do
    case OptimalSystemAgent.Agent.Loop.ContextWindow.resolve(state) do
      {:ok, cw} ->
        cw

      :unknown ->
        fallback = OptimalSystemAgent.Agent.Loop.CompactionThresholds.fallback_window()

        Logger.debug(
          "[loop] context window unknown for model=#{inspect(Map.get(state, :model))} " <>
            "provider=#{inspect(Map.get(state, :provider))} — compacting against the " <>
            "conservative fallback window #{fallback}"
        )

        fallback
    end
  end

  # Forced model-authored wrap-up at the iteration cap. One tools-disabled model
  # turn so the user gets a real state summary + handoff instead of a canned
  # line. Fully guarded (try/rescue/catch + static fallback) so hitting the cap
  # can never itself crash the turn.
  defp forced_wrapup(state, max_iter) do
    directive = %{
      role: "user",
      content:
        "[System: You have reached the maximum of #{max_iter} steps for this task and " <>
          "tools are now DISABLED for this final turn. Do not attempt to call any tool. " <>
          "Write a concise plain-text wrap-up with three parts: (1) what you accomplished, " <>
          "(2) what remains to be done, (3) your recommended next step. Be specific and " <>
          "reference the actual work from this conversation.]"
    }

    try do
      context = cached_context(state)
      messages = context.messages ++ [directive]

      llm_opts = [
        tools: [],
        temperature: LLMClient.temperature(),
        max_tokens: max_response_tokens()
      ]

      # Mirror do_iteration's streaming setup so llm_chat_stream has a valid
      # tool-executor context in the process dict. With tools: [] nothing will
      # actually execute — this is purely to satisfy the streaming contract.
      streaming_ctx = StreamingToolExecutor.start(state)
      Process.put(:osa_streaming_tool_ctx, streaming_ctx)

      case LLMClient.llm_chat_stream(state, messages, llm_opts) do
        {:ok, resp} ->
          content = Map.get(resp, :content, "")

          if is_binary(content) and String.trim(content) != "" do
            {content, state}
          else
            {wrapup_fallback(state, max_iter), state}
          end

        _ ->
          {wrapup_fallback(state, max_iter), state}
      end
    rescue
      # The canned fallback is harness text; the SUCCESS arm above is a real
      # model-authored wrap-up and is deliberately left as `:model`.
      _ -> TerminalSource.halt(wrapup_fallback(state, max_iter), state, :control)
    catch
      :exit, _ -> TerminalSource.halt(wrapup_fallback(state, max_iter), state, :control)
    end
  end

  defp wrapup_fallback(state, max_iter) do
    tools_used = Telemetry.extract_tools_used(state.messages) |> Enum.join(", ")

    "I've used all #{max_iter} iterations on this task.\n\n**Tools used:** #{tools_used}\n\n" <>
      "If the task isn't complete, try breaking it into smaller steps or giving more specific instructions."
  end

  # FATAL class — the one tool outcome that still aborts the turn.
  defp handle_fatal_tool_error(message, state) do
    Logger.error(
      "[loop] Fatal tool error — aborting turn at iteration #{state.iteration}: #{message}"
    )

    Bus.emit(:system_event, %{
      event: :fatal_tool_error,
      session_id: state.session_id,
      iteration: state.iteration,
      reason: message
    })

    Phoenix.PubSub.broadcast(
      OptimalSystemAgent.PubSub,
      "osa:session:#{state.session_id}",
      {:osa_event,
       %{
         type: :system_event,
         event: :fatal_tool_error,
         session_id: state.session_id,
         reason: message
       }}
    )

    TerminalSource.halt("The turn stopped on a fatal tool error: #{message}", state, :error)
  end

  defp continue_after_tools(results, tool_calls, state, resample_snapshot) do
    # A successful `tool_search` has to change the NEXT request's tools array,
    # or the tools it just described stay uncallable on every native-tool
    # provider. Done here, at the tool-result boundary, because this is the one
    # join point every executed tool call passes through before the loop
    # decides whether to generate again. See `Loop.ToolDiscovery` for the
    # append-only/never-shrink rules that keep the cached prefix stable.
    state = ToolDiscovery.widen(state, results)

    # A tool ran, so the assistant text before it and the text after it are two
    # different blocks on screen — the tool's own cell is drawn between them.
    # End the segment so the next generation mints a fresh `message_id`.
    #
    # P0-4 extended this: every no-tool continuation that fires AFTER a complete
    # answer (auto-continue, coding nudge, both verification gates, the
    # announcement backstop, the output-token target) now also ends the segment,
    # because two full generations welding into one buffer with no boundary is
    # exactly the double-ending the TUI could not render apart. A just-crossed
    # compaction boundary and a stop hook still continue the open id, since those
    # resume one uninterrupted answer rather than starting a second.
    LLMClient.start_new_message_segment()

    # Per-iteration context-pressure emit (mid-turn meter fix): previously
    # Telemetry.emit_context_pressure/1 only fired at turn boundaries (loop.ex),
    # so the TUI context bar stayed frozen while a single turn ran many tool
    # calls even though state.messages (and the char-count fallback estimate)
    # grows with every tool result. Emitting here, right after this
    # iteration's tool results are folded into state.messages and before the
    # next model call / recursive run(state), makes the meter climb live.
    # Cheap: at most once per ReAct iteration, and estimate_tokens is a
    # char/word heuristic guarded by emit_context_pressure's own rescue.
    Telemetry.emit_context_pressure(state)

    # Always return computer-use results to the model. In particular, a
    # screenshot is an observation, not a completed task: the next iteration
    # must inspect it, perform the requested action, and verify the outcome.
    # The former computer_use fast-return ended the turn at the screenshot and
    # surfaced only `[image: ...]` to the user.
    Checkpoint.checkpoint_state(state)

    state = ToolExecutor.inject_read_nudges(state, tool_calls)

    # Invalidate system message cache if memory_save ran successfully
    if Enum.any?(tool_calls, fn tc -> tc.name == "memory_save" end) and
         Enum.any?(results, fn {tc, {_msg, result_str}} ->
           tc.name == "memory_save" and not String.starts_with?(result_str, "Error:")
         end) do
      Process.put(:osa_memory_version, Process.get(:osa_memory_version, 0) + 1)
    end

    state = inject_post_tool_nudges(state, tool_calls)

    # Advisor auto-triggers #1 and #2 ("plan made" / "risky action") — see
    # `Advisor` moduledoc. Both fire AFTER the tool call resolves rather than
    # gating it: the model has already emitted (and by this point executed)
    # the tool_use, so there is no free "pause and ask" point that does not
    # add a synchronous paid round-trip's latency to every risky tool call.
    # The advice still lands before the model decides its NEXT step, which is
    # what actually matters for "sanity check before compounding". Reuses
    # `StepRouter`'s risky deny-list rather than a second copy of it.
    state = maybe_advise_plan_made(state, tool_calls, results)
    state = maybe_advise_risky_action(state, tool_calls)

    case DoomLoop.check(results, tool_calls, state) do
      {:halt, doom_message, halted_state} ->
        Resample.handle(doom_message, halted_state, resample_snapshot, &run/1)

      {:ok, state} ->
        # The regulation core (item 1/6/11/14) — a unified pain score over
        # the SAME per-iteration evidence the doom-loop detectors above just
        # updated, plus the homeostat's context/cost/progress/error bands.
        # Ordered AFTER `DoomLoop.check/3`, never before: a doom-loop halt
        # already ends the turn, so there is nothing left to regulate, and
        # `DoomLoop`'s own counters (`:windowed_call_keys`,
        # `:stall_checkpoint_count`, `:reasoning_only_streak`, …) must already
        # reflect this iteration before `Regulation.Signals` reads them.
        #
        # A pain-triggered pause is marked `:control`, not routed through
        # `Resample`: it hands the turn back to the user, it does not discard
        # the last response and re-roll it (see `Regulation.regulate/3`).
        case OptimalSystemAgent.Agent.Loop.Regulation.regulate(results, tool_calls, state) do
          {:halt, pain_message, halted_state} ->
            TerminalSource.halt(pain_message, halted_state, :control)

          {:ok, state} ->
            continue_after_regulation(results, state)
        end
    end
  end

  defp continue_after_regulation(results, state) do
    # Clean turn — reset the consecutive-resample budget so recovery
    # attempts bound only a *stuck* stretch, not the session lifetime.
    state = Map.put(state, :doom_resamples, 0)

    # Advisor auto-trigger #3 ("stuck"): the graded escalation sequence
    # (`DoomLoop.Escalation`) just injected its FINAL nudge this tick. Fires
    # exactly once per exhaustion. Never blocks: a disabled, unconfigured or
    # capped advisor leaves `state` untouched.
    state =
      if Map.get(state, :escalated_this_tick, false) and
           Map.get(state, :graded_escalation_count, 0) >=
             OptimalSystemAgent.Agent.Loop.DoomLoop.Escalation.max_steps() do
        OptimalSystemAgent.Agent.Loop.Advisor.maybe_auto_consult(
          state,
          :stuck,
          "graded escalation nudges are exhausted; the same failure signature keeps repeating"
        )
      else
        state
      end

    # Shared per-turn recovery budget (P2 audit gap C): a REASK or
    # terminal invalid-arguments result from `ToolArgValidator` is a
    # failure-recovery attempt exactly like a truncation or a cut-off
    # stream, and must count against the same ceiling. `ToolArgValidator`
    # only bounds ONE tool at a time (its own cap resets the moment that
    # tool validates cleanly once), so a model alternating between
    # different malformed calls — or between a validator reask and an
    # unrelated truncation — could keep "recovering" indefinitely with
    # nothing watching the total.
    if Enum.any?(results, fn {_tc, {tool_msg, _result_str}} ->
         content = Map.get(tool_msg, :content) || Map.get(tool_msg, "content")
         ToolArgValidator.reask_message?(content)
       end) do
      case spend_recovery(state, "invalid tool-call arguments") do
        {:exhausted, state} ->
          halt_recovery_exhausted(state, "invalid tool-call arguments")

        {:ok, state} ->
          continue_after_tools_ok(state)
      end
    else
      continue_after_tools_ok(state)
    end
  end

  # Advisor auto-trigger #1: a plan was just made. Fires once, when
  # `exit_plan_mode` resolved WITHOUT an error result — the same success test
  # the `memory_save` cache-invalidation check above uses.
  defp maybe_advise_plan_made(state, tool_calls, results) do
    plan_made? =
      Enum.any?(tool_calls, fn tc -> tc.name == "exit_plan_mode" end) and
        Enum.any?(results, fn {tc, {_msg, result_str}} ->
          tc.name == "exit_plan_mode" and not String.starts_with?(result_str, "Error:")
        end)

    if plan_made? do
      OptimalSystemAgent.Agent.Loop.Advisor.maybe_auto_consult(
        state,
        :plan_made,
        "a plan was just proposed via exit_plan_mode"
      )
    else
      state
    end
  end

  # Advisor auto-trigger #2: at least one KNOWN risky/write/execute tool
  # (`StepRouter.risky?/1` — same deny-list `StepRouter` uses to decide
  # per-step model routing, not a second copy of it) ran this iteration.
  #
  # The advisor is given the calls themselves, not just their names. With the
  # names alone every answer was some form of "I can't sanity-check a command
  # I haven't seen" (91 of 91 on one measured session).
  defp maybe_advise_risky_action(state, tool_calls) do
    risky_calls =
      Enum.filter(tool_calls, &OptimalSystemAgent.Providers.StepRouter.risky?(&1.name))

    if risky_calls != [] do
      OptimalSystemAgent.Agent.Loop.Advisor.maybe_auto_consult(
        state,
        :risky_action,
        Enum.map_join(risky_calls, "\n", &describe_call_for_advisor/1)
      )
    else
      state
    end
  end

  @advisor_call_args_max_chars 600

  defp describe_call_for_advisor(tc) do
    args =
      case Map.get(tc, :arguments) do
        a when is_binary(a) -> a
        a when is_map(a) -> Jason.encode!(a)
        _ -> ""
      end

    "- #{tc.name}: " <> String.slice(args, 0, @advisor_call_args_max_chars)
  rescue
    _ -> "- #{Map.get(tc, :name)}"
  end

  # The "normal" continuation once `continue_after_tools/4` has decided this
  # turn is not doom-looping and has not exhausted the shared recovery budget.
  defp continue_after_tools_ok(state) do
    # Auto-mode: if the safety Guardian paused this session after N blocked
    # dangerous actions, halt the loop and surface a review prompt instead
    # of recursing into another unattended iteration.
    if state.permission_tier == :auto and
         OptimalSystemAgent.Agent.Safety.Guardian.paused?(state.session_id) do
      blocks = OptimalSystemAgent.Agent.Safety.Guardian.block_count(state.session_id)

      pause_message =
        "Auto-mode paused for review: #{blocks} dangerous action(s) were blocked. " <>
          "Review the blocked calls, then resume to continue."

      TerminalSource.halt(pause_message, state, :control)
    else
      # Goal-level verification runs HERE — at the tool-result boundary,
      # before the next generation — and nowhere else. Two reasons:
      #
      #   1. ONE ENDING. Assistant text streams to the user token-by-token,
      #      so a conclusion cannot be retracted once generated. Verifying
      #      after a text response and then looping is what made a turn end
      #      twice. Verifying here puts the panel's findings in context
      #      *before* the model writes its conclusion, so there is exactly
      #      one.
      #   2. CHEAP BY DEFAULT. `maybe_gate/1` is a three-tier gate: free
      #      local skips → one cheap triage call → the expensive skeptic
      #      panel only on `candidate_complete`. It appends at most one
      #      system directive and never raises.
      state = GoalVerifier.maybe_gate(state)
      run(state)
    end
  end

  @doc false
  # Turn-level retry budget for a stream idle timeout. Public for tests.
  def max_idle_timeout_retries, do: @max_idle_timeout_retries

  @doc false
  # True for the structured idle-timeout reason minted by `LLMClient` (and for
  # the legacy bare-string form, and for either wrapped in a `:stream_error`).
  # This is the RETRYABLE classification: an idle stream is a transient
  # connection failure, not a terminal turn error.
  def idle_timeout?({:idle_timeout, _}), do: true
  def idle_timeout?({:stream_error, reason}), do: idle_timeout?(reason)
  def idle_timeout?({:stream_error, reason, _partial}), do: idle_timeout?(reason)
  def idle_timeout?(reason) when is_binary(reason), do: String.contains?(reason, "went silent")
  def idle_timeout?(_), do: false

  # Assistant text that streamed before the failure, when the reason carries it.
  defp idle_partial({:idle_timeout, %{partial: p}}) when is_binary(p), do: p
  defp idle_partial({:stream_error, reason}), do: idle_partial(reason)
  defp idle_partial({:stream_error, reason, _}), do: idle_partial(reason)
  defp idle_partial({:watchdog_abort, %{content: p}}) when is_binary(p), do: p
  defp idle_partial(_), do: ""

  # Drain the streaming tool executor into message history on the ERROR path.
  # Returns `{state, executed_tool_names}`.
  # Guard against double-appending the partial when `commit_streamed_tool_results`
  # already synthesized an assistant message carrying it (the streamed-tools
  # path uses the partial as that message's content).
  defp last_message_is_this_assistant?(messages, partial) do
    case List.last(messages) do
      %{role: "assistant", content: ^partial} -> true
      _ -> false
    end
  end

  defp commit_streamed_tool_results(state, reason) do
    ctx = Process.get(:osa_streaming_tool_ctx)

    result = StreamingToolExecutor.drain_to_messages(ctx, idle_partial(reason))
    Process.delete(:osa_streaming_tool_ctx)

    case result do
      {:ok, msgs, names} ->
        Logger.warning(
          "[loop] LLM call failed AFTER #{length(names)} tool(s) had already executed " <>
            "(#{Enum.join(names, ", ")}) — committing their results to history so the turn " <>
            "resumes instead of re-running them"
        )

        {%{state | messages: state.messages ++ msgs}, names}

      :none ->
        {state, []}
    end
  end

  # Appended to a terminal LLM error message when tools already ran this turn.
  # The model reads this back as conversation context, so it must say plainly
  # that the work is done and must not be repeated.
  defp executed_tools_note([]), do: ""

  defp executed_tools_note(names) do
    "\n\n[System: #{length(names)} tool call(s) — #{Enum.join(names, ", ")} — ALREADY EXECUTED " <>
      "before this failure and their results are recorded above. Do NOT run them again; " <>
      "continue from those results.]"
  end

  @interrupt_marker "[Request interrupted by user]"
  @interrupt_marker_tool_use "[Request interrupted by user for tool use]"

  @doc false
  # The synthetic user-marker strings an interrupted turn ends with. Public so
  # Loop.run_and_reply can skip the assistant append for interrupted turns and
  # the TUI contract (is_interrupt_marker in handle_actions.rs) stays in sync.
  def interrupt_markers, do: [@interrupt_marker, @interrupt_marker_tool_use]

  # Port of CC's onCancel ordering (REPL.tsx / messages.ts): [partial assistant
  # text] → [is_error tool_results for orphaned tool_use] → [user interrupt
  # marker]. Returns {marker, state} so the marker doubles as the turn's
  # response string (the TUI renders it as a styled "Interrupted" line).
  defp finalize_interrupt(state, partial) do
    messages = state.messages

    messages =
      if is_binary(partial) and String.trim(partial) != "" do
        messages ++ [%{role: "assistant", content: partial}]
      else
        messages
      end

    {messages, tool_use?} = fill_orphaned_tool_results(messages)

    marker = if tool_use?, do: @interrupt_marker_tool_use, else: @interrupt_marker

    # `scaffold: true` flags this as a synthetic message the loop injected, not
    # something the user typed. `/undo` (and anything else walking back to the
    # last real user turn) can then skip it by FLAG rather than by string-
    # matching the marker text — a content match breaks the moment the wording
    # changes or a user types the marker verbatim.
    state = %{
      state
      | messages: messages ++ [%{role: "user", content: marker, scaffold: true}]
    }

    {marker, state}
  end

  # CC yieldMissingToolResultBlocks: every `tool_use` that never received a
  # `tool_result` gets a synthetic "Interrupted by user" result so the API
  # history stays valid on the next turn.
  #
  # This scans EVERY assistant message, not just `List.last/1`. The last-message
  # check was a latent permanent-corruption bug: `finalize_interrupt/2` appends
  # the partial assistant TEXT before calling here, so an assistant message
  # carrying both streamed text and tool calls was no longer last and its
  # `tool_use` blocks were never filled. A strict provider (Anthropic, Gemini)
  # rejects the whole request over one orphan — and because the transcript is
  # persisted, that rejection then repeats on EVERY subsequent turn, forever.
  #
  # Each synthetic result is inserted IMMEDIATELY AFTER the assistant message
  # that owns it, not appended at the end: Anthropic requires the `tool_result`
  # blocks to be in the message directly following their `tool_use`, so a tail
  # append would trade one invalid transcript for another.
  #
  # Delegates the scan/insert to `Providers.HistorySanitizer` (shared with the
  # pre-flight/one-shot-repair call sites — same orphan definition, same
  # insert-immediately-after placement) and supplies this call site's own
  # placeholder wording, distinct from the sanitizer's generic default and
  # from `Loop.init/1`'s crash-restore wording.
  defp fill_orphaned_tool_results(messages) do
    {messages, filled_any?} =
      OptimalSystemAgent.Providers.HistorySanitizer.fill_missing_tool_results(
        messages,
        "Interrupted by user"
      )

    {messages, filled_any? or trailing_interrupted_tool?(messages)}
  end

  # True when the tool batch itself was killed (ToolOrchestrator appended
  # "Error: Interrupted by user" results) — the marker should then say
  # "for tool use".
  defp trailing_interrupted_tool?(messages) do
    case List.last(messages) do
      %{role: "tool", content: content} when is_binary(content) ->
        String.contains?(content, "Interrupted by user")

      _ ->
        false
    end
  end

  # Run Stop hooks (CC protocol). A command hook that exits 2 (or returns
  # decision:"block") surfaces through Dispatch as {:blocked, reason}: the
  # agent must NOT stop — the reason is injected as feedback and the loop
  # continues. `stop_hook_active` is set in the payload on continuation so
  # hook scripts can detect they already blocked once (CC's infinite-loop
  # guard); a hard cap of consecutive stop-hook continuations backstops
  # buggy hooks that ignore the flag.
  @stop_hook_max_continues 5

  defp run_stop_hooks(content, state) do
    continues = Process.get(:osa_stop_hook_continues, 0)

    payload = %{
      content: content,
      session_id: state.session_id,
      iteration: state.iteration,
      turn_count: state.turn_count,
      stop_hook_active: continues > 0
    }

    try do
      case OptimalSystemAgent.Agent.Hooks.run(:stop, payload) do
        {:blocked, reason} when continues < @stop_hook_max_continues ->
          Process.put(:osa_stop_hook_continues, continues + 1)

          inject = %{
            role: "system",
            content: "[Stop hook feedback — do not stop yet]\n" <> to_string(reason)
          }

          {:continue, inject, state}

        {:blocked, reason} ->
          Logger.warning(
            "[loop] Stop hook still blocking after #{continues} continuations — stopping anyway: #{inspect(reason)}"
          )

          clear_stop_hook_state()
          {:ok, state}

        {:ok, %{continue: true, message: msg}} ->
          Process.put(:osa_stop_hook_continues, continues + 1)
          inject = %{role: "system", content: msg}
          {:continue, inject, state}

        {:ok, %{override: new_content}} ->
          clear_stop_hook_state()
          {:override, new_content, state}

        _ ->
          clear_stop_hook_state()
          {:ok, state}
      end
    rescue
      _ -> {:ok, state}
    catch
      :exit, _ -> {:ok, state}
    end
  end

  defp clear_stop_hook_state, do: Process.delete(:osa_stop_hook_continues)

  # Inject pre-fetched memory results into context (from async prefetch)
  defp inject_prefetched_memory(context, memories) when is_list(memories) do
    memory_content =
      Enum.map(memories, fn m ->
        key = Map.get(m, :key, Map.get(m, :content, ""))
        "- #{key}"
      end)
      |> Enum.join("\n")

    if memory_content != "" do
      memory_msg = %{
        role: "system",
        content: "[Relevant memories]\n#{memory_content}"
      }

      %{context | messages: context.messages ++ [memory_msg]}
    else
      context
    end
  end

  # Drain any {:streaming_tool_block, tool_call} messages from the process mailbox
  # that arrived during the LLM streaming call. Each one triggers immediate execution.
  defp drain_streaming_tool_blocks(ctx, state) do
    receive do
      {:streaming_tool_block, tool_call} ->
        updated = StreamingToolExecutor.tool_block_complete(ctx, tool_call, state)
        drain_streaming_tool_blocks(updated, state)
    after
      # No more messages — return
      0 -> ctx
    end
  end

  # Explore-first nudge.
  #
  # Two things this used to do, and no longer does.
  #
  # 1. It counted `shell_execute` as a file mutation. `write_without_read?/1`
  #    still classifies it that way for its own callers, so the gate here is
  #    the narrower `Guardrails.blind_file_write?/1`: a first-turn `ls -la /app`
  #    is not a blind write, and telling the model it "modified existing files"
  #    when it ran a read-only command is a false statement injected into its
  #    context. Measured firing on seven bench runs whose first tool call was a
  #    plain shell probe, including `cancel-async-tasks`, which OSA failed.
  #
  # 2. It closed with "read what you changed to verify it's correct" — a
  #    re-read instruction that directly contradicts SYSTEM_LEAN §2.4 ("Never
  #    re-read after a successful edit — the tool errors if it failed, so
  #    success *is* the confirmation"). That sentence bought a whole extra
  #    read turn per firing and taught the read→edit→read rhythm the context
  #    cost is quadratic in.
  #
  # The 5+-tools "consider create_skill" nudge that used to live here is gone
  # outright. It fired on exactly the batched turns we want more of and read as
  # a correction; 5.6% of measured turns issue >1 tool call and none of them
  # should be answered with a suggestion to stop and write a skill.
  defp inject_post_tool_nudges(state, tool_calls) do
    if state.iteration == 1 and
         state.auto_continues < 2 and
         Guardrails.blind_file_write?(tool_calls) do
      Logger.info("[loop] Explore-first nudge: model edited files before reading (iteration 1)")

      nudge = %{
        role: "user",
        content:
          "[System: You edited files you have not read this session. " <>
            "Explore before you act: read the relevant files so your changes match " <>
            "the existing conventions and don't clobber code you haven't seen.]"
      }

      %{state | messages: state.messages ++ [nudge], auto_continues: state.auto_continues + 1}
    else
      state
    end
  end

  # Frozen system prompt cache — avoids rebuilding the system message on every
  # iteration within a single process_message call. Cache key includes plan_mode,
  # session_id, memory version, and channel so it auto-invalidates on any change.
  #
  # ## The hit path used to rebuild everything anyway
  #
  # This read:
  #
  #     {^cache_key, cached} ->
  #       full = Context.build(state)
  #       %{full | messages: [cached | rest]}
  #
  # `Context.build/1` is the expensive call — it resolves the window, picks and
  # fetches the static base, then assembles TWENTY-ONE dynamic blocks against a
  # token budget (world state, git info, workspace overview, tasks, scratchpad,
  # skills, episodic and semantic recall, …). The cached branch paid all of it
  # and then threw the only product away, keeping just the conversation tail it
  # already had in hand. Every ReAct iteration past the first therefore did the
  # full assembly for nothing, and the "cache" reported a hit while doing so —
  # which is the worst failure mode available to a cache, because the cost is
  # hidden rather than removed.
  #
  # `build/1` returns exactly `[system_msg | conversation]` where `conversation`
  # is `state.messages` verbatim (it applies no trimming of its own — compaction
  # runs earlier, in `TurnPipeline`). So a hit is the concatenation below, and
  # nothing else. `Context.build_count/0` pins this.
  defp cached_context(state) do
    cache_key =
      {state.plan_mode, state.session_id, Process.get(:osa_memory_version, 0), state.channel}

    case Process.get(:osa_system_msg_cache) do
      {^cache_key, cached_system_msg} when cached_system_msg != nil ->
        %{messages: [cached_system_msg | state.messages || []]}

      _ ->
        full = Context.build(state)

        case full do
          %{messages: [system_msg | _]} when system_msg != nil ->
            Process.put(:osa_system_msg_cache, {cache_key, system_msg})
            full

          _ ->
            full
        end
    end
  end

  @doc false
  # Test seam for the cache above. Named rather than exposing the private
  # function so the contract under test is "the loop's context for this state",
  # not an implementation detail.
  def context_for_iteration(state), do: cached_context(state)

  defp maybe_inject_memory(context, %{iteration: 0, session_id: sid}) do
    try do
      injected = OptimalSystemAgent.Memory.Synthesis.inject(context.messages, sid)
      %{context | messages: injected}
    rescue
      e ->
        Logger.debug("[loop] Memory injection skipped: #{inspect(e)}")
        context
    end
  end

  defp maybe_inject_memory(context, _state), do: context

  # Mid-turn steer drain (primitive #32). Destructively pulls any steer
  # directives queued for this session out of the ETS steer queue and appends
  # them to state.messages as system directives. Returns state unchanged when
  # nothing is queued (the common per-step case).
  defp inject_pending_steer(%{session_id: sid} = state) do
    case OptimalSystemAgent.Agent.Loop.Steer.checkout(sid) do
      :empty ->
        state

      {receipt, texts} ->
        if inbox_receipt_delivered?(state.messages, receipt) do
          acknowledge_replayed(
            fn -> OptimalSystemAgent.Agent.Loop.Steer.acknowledge(sid, receipt) end,
            fn -> OptimalSystemAgent.Agent.Loop.Steer.release(sid, receipt) end
          )

          state
        else
          Logger.info(
            "[loop] Mid-turn steer: folded #{length(texts)} directive(s) into session #{sid} at iteration #{state.iteration}"
          )

          Bus.emit(:system_event, %{
            event: :steer_injected,
            session_id: sid,
            iteration: state.iteration,
            count: length(texts)
          })

          injected =
            texts
            |> OptimalSystemAgent.Agent.Loop.Steer.to_messages()
            |> mark_inbox_receipt(receipt)

          next_state = %{
            state
            | messages: state.messages ++ injected
          }

          persist_inbox_delivery(
            state,
            next_state,
            fn -> OptimalSystemAgent.Agent.Loop.Steer.acknowledge(sid, receipt) end,
            fn -> OptimalSystemAgent.Agent.Loop.Steer.release(sid, receipt) end
          )
        end
    end
  end

  # WS6 — background task-notification drain. Runs at the same step boundary
  # as the steer drain: pulls queued <task-notification> payloads for this
  # session and appends them as system messages, so a BUSY turn reacts to
  # background completions on its very next LLM call. Announces the drain on
  # the session topic so the TUI shows why the agent pivots.
  defp inject_pending_task_notifications(%{session_id: sid} = state) do
    case OptimalSystemAgent.Agent.TaskNotifications.checkout(sid) do
      :empty ->
        state

      {receipt, notifs} ->
        if inbox_receipt_delivered?(state.messages, receipt) do
          acknowledge_replayed(
            fn ->
              OptimalSystemAgent.Agent.TaskNotifications.acknowledge(sid, receipt, notifs)
            end,
            fn -> OptimalSystemAgent.Agent.TaskNotifications.release(sid, receipt) end
          )

          state
        else
          Logger.info(
            "[loop] Task notifications: folded #{length(notifs)} into session #{sid} at iteration #{state.iteration}"
          )

          Bus.emit(:system_event, %{
            event: :task_notification_injected,
            session_id: sid,
            iteration: state.iteration,
            count: length(notifs)
          })

          OptimalSystemAgent.Agent.TaskNotifications.announce(sid, notifs)

          injected =
            notifs
            |> OptimalSystemAgent.Agent.TaskNotifications.to_messages()
            |> mark_inbox_receipt(receipt)

          next_state = %{
            state
            | messages: state.messages ++ injected
          }

          persist_inbox_delivery(
            state,
            next_state,
            fn ->
              OptimalSystemAgent.Agent.TaskNotifications.acknowledge(sid, receipt, notifs)
            end,
            fn -> OptimalSystemAgent.Agent.TaskNotifications.release(sid, receipt) end
          )
        end
    end
  end

  defp mark_inbox_receipt(messages, receipt),
    do: Enum.map(messages, &Map.put(&1, :durable_inbox_ids, receipt))

  defp inbox_receipt_delivered?(messages, receipt) do
    delivered =
      messages
      |> Enum.flat_map(&(&1[:durable_inbox_ids] || &1["durable_inbox_ids"] || []))
      |> MapSet.new()

    Enum.all?(receipt, &MapSet.member?(delivered, &1))
  end

  defp acknowledge_replayed(acknowledge, release) do
    case acknowledge.() do
      :ok -> :ok
      {:error, _reason} -> release.()
    end
  end

  defp persist_inbox_delivery(previous_state, next_state, acknowledge, release) do
    case OptimalSystemAgent.Agent.SessionPersistence.save(
           next_state.session_id,
           next_state.messages,
           next_state.working_dir
         ) do
      :ok ->
        case acknowledge.() do
          :ok ->
            next_state

          {:error, reason} ->
            release.()
            Logger.error("[loop] durable inbox acknowledgement failed: #{inspect(reason)}")
            next_state
        end

      {:error, reason} ->
        release.()
        Logger.error("[loop] durable inbox delivery failed: #{inspect(reason)}")
        previous_state
    end
  end

  defp inject_pending_agent_messages(context, state) do
    messages =
      try do
        OptimalSystemAgent.Tools.Builtins.SendMessage.drain_pending_messages(state.session_id)
      rescue
        _ -> []
      end

    if messages == [] do
      context
    else
      injections =
        Enum.map(messages, fn msg ->
          %{
            role: "system",
            content: "[Message from agent #{msg.from}]: #{msg.content}"
          }
        end)

      %{context | messages: context.messages ++ injections}
    end
  end

  defp context_overflow?(reason) do
    String.contains?(reason, "context_length") or
      String.contains?(reason, "max_tokens") or
      String.contains?(reason, "maximum context length") or
      String.contains?(reason, "token limit")
  end
end
