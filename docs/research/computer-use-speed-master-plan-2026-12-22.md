# OSA computer use & speed master plan (2026-12-22)

Research synthesis across six sources:

- OpenAI Codex CLI harness teardown (`openai/codex` @ `254fb63`, v0.180.0)
- Coding-agent harness landscape (22 harnesses: Claude Code, OpenCode, Gemini CLI, Qwen Code, Aider, Goose, Cline, Roo, Kilo, Crush, pi, OpenHands, SWE-agent, mini-swe-agent, smolagents, Letta Code, OpenClaw, Amp, Cursor CLI, Factory Droid, Devin, Kiro)
- Computer-use / GUI-agent state of the art (Anthropic `computer_toolset_20260801`, OpenAI CUA, Gemini computer use, browser-use 1.0, cua-driver, HCU, UI-TARS/Agent TARS, Playwright MCP, OmniParser, OSWorld)
- **Optimal Sky** (`miosa-desktop` `origin/main` v0.1.50, 212 Sky files, `docs/sky/`)
- **Optimal CUA** (`Miosa-osa/Optimal` `lib/optimal/tools/builtins/computer*`, `machine_work.ex`)
- **Miosa Desktop runner** (`miosa-desktop` `packages/runner`: harness adapters, session journal, approvals, resume)
- OSA audit (this tree @ `ccf1f91b`, v1.0.211)

Full raw reports live at `/tmp/osa-research-20261222/` on the research machine.

---

## 1. What OSA already does well (keep)

- Streaming everywhere; eager mid-stream tool execution on Anthropic; conflict-aware parallel dispatch (max 10).
- Prompt-cache restructure: measured 93.5% hit rate; Codex-style world-state diff ledger; volatile tail after history.
- Provider resilience, fallback chain, credential pool, circuit breaker.
- 133 builtins, deferred tool loading, session-pinned tool order.
- Warm daemon (`osagent serve`) the TUI attaches to.

## 2. What the best harnesses do that OSA does not

### 2.1 Computer use

| Source | Technique | Why it matters |
|---|---|---|
| Optimal Sky | 150-item AX table, scored text + semantic grounding (exact/prefix/contains/Dice; leaf-over-container pruning; 28 concept groups + glyph aliases) | 6.4 ms AX scan, 0.4 ms match; ScreenSpot-Pro 30/30 on <0.07% Retina targets |
| Optimal Sky | Vision waterfall: AX → Apple Vision OCR (Fast, no correction, 150 items) → local VLM (Deja/Deixis) with logprob "not found" gate → OCR fallback | <10 ms for most clicks; local vision only when needed |
| Optimal Sky | Click-miss self-heal: 320 px zoomed crop from the retained frame + hint; second miss escalates; stale-frame auto re-ground once | Recovers from off-by-a-few-px misses without a fresh screenshot |
| Optimal Sky | OS-state outcome verification + 128×128 tone map + frame digest cache | Skips redundant post-action screenshots; tolerates blinking cursors |
| Optimal Sky | CGEventPostToPid paired click, Unicode typing without clipboard, hands-busy yield, AXPress fast path, occlusion/focus hit-tests, Esc-Esc abort | 1-5 ms input vs 146 ms subprocess |
| Optimal Sky | Batch executor (≤40 steps) with per-step `expect`, hotkey burst coalescing, pacing modes | Cuts model round trips; deterministic multi-step flows |
| Optimal Sky | Tier-0 deterministic reflex router (regex rules, 0.017 ms p50, 47/47 natural speech + 10/10 safety traps) + trace memory | Simple commands skip the LLM entirely |
| Optimal Sky | Zero-thinking fast motor (Gemini `thinkingBudget: 0`, DeepSeek `thinking: disabled`, gpt-4.1-mini, loopback MLX/Ollama), NO_REPLY sentinel, rolling context rotation (50K tokens / 40 turns / 1 h / 32K journal chars / 16 MB images) | 873 ms – 1.26 s TTFT live; 56K-120K compaction in 0.72 ms |
| Optimal Sky | Single `inputReview` policy gate: hard human-control floor (passwords/2FA/OTP/secrets/lock screen/OS permission dialogs), checkout-page always-ask, payment/delete/send gates, 30 s confirm (timeout = deny) | Safe autonomy without prompting every click |
| Optimal Sky | Frame text format: frame id + coordinate-space note + 30 s expiry + untrusted AX table wrapped in `<untrusted_observation>` | Prevents prompt injection from screen text; anchors coordinates |
| Optimal Sky | SkyBench: 5 suites, 140/140, versioned JSON baselines | Makes regressions visible |
| Optimal CUA | Flat `computer.*` tool family (26 tools): patch-budget screenshot (≤1,058,400 px, JPEG q85, scale tuple), normalized 0-1000 coordinates, `find_element`, `plan_actions`, `loop_guard`, `finished` halt contract, `call_user` | Clean per-action schemas; model-friendly coordinates |
| Optimal CUA | `machine_work.ex`: machine Build turns write a checklist with `task_write` first, keep working until every item is done, only stop at a real wall (login/2FA/captcha/payment/irreversible) | Fixes "model hands the work back to the user" |
| Optimal CUA | Auto-verification screenshot 300 ms after every mutating action (UI event, not model-visible) | Live feedback for the human |
| Codex | CUA as REPL plugin (`cua_repl` / `node_repl`): model writes JS that batches screenshot → inspect → click → type → verify in one call | Order-of-magnitude fewer round trips |
| Codex | Separate Guardian reviewer model for risky CUA actions + `confirmation_policies` `_meta` + per-app/origin allowlists | Auto-review instead of blocking prompts |
| Anthropic / HCU | `act` batching with stop-at-first-failure, trailing screenshot; `settle` + condition waits; `zoom` region; AX refs + diff after every mutation | State-of-the-art accuracy per step |
| browser-use / Playwright MCP | AX snapshot first with refs (`[ref] role "name" = value`), 3000-char cap, screenshots on demand | Far fewer image tokens on web |

### 2.2 Speed / context

| Source | Technique |
|---|---|
| Codex | WebSocket Responses transport with preconnect + incremental continuation + zstd; SSE fallback |
| Codex | Streaming tool dispatch while the model is still emitting; parallel-safe read lock vs mutating write lock |
| Codex | Startup prewarm (model, MCP, shell snapshot); persistent PTY sessions (`exec_command` + `write_stdin`, 10 s yield, 10k-token output cap, 50/50 head/tail) |
| Codex | World-state diff context (stable prefix for cache); model-owned prompt/config catalog with ETag; compaction at 90% with async background compaction |
| Factory / OpenCode / Qwen / pi | Programmatic tool calling / script mode: one sandboxed script runs many tool calls, returns only final output (Factory: 312 calls → 2 requests, ~3.1M → ~61k input tokens) |
| Factory / OpenCode | Explicit prompt-cache engineering: append-only requests, new MCP tools appended at the end, model-aware breakpoints (max 4), retry on the cache-holding provider |
| OpenCode / Crush / Claude Code | Background precomputed compaction 60k before ceiling; shrink ladder 0.85/0.7/0.5/0.35; transcript spill to file; parallel summary sections; post-compaction reload manifest |
| Qwen / Gemini / Crush | Tool-output spill with paging tool + SHA-256; dedupe file reads by inode/mtime; batch-aligned pruning to protect cache prefix |
| OSA audit | `ImageBudget` re-serializes the entire request body even with zero images; token estimation is a regex pass over full history; memory prefetch waits up to 2 s; blocking compaction; 300 s idle timeouts / 11 retries; prefix ≈ 17.7k tokens/call; 1.00 tool calls/turn and 9.4% duplicate calls |
| Miosa Desktop runner | Harness adapter contract (Claude Agent SDK/stream-json, Codex app-server JSON-RPC, OpenCode serve+SSE), normalized Session → Turn → Items with `{epoch, seq}` cursor, journal with redaction, approval items replayed across restarts, resume rules, worktrees, tmux terminals, hybrid sandbox over SSH tunnel |

---

## 3. Target architecture for OSA

```
                     ┌─────────────────────── Agent loop ───────────────────────┐
 user text / voice → │  Reflex tier-0 (pure regex, <1 ms)  → fast path, no LLM │
                     │  else LLM loop: streaming + streaming tool dispatch      │
                     │  context: static base + world-state diff + rolling CU   │
                     └───────────────┬──────────────────────────────────────────┘
                                     │ tool calls
      ┌──────────────────────────────┼──────────────────────────────────────────┐
      │ computer_use                 │ code tools / script mode                │
      │  act (batch) / find / zoom   │  shell / files / apply_patch            │
      │  wait_for / settle           └──────────────────────────────────────────┘
      │  get_tree (diff + compact)                    │
      │  screenshot (normalized, scale tuple)         │
      │  policy: input_review + human-control floor   │
      └───────────────┬───────────────────────────────┘
                      │ per-session GenServer (ETS refs, frame lease, trace memory)
      ┌───────────────▼──────────────────────────────────────────────────────────┐
      │ native helpers (persistent, one per session)                             │
      │  macOS: batched AX scan (60 ms budget, 200 nodes) · Vision OCR ·          │
      │         ScreenCaptureKit JPEG + tone map + sha256 · CGEvent input         │
      │  Linux X11: xdotool/AT-SPI2 · Wayland: portal/ydotool · Windows: UIA      │
      └──────────────────────────────────────────────────────────────────────────┘
```

---

## 4. Phased roadmap

### Phase 0 — done in this branch (`feat/computer-use-speed`)

1. **Read-only computer_use actions no longer prompt.** `ToolExecutor.maybe_ask` consults the structured `read_only?/2` callback, so `screenshot`, `get_tree`, `find`, `wait_for`, `settle` are auto-allowed; mutating actions still hit the gate.
2. **Server timeout / retry fixed.** GenServer call timeout 30 s → 130 s (above the 120 s adapter deadline and 30 s max wait); mutating actions are never retried after a timeout, only after `:noproc` or when read-only.
3. **`act` batch action** — ordered steps in one call, stop at first failure, remaining marked "Not executed".
4. **`wait_for` / `settle`** — condition waits on the AX tree (text / window_title / target ref, `gone: true`) and stability wait (`quiet_ms`), no blind sleeps.
5. **`find` action** — search the AX tree by text/role, scored (exact > prefix > contains > token overlap), returns refs + positions.
6. **`get_tree` temporal diff wired** — first call full, later calls return only changes ("No changes…" when identical), `full: true` / `force_refresh: true` overrides, `compact: true` drops non-interactive lines and caps at 4 KB.
7. **Screenshot normalization + Retina coordinate mapping** — macOS captures are resized to logical-point dimensions (capped 1568 px / 1.15 MP) and JPEG q80 encoded; model coordinates from the returned image are scaled back to OS points automatically; `raw: true` keeps PNG.
8. **Keyframe doom-loop check O(n²) → O(1)** — reads only the last 16 KB of the journal.
9. **`ImageBudget` skips text-only bodies** — no full JSON re-serialize when there are no images.
10. **Memory prefetch wait 2 s → 250 ms** — on timeout the turn continues without memory instead of running a second synchronous search.
11. **Computer-use policy gate (`ComputerUse.Policy`)** — hard human-control floor (typing secrets/credentials, password/2FA/OTP/verification-code controls denied outright) and consequential-action confirmation (Pay/Buy/Delete/Send/Submit/Confirm return "Approval required" until retried with `confirmed: true` after asking the user). Enforced on single actions and every step of `act`.
12. **Guard rails** — repeated identical action/result reflects at 2 ("Trajectory reflection") and halts at 4 (`DOOM_LOOP_HALTED`); an uncertain mutating failure (timeout/unavailable) sets `UNCERTAIN_ACTION_REQUIRES_OBSERVE` until a perception call (`screenshot`/`get_tree`/`find`) clears it; read-only calls never trigger the loop guard.
13. **Machine-work checklist instruction** — the computer_use prompt now requires a `task_write` checklist first for goals with >2 steps, marks items done only after seeing it, and stops only at a real wall.

Tests: 323+ targeted tests green (computer_use, policy, permissions, image budget, multimodal assembly).

### Phase 1 — native helper + grounding (next)

- Extend `native/macos/AccessibilityHelper`:
  - `snapshot`: `AXUIElementCopyMultipleAttributeValues` batched attributes, 50 ms per-node timeout, 60 ms budget, 200 nodes, depth 10; never read `AXValue` on secure/editable fields; skip protected; return `window_id`, `pid`, `title`, `frame`, `node_count`, `complete`.
  - `ocr` command: Apple Vision, `recognitionLevel = Fast`, `usesLanguageCorrection = NO`, 150 items.
  - `screen` command: NSScreen bounds + `backingScaleFactor` (replace the JXA call).
  - `input`: paired preallocated `CGEventPostToPid` click, Unicode typing via `CGEventKeyboardSetUnicodeString`, hands-busy check (`CGEventSourceSecondsSinceLastEventType`), AXPress-at-point.
- `native/macos/ScreenShare` (ScreenCaptureKit): JPEG q0.8 on the worker, 1440 longest side, 128×128 tone map, sha256 stamp, `ignoreShadows`, `includeChildWindows=false`; reuse this helper for `computer_use` screenshots instead of `screencapture` + `sips`.
- Persistent helper process per session (JSON-lines over stdio port) to remove per-action `setsid` spawns.
- Port Sky's AX text/semantic grounding and leaf pruning into `ComputerUse.Accessibility` (concept table verbatim), and use it in `find` and in click-by-label.
- Frame lease (ETS, 30 s) + `<untrusted_observation>` wrapping for screen text.
- Click-miss self-heal: retain last frame, crop 320 px around the click, attach hint on unchanged outcome; escalate on second miss.
- OS-state verification: focused app/window title/control label/frame digest before/after; skip verification screenshot when changed.

### Phase 2 — policy, planning, reliability

- Extend `ComputerUse.Policy` (hard floor + consequential gate landed in Phase 0): checkout-page always-ask rules, 30 s confirm card (timeout = deny), OS permission dialogs, lock screen.
- Auto-verify UI event after mutating actions (Optimal handler pattern).
- `zoom` action (crop region, keep full-frame coordinate space).
- `wait_for` via AXObserver notifications instead of polling on macOS.
- Browser tool: AX/DOM snapshot + refs by default, screenshots on demand, `depth`/`max_chars`.

### Phase 3 — speed

- Script mode / programmatic tool calling: sandboxed JS/TS cell that calls OSA tools and returns only the final output (Factory pattern).
- Background precomputed compaction + shrink ladder + post-compaction reload manifest.
- Tool-output spill with paging tool; file-read dedup; batch-aligned pruning.
- Prompt-cache engineering: session-derived cache key, stable prefix checks in CI, new tools appended at the end, cache hit metrics in osabench.
- Streaming: iodata accumulation; coalesced delta broadcasts; fast-mode provider timeouts (60 s idle, 2-3 retries).
- Token estimation cache / wire the Rust tokenizer NIF.
- Startup prewarm: WS/connection preconnect where supported; shell snapshot prewarm; PTY sessions (`exec_command` + `write_stdin` equivalent).
- Tier-0 reflex router for simple computer commands (open app, scroll, switch window, hotkeys) — skip the LLM.
- Zero-thinking fast motor for computer-use turns; reasoning clamp to minimal/low unless deep work; slim tool profile for CU sessions.
- Rolling context for long computer-use sessions (rotation thresholds from Sky).

### Phase 4 — benchmarks & telemetry

- Port SkyBench: 47 router cases + 10 safety traps, 30 Retina grounding cases, 7 live macOS tasks, 30 voice/echo (only if OSA ships voice), 26 policy/compaction/motor cases.
- `computer-use-trace.jsonl`: ts, version, stage (ax/ocr/vision/action/verify/model), ms, tokens, error_code; rotate at 4 MB.
- `mix osa.bench` CU suite with wall time, LLM calls, tool calls, prompts, screenshot bytes, success rate; CI guards for prefix tokens and per-action latency.

---

## 5. Key files (OSA)

- `lib/optimal_system_agent/tools/builtins/computer_use/{tool,handler,server,constants,accessibility,keyframe,prompt}.ex`
- `lib/optimal_system_agent/tools/builtins/computer_use/adapters/macos.ex`
- `lib/optimal_system_agent/agent/loop/{tool_executor,react_loop}.ex`
- `lib/optimal_system_agent/providers/{image_budget,openai_compat,anthropic,resilience,prompt_cache}.ex`
- `native/macos/AccessibilityHelper/main.swift`, `native/macos/ScreenShare/`
- `lib/optimal_system_agent/open_computers/executor/direct/desktop/`

## 6. Source references

- Codex: `openai/codex` `codex-rs/core/src/session/turn.rs`, `core/src/client.rs`, `core/src/tools/parallel.rs`, `core/src/context/world_state/`, `protocol/src/mcp.rs:41`, `core/src/mcp_tool_call.rs:1725`, `prompts/templates/guardian/node_repl_policy.md`
- Sky: `miosa-desktop` `docs/sky/ARCHITECTURE.md`, `docs/sky/LIVE_ARCHITECTURE.md`, `apps/desktop/src/sky/axTextGrounding.ts`, `axSemanticGrounding.ts`, `skyReflexRouter.ts`, `sky/visit/batchExecutor.ts`, `sky/visitObserve.ts`, `sky/policy/review.ts`, `packages/runner/src/session/skyRollingContext.ts`, `packages/runner/src/adapters/skyDirectMotor.ts`
- Optimal CUA: `lib/optimal/tools/builtins/computer/*.ex`, `computer_use/handler.ex`, `lib/optimal/agent/loop/machine_work.ex`
- Miosa Desktop runner: `packages/runner/src/session/manager.ts`, `packages/runner/src/adapters/{claude,codex,opencode}/`, `packages/runner/src/journal/journal.ts`, `packages/protocol/src/protocol.ts`

---

## Status (2026-12-23): all phases implemented on `feat/computer-use-speed`

- **Phase 0** — done (see above).
- **Phase 1** — done: batched Swift AX scan (60 ms budget, 200 nodes, privacy-safe), Vision OCR, native `screen`/`state`/`crop`, CGEvent input upgrades (Unicode typing, AXPress, paired click, hands-busy), ScreenCaptureKit one-shot JPEG + tone + sha256, Sky grounding (text/semantic/leaf pruning/30 concept groups), frame leases + untrusted wrapping, click-miss self-heal, OS-state verification + tone drift + digest cache, `zoom`, policy extensions (checkout page, OS permission dialogs, lock screen, 30 s confirm).
- **Phase 2** — done: browser snapshot + refs + find, `computer.*` tools (plan_actions, finished halt, call_user, open_url, get_url, execute_javascript, read_text, wait_for_text), Windows UIA + Wayland AT-SPI2, capability-aware description, Guardian reviewer (opt-in), FinishGate, guard rails (doom loop reflect/halt, uncertain-action observe), machine-work checklist prompt.
- **Phase 3** — done: script mode (Node-sandboxed programmatic tool calling), tier-0 reflex router (47/47 + 10 safety traps) wired as a pre-LLM fast path, zero-thinking fast motor + reasoning policy, CU router + slim 6-tool profile, rolling context module, shell snapshot prewarm + `exec_command` persistent sessions, freeform `apply_patch` with fuzzy matching + streaming preview, background precomputed compaction + shrink ladder + reload manifest, tool-output profiles + paging, file-read dedup, prompt-cache key + history breakpoint + cache metrics + prefix budget guard, iodata streaming + coalesced deltas, interactive timeouts, token estimate cache, prompt catalog with ETag, WebSocket transport scaffolding.
- **Phase 4** — done: SkyBench port (47/47 speech + traps, 30/30 grounding, 26/26 policy/motor, 7/7 live macOS), `scripts/osa-cu-bench` with baselines and guards (prefix 2669 tokens <= 3200; action p95 ~52 ms <= 150 ms), `mix osa.bench --cu` (6/6 tasks), `computer-use-trace.jsonl` telemetry wired into the computer_use server, and the Miosa Desktop runner track (Claude Code / Codex / OpenCode adapters, journal, approvals, resume, worktrees, tmux, `harness_delegate`).

Remaining optional hooks (modules and tests exist; integration points documented in each module):
- `SkyRollingContext` rotation call in the session turn builder (pure API + tests ready).
- `FinishGate.verify/2` call before accepting a completion claim (module + tests ready).
- `FastMotor.no_reply?/1` suppression and zero-thinking params overlay on quick turns.
