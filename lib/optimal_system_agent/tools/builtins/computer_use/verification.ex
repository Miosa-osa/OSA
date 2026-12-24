defmodule OptimalSystemAgent.Tools.Builtins.ComputerUse.Verification do
  @moduledoc """
  Cheap OS-state outcome verification, 128×128 tone drift, and the exact
  frame-digest skip cache, ported from Optimal Sky (`skyFoveatedCapture.ts`,
  `sky/policy/tone.ts`).

  After a mutating action, compare focused app / window title / focused
  control label+role / frame digest before and after. A semantic change
  (app/title/control) confirms the action with confidence 0.95; a frame-digest
  change confirms it with 0.85; both let the caller skip a redundant
  verification screenshot.

  The digest cache is keyed by the 9-tuple (session, grant scope, display id,
  window title, width, height, scale factor, cursor bucket x/y) and never
  authorizes a click from a cached frame (`purpose: :authorize_click`).
  """

  alias OptimalSystemAgent.Tools.Builtins.ComputerUse.Grounding.Coords

  @table :computer_use_digest_cache
  @default_ttl_ms 30_000
  @stats_key :computer_use_digest_cache_stats

  def table, do: @table

  # ── OS outcome verification ─────────────────────────────────────────

  @doc """
  Compare two OS outcome snapshots:
  `%{focused_app, window_title, focused_control_label, focused_control_role, frame_digest}`.

  Returns `%{changed, reasons, skip_vision_verification, confidence}`.
  """
  def verify_outcome(before, after_) when is_map(before) and is_map(after_) do
    reasons =
      []
      |> check_reason(
        "focused_app",
        norm(fetch(before, :focused_app)),
        norm(fetch(after_, :focused_app))
      )
      |> check_reason(
        "window_title",
        norm(fetch(before, :window_title)),
        norm(fetch(after_, :window_title))
      )
      |> check_control(
        norm(fetch(before, :focused_control_label)),
        norm(fetch(after_, :focused_control_label)),
        norm(fetch(before, :focused_control_role)),
        norm(fetch(after_, :focused_control_role))
      )
      |> check_digest(
        norm(fetch(before, :frame_digest)),
        norm(fetch(after_, :frame_digest))
      )
      |> Enum.reverse()

    changed = reasons != []

    has_semantic_change =
      Enum.any?(reasons, &(&1 in ["focused_app", "window_title", "focused_control"]))

    confidence =
      cond do
        not changed -> 0.0
        has_semantic_change -> 0.95
        true -> 0.85
      end

    %{
      changed: changed,
      reasons: reasons,
      skip_vision_verification: changed,
      confidence: confidence
    }
  end

  defp check_reason(acc, reason, before, after_) do
    if (before != "" or after_ != "") and before != after_ do
      [reason | acc]
    else
      acc
    end
  end

  defp check_control(acc, label_before, label_after, role_before, role_after) do
    label_changed = (label_before != "" or label_after != "") and label_before != label_after
    role_changed = (role_before != "" or role_after != "") and role_before != role_after

    if label_changed or role_changed do
      ["focused_control" | acc]
    else
      acc
    end
  end

  defp check_digest(acc, before, after_) do
    if before != "" and after_ != "" and before != after_ do
      ["frame_digest" | acc]
    else
      acc
    end
  end

  defp fetch(map, key), do: Map.get(map, key) || Map.get(map, to_string(key))
  defp norm(nil), do: ""

  defp norm(value) when is_binary(value), do: String.trim(value)
  defp norm(value), do: value |> to_string() |> String.trim()

  # ── Tone drift / frame validity ─────────────────────────────────────

  @doc "Compare two 128×128 BGRA tone maps (see `Grounding.Coords.tone_drift/3`)."
  def tone_drift(prev, next, at \\ nil), do: Coords.tone_drift(prev, next, at)

  @doc """
  True when a frame is still usable despite a changed stamp: the stamp matches,
  or tone drift stays within the Sky tolerances (frame ≤ 0.22, local ≤ 0.3).
  """
  def frame_valid?(prev_stamp, next_stamp, prev_tone, next_tone, opts \\ []) do
    cond do
      is_binary(prev_stamp) and prev_stamp == next_stamp ->
        true

      is_binary(prev_tone) and is_binary(next_tone) ->
        at = Keyword.get(opts, :at)

        %{frame_diff: frame_diff, local_diff: local_diff} =
          Coords.tone_drift(prev_tone, next_tone, at)

        local_diff <= Coords.tone_local_tolerance() or
          (frame_diff <= Coords.tone_frame_tolerance() and
             local_diff <= Coords.tone_local_tolerance())

      true ->
        false
    end
  end

  # ── Frame digest cache ──────────────────────────────────────────────

  def ensure_table do
    case :ets.whereis(@table) do
      :undefined ->
        :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
        :ok

      _ ->
        :ok
    end
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Evaluate a live frame against the digest skip cache.

  Options: `:purpose` (`:observe | :verify | :authorize_click`), `:payload`,
  `:now`, `:ttl_ms`, `:enabled`, `:digest_options`.
  """
  def check_and_update(session_id, key, bytes, opts \\ []) when is_binary(bytes) do
    ensure_table()
    t0 = System.monotonic_time(:millisecond)
    digest = Coords.compute_frame_digest(bytes, Keyword.get(opts, :digest_options, []))
    purpose = Keyword.get(opts, :purpose, :observe)
    enabled = Keyword.get(opts, :enabled, true)
    ttl_ms = Keyword.get(opts, :ttl_ms, @default_ttl_ms)
    now = Keyword.get(opts, :now, System.monotonic_time(:millisecond))
    payload = Keyword.get(opts, :payload)
    static_key = static_context_key(session_id, key)
    full_key = full_cache_key(session_id, key)
    prev = lookup_entry(session_id)

    cond do
      not enabled ->
        invalidated = delete_entry(session_id)
        bump(:misses)
        bump(:invalidations, if(invalidated, do: 1, else: 0))

        %{
          hit: false,
          skip: false,
          digest: digest,
          reason: :disabled,
          invalidated: invalidated,
          elapsed_ms: System.monotonic_time(:millisecond) - t0
        }

      purpose == :authorize_click ->
        cond do
          is_nil(prev) ->
            bump(:misses)

            %{
              hit: false,
              skip: false,
              digest: digest,
              reason: :miss,
              invalidated: false,
              elapsed_ms: System.monotonic_time(:millisecond) - t0
            }

          prev.static_key != static_key ->
            delete_entry(session_id)
            bump(:misses)
            bump(:invalidations)

            %{
              hit: false,
              skip: false,
              digest: digest,
              reason: :context_changed,
              invalidated: true,
              elapsed_ms: System.monotonic_time(:millisecond) - t0
            }

          ttl_ms > 0 and now - prev.updated_at > ttl_ms ->
            delete_entry(session_id)
            bump(:misses)
            bump(:invalidations)

            %{
              hit: false,
              skip: false,
              digest: digest,
              reason: :expired,
              invalidated: true,
              elapsed_ms: System.monotonic_time(:millisecond) - t0
            }

          prev.digest != digest ->
            delete_entry(session_id)
            bump(:misses)
            bump(:invalidations)

            %{
              hit: false,
              skip: false,
              digest: digest,
              reason: :pixels_changed,
              invalidated: true,
              elapsed_ms: System.monotonic_time(:millisecond) - t0
            }

          true ->
            %{
              hit: true,
              skip: false,
              digest: digest,
              reason: :click_requires_fresh_check,
              invalidated: false,
              cached: prev.payload,
              elapsed_ms: System.monotonic_time(:millisecond) - t0
            }
        end

      is_nil(prev) ->
        put_entry(session_id, entry(static_key, full_key, digest, now, payload))
        bump(:misses)

        %{
          hit: false,
          skip: false,
          digest: digest,
          reason: :miss,
          invalidated: false,
          elapsed_ms: System.monotonic_time(:millisecond) - t0
        }

      prev.static_key != static_key ->
        put_entry(session_id, entry(static_key, full_key, digest, now, payload))
        bump(:misses)
        bump(:invalidations)

        %{
          hit: false,
          skip: false,
          digest: digest,
          reason: :context_changed,
          invalidated: true,
          elapsed_ms: System.monotonic_time(:millisecond) - t0
        }

      prev.full_key != full_key ->
        put_entry(session_id, entry(static_key, full_key, digest, now, payload))
        bump(:misses)
        bump(:invalidations)

        %{
          hit: false,
          skip: false,
          digest: digest,
          reason: :cursor_moved,
          invalidated: true,
          elapsed_ms: System.monotonic_time(:millisecond) - t0
        }

      prev.digest != digest ->
        put_entry(session_id, entry(static_key, full_key, digest, now, payload))
        bump(:misses)
        bump(:invalidations)

        %{
          hit: false,
          skip: false,
          digest: digest,
          reason: :pixels_changed,
          invalidated: true,
          elapsed_ms: System.monotonic_time(:millisecond) - t0
        }

      ttl_ms > 0 and now - prev.updated_at > ttl_ms ->
        put_entry(session_id, entry(static_key, full_key, digest, now, payload))
        bump(:misses)
        bump(:invalidations)

        %{
          hit: false,
          skip: false,
          digest: digest,
          reason: :expired,
          invalidated: true,
          elapsed_ms: System.monotonic_time(:millisecond) - t0
        }

      true ->
        updated = %{prev | last_hit_at: now}
        updated = if payload != nil, do: %{updated | payload: payload}, else: updated
        put_entry(session_id, updated)
        bump(:hits)
        bump(:skips)

        %{
          hit: true,
          skip: true,
          digest: digest,
          reason: :hit,
          invalidated: false,
          cached: updated.payload,
          elapsed_ms: System.monotonic_time(:millisecond) - t0
        }
    end
  end

  @doc """
  Strict click-authorization guard: compare a freshly captured live frame with
  the session's active observation context and expected digest. Any mismatch
  invalidates the cache.
  """
  def verify_click_freshness(session_id, key, live_bytes, observed_digest, opts \\ []) do
    ensure_table()
    digest_opts = Keyword.get(opts, :digest_options, [])
    ttl_ms = Keyword.get(opts, :ttl_ms, @default_ttl_ms)
    now = Keyword.get(opts, :now, System.monotonic_time(:millisecond))
    live_digest = Coords.compute_frame_digest(live_bytes, digest_opts)
    prev = lookup_entry(session_id)
    static_key = static_context_key(session_id, key)

    cond do
      is_nil(prev) ->
        %{authorized: false, reason: :miss, live_digest: live_digest}

      prev.static_key != static_key ->
        delete_entry(session_id)
        %{authorized: false, reason: :context_changed, live_digest: live_digest}

      ttl_ms > 0 and now - prev.updated_at > ttl_ms ->
        delete_entry(session_id)
        %{authorized: false, reason: :expired, live_digest: live_digest}

      live_digest != observed_digest or prev.digest != observed_digest ->
        delete_entry(session_id)
        %{authorized: false, reason: :pixels_changed, live_digest: live_digest}

      true ->
        %{authorized: true, reason: :authorized, live_digest: live_digest}
    end
  end

  def invalidate(nil) do
    ensure_table()
    :ets.delete_all_objects(@table)
    :ok
  end

  def invalidate(session_id) do
    ensure_table()
    delete_entry(session_id)
    :ok
  end

  def stats do
    ensure_table()
    base = :persistent_term.get(@stats_key, %{hits: 0, skips: 0, misses: 0, invalidations: 0})

    Map.merge(base, %{
      digest_cache_hits: base.hits,
      digest_cache_skips: base.skips,
      misses: base.misses,
      invalidations: base.invalidations,
      active_sessions: :ets.info(@table, :size)
    })
  end

  def reset_stats do
    :persistent_term.put(@stats_key, %{hits: 0, skips: 0, misses: 0, invalidations: 0})
    :ok
  end

  defp entry(static_key, full_key, digest, now, payload) do
    %{
      static_key: static_key,
      full_key: full_key,
      digest: digest,
      updated_at: now,
      last_hit_at: now,
      payload: payload
    }
  end

  defp lookup_entry(session_id) do
    case :ets.lookup(@table, session_id) do
      [{^session_id, entry}] -> entry
      _ -> nil
    end
  end

  defp put_entry(session_id, entry), do: :ets.insert(@table, {session_id, entry})

  defp delete_entry(session_id) do
    case :ets.lookup(@table, session_id) do
      [_] ->
        :ets.delete(@table, session_id)
        true

      _ ->
        false
    end
  end

  defp static_context_key(session_id, key) do
    {
      session_id,
      fetch(key, :grant_scope) || "",
      to_string(fetch(key, :display_id) || 0),
      to_string(fetch(key, :window_title) || ""),
      fetch(key, :width) || 0,
      fetch(key, :height) || 0,
      safe_scale(fetch(key, :scale_factor))
    }
  end

  defp full_cache_key(session_id, key) do
    {static_context_key(session_id, key), fetch(key, :cursor_bucket_x) || 0,
     fetch(key, :cursor_bucket_y) || 0}
  end

  defp safe_scale(v) when is_number(v) and v > 0, do: v * 1.0
  defp safe_scale(_), do: 1.0

  defp bump(key, amount \\ 1) do
    stats = :persistent_term.get(@stats_key, %{hits: 0, skips: 0, misses: 0, invalidations: 0})
    :persistent_term.put(@stats_key, Map.update(stats, key, amount, &(&1 + amount)))
  end
end
