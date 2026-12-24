defmodule OptimalSystemAgent.Agent.FinishGate do
  @moduledoc """
  Cheap deterministic checks run before a task claims completion.

  A completion claim ("done", `computer_finished`, final answer) is only
  `verified` when every applicable check passes:

    1. **Checklist** — every session checklist item is done. Pending /
       in-progress items, failed items, and items blocked by an unfinished
       dependency are reasons to stay unverified.
    2. **Evidence** — at least one successful tool result exists for the
       session (from the `VerificationEvidence` ledger, or an injected list of
       tool results). If the session has a checklist, evidence is mandatory.
    3. **Screenshot re-check** (optional) — when requested via
       `:screenshot_check` (callback), `:screenshot_path` (non-empty file), or
       `:require_screenshot` (a successful screenshot result must exist), the
       screenshot check must pass.

  Returns `{:verified, report}` or `{:unverified, reasons, report}`. All
  checks are pure lookups / callbacks — no model calls, no network.
  """

  alias OptimalSystemAgent.Agent.Loop.VerificationEvidence

  @type check :: %{
          name: :checklist | :evidence | :screenshot,
          status: :pass | :fail | :skip,
          detail: String.t(),
          reasons: [String.t()]
        }

  @type report :: %{
          session_id: term(),
          verified: boolean(),
          checks: [check()],
          reasons: [String.t()]
        }

  @doc """
  Verify that a session may claim completion.

  Options:
    * `:tasks` — explicit checklist list (overrides the session's task store)
    * `:evidence` / `:tool_results` — explicit evidence list (overrides the ledger)
    * `:screenshot_check` — `fun/0` or `fun/1` returning `:ok | {:ok, _} | true`
      (pass), `{:error, reason} | {:unverified, reason} | false` (fail), or
      `{:skip, reason}`
    * `:screenshot_path` — path to a screenshot file that must exist and be non-empty
    * `:require_screenshot` — when true, require a successful screenshot in evidence
    * `:require_evidence` — when false, an empty evidence list is a skip (default true)
  """
  @spec verify(term(), keyword()) ::
          {:verified, report()} | {:unverified, [String.t()], report()}
  def verify(session_id, opts \\ []) do
    tasks = tasks_for(session_id, opts)
    checklist = check_checklist(tasks)
    has_checklist = checklist.status != :skip
    evidence = check_evidence(session_id, Keyword.put(opts, :has_checklist, has_checklist))

    partial = %{session_id: session_id, checks: [checklist, evidence]}
    screenshot = check_screenshot(session_id, opts, partial)

    checks = [checklist, evidence, screenshot]

    reasons =
      Enum.flat_map(checks, fn check ->
        if check.status == :fail do
          case check.reasons do
            [] -> [check.detail]
            list -> list
          end
        else
          []
        end
      end)

    report = %{
      session_id: session_id,
      verified: reasons == [],
      checks: checks,
      reasons: reasons
    }

    if reasons == [], do: {:verified, report}, else: {:unverified, reasons, report}
  end

  @doc "Boolean convenience wrapper around `verify/2`."
  @spec verified?(term(), keyword()) :: boolean()
  def verified?(session_id, opts \\ []) do
    match?({:verified, _}, verify(session_id, opts))
  end

  @doc "Human-readable rendering of a report."
  @spec format_report(report()) :: String.t()
  def format_report(%{checks: checks, verified: verified}) do
    header = if verified, do: "VERIFIED", else: "UNVERIFIED"

    lines =
      Enum.map(checks, fn check ->
        icon =
          case check.status do
            :pass -> "PASS"
            :fail -> "FAIL"
            :skip -> "SKIP"
          end

        "  [#{icon}] #{check.name}: #{check.detail}"
      end)

    Enum.join([header | lines], "\n")
  end

  # ── Checklist ────────────────────────────────────────────────────────

  defp check_checklist([]) do
    %{name: :checklist, status: :skip, detail: "no checklist for this session", reasons: []}
  end

  defp check_checklist(tasks) when is_list(tasks) do
    normalized = Enum.map(tasks, &normalize_task/1)
    done_ids = MapSet.new(for t <- normalized, t.status == :done, do: t.id)

    reasons =
      Enum.flat_map(normalized, fn task ->
        cond do
          task.status == :done ->
            []

          task.status == :failed ->
            suffix = if present?(task.reason), do: ": #{task.reason}", else: ""

            [
              "checklist item #{task.id} (#{task.title}) failed#{suffix}"
            ]

          task.status == :blocked ->
            ["checklist item #{task.id} (#{task.title}) is blocked"]

          task.blocked_by != [] and
              Enum.any?(task.blocked_by, &(not MapSet.member?(done_ids, &1))) ->
            unfinished = Enum.reject(task.blocked_by, &MapSet.member?(done_ids, &1))

            [
              "checklist item #{task.id} (#{task.title}) is blocked by unfinished item(s): " <>
                Enum.join(unfinished, ", ")
            ]

          true ->
            [
              "checklist item #{task.id} (#{task.title}) is not complete " <>
                "(status: #{task.raw_status})"
            ]
        end
      end)

    if reasons == [] do
      %{
        name: :checklist,
        status: :pass,
        detail: "#{length(normalized)} item(s) complete",
        reasons: []
      }
    else
      %{
        name: :checklist,
        status: :fail,
        detail: Enum.join(reasons, "; "),
        reasons: reasons
      }
    end
  end

  defp normalize_task(task) when is_map(task) do
    raw_status = field(task, :status)

    id =
      task
      |> field(:id)
      |> fallback(field(task, :title))
      |> to_string()

    title =
      task
      |> field(:title)
      |> fallback(id)
      |> to_string()

    blocked_by =
      task
      |> field(:blocked_by)
      |> List.wrap()
      |> Enum.map(&to_string/1)

    %{
      id: id,
      title: title,
      raw_status: raw_status,
      status: normalize_status(raw_status),
      blocked_by: blocked_by,
      reason: field(task, :reason)
    }
  end

  defp normalize_task(_),
    do: %{id: "?", title: "?", raw_status: nil, status: :open, blocked_by: [], reason: nil}

  defp normalize_status(status)
       when status in [:completed, :complete, :done, "completed", "complete", "done"],
       do: :done

  defp normalize_status(status) when status in [:failed, :error, "failed", "error"], do: :failed
  defp normalize_status(status) when status in [:blocked, "blocked"], do: :blocked
  defp normalize_status(_), do: :open

  # ── Evidence ─────────────────────────────────────────────────────────

  defp check_evidence(session_id, opts) do
    entries = evidence_entries(session_id, opts)
    has_checklist = Keyword.get(opts, :has_checklist, false)
    require? = Keyword.get(opts, :require_evidence, true) != false

    cond do
      entries == [] and not require? ->
        %{name: :evidence, status: :skip, detail: "evidence check disabled", reasons: []}

      entries == [] and not has_checklist ->
        %{name: :evidence, status: :skip, detail: "no tool results recorded", reasons: []}

      entries == [] ->
        reason = "no tool results recorded for a task with a checklist"

        %{
          name: :evidence,
          status: :fail,
          detail: reason,
          reasons: [reason]
        }

      true ->
        successes = Enum.count(entries, &entry_success?/1)
        failures = length(entries) - successes

        if successes > 0 do
          suffix = if failures > 0, do: " (#{failures} failed)", else: ""

          %{
            name: :evidence,
            status: :pass,
            detail: "#{successes} successful tool result(s)#{suffix}",
            reasons: []
          }
        else
          reason = "no successful tool result in the session (#{failures} failed)"

          %{name: :evidence, status: :fail, detail: reason, reasons: [reason]}
        end
    end
  end

  defp evidence_entries(session_id, opts) do
    cond do
      is_list(Keyword.get(opts, :evidence)) ->
        Keyword.get(opts, :evidence)

      is_list(Keyword.get(opts, :tool_results)) ->
        Keyword.get(opts, :tool_results)

      is_binary(session_id) ->
        VerificationEvidence.entries(session_id)
        |> List.wrap()

      true ->
        []
    end
  rescue
    _ -> []
  end

  defp entry_success?(%{success: true}), do: true
  defp entry_success?(%{"success" => true}), do: true
  defp entry_success?(%{success: false}), do: false
  defp entry_success?(%{"success" => false}), do: false

  defp entry_success?(%{error: error}) when not is_nil(error), do: false
  defp entry_success?(%{"error" => error}) when not is_nil(error), do: false

  defp entry_success?(%{result: result}), do: result_success?(result)
  defp entry_success?(%{"result" => result}), do: result_success?(result)

  defp entry_success?(text) when is_binary(text), do: result_success?(text)
  defp entry_success?(_), do: false

  defp result_success?(text) when is_binary(text) do
    trimmed = String.trim(text)

    trimmed != "" and not String.starts_with?(trimmed, "Error:") and
      not String.starts_with?(trimmed, "Blocked:")
  end

  defp result_success?(_), do: false

  # ── Screenshot re-check ──────────────────────────────────────────────

  defp check_screenshot(session_id, opts, partial) do
    callback = Keyword.get(opts, :screenshot_check)
    path = Keyword.get(opts, :screenshot_path)

    cond do
      is_function(callback, 0) or is_function(callback, 1) ->
        run_screenshot_callback(callback, partial)

      is_binary(path) and path != "" ->
        check_screenshot_path(path)

      Keyword.get(opts, :require_screenshot, false) == true ->
        require_screenshot_in_evidence(session_id, opts)

      true ->
        %{
          name: :screenshot,
          status: :skip,
          detail: "screenshot re-check not requested",
          reasons: []
        }
    end
  end

  defp run_screenshot_callback(callback, partial) do
    result =
      try do
        if is_function(callback, 1), do: callback.(partial), else: callback.()
      rescue
        e -> {:error, "screenshot check raised: #{Exception.message(e)}"}
      catch
        kind, reason -> {:error, "screenshot check caught #{kind}: #{inspect(reason)}"}
      end

    case result do
      :ok ->
        screenshot_pass("screenshot check passed")

      {:ok, _} ->
        screenshot_pass("screenshot check passed")

      true ->
        screenshot_pass("screenshot check passed")

      {:skip, reason} ->
        %{name: :screenshot, status: :skip, detail: to_string(reason), reasons: []}

      {:error, reason} ->
        screenshot_fail("screenshot re-check failed: #{to_string(reason)}")

      {:unverified, reason} ->
        screenshot_fail("screenshot re-check failed: #{to_string(reason)}")

      {:fail, reason} ->
        screenshot_fail("screenshot re-check failed: #{to_string(reason)}")

      false ->
        screenshot_fail("screenshot re-check failed")

      other ->
        screenshot_fail("unexpected screenshot check result: #{inspect(other)}")
    end
  end

  defp check_screenshot_path(path) do
    case File.stat(path) do
      {:ok, %{size: size}} when is_integer(size) and size > 0 ->
        screenshot_pass("screenshot file exists (#{size} bytes)")

      {:ok, _} ->
        screenshot_fail("screenshot file is empty: #{path}")

      {:error, reason} ->
        screenshot_fail("screenshot file not readable: #{path} (#{inspect(reason)})")
    end
  end

  defp require_screenshot_in_evidence(session_id, opts) do
    entries = evidence_entries(session_id, opts)

    if Enum.any?(entries, &screenshot_entry?/1) do
      screenshot_pass("screenshot result present in evidence")
    else
      screenshot_fail("no successful screenshot result found in evidence")
    end
  end

  defp screenshot_entry?(%{} = entry) do
    tool = to_string(field(entry, :tool) || field(entry, :name) || "")
    args = field(entry, :args) || %{}
    success = entry_success?(entry)

    success and
      (tool == "screenshot" or
         (tool == "computer_use" and is_map(args) and action_of(args) == "screenshot") or
         (is_binary(field(entry, :result)) and String.contains?(field(entry, :result), "[image:")))
  end

  defp screenshot_entry?(_), do: false

  defp action_of(args), do: to_string(args["action"] || args[:action] || "")

  defp screenshot_pass(detail),
    do: %{name: :screenshot, status: :pass, detail: detail, reasons: []}

  defp screenshot_fail(reason),
    do: %{name: :screenshot, status: :fail, detail: reason, reasons: [reason]}

  # ── Task source ──────────────────────────────────────────────────────

  defp tasks_for(session_id, opts) do
    case Keyword.fetch(opts, :tasks) do
      {:ok, tasks} when is_list(tasks) -> tasks
      {:ok, _} -> []
      :error -> load_session_tasks(session_id)
    end
  end

  defp load_session_tasks(session_id) when is_binary(session_id) do
    case OptimalSystemAgent.Agent.Tasks.get_tasks(session_id) do
      tasks when is_list(tasks) -> tasks
      _ -> []
    end
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end

  defp load_session_tasks(_), do: []

  # ── Helpers ──────────────────────────────────────────────────────────

  defp field(map, key) when is_map(map) do
    Map.get(map, key) || Map.get(map, to_string(key))
  end

  defp field(_, _), do: nil

  defp fallback(nil, other), do: other
  defp fallback("", other), do: other
  defp fallback(value, _other), do: value

  defp present?(v) when is_binary(v), do: String.trim(v) != ""
  defp present?(_), do: false
end
