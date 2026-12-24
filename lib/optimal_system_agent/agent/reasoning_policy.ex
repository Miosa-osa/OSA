defmodule OptimalSystemAgent.Agent.ReasoningPolicy do
  @moduledoc """
  Fast-motor reasoning-effort policy — a port of Optimal Sky's
  `skyReasoningPolicy.ts`.

  Quick computer-use / voice turns should not pay for chain-of-thought. Effort
  is clamped to the minimal/low end unless the prompt actually asks for deep
  work (`think deeply`, `refactor`, `architecture`, `root cause analysis`, …).
  A prompt containing an injected `<sky_recent_context>` rolling summary is
  checked WITHOUT that summary so old context cannot trip the deep heuristic.
  """

  @fast_efforts ["none", "minimal", "low"]

  # Verbatim from Sky's DEEP_REASONING_PATTERNS.
  @deep_reasoning_patterns [
    ~r/think (deeply|hard|carefully|through|step by step)|deep (dive|analysis|think(ing)?|planning|refactor(ing)?|architecture|debug(ging)?)/i,
    ~r/architect(ure|ural)?|system design|implementation plan|migration plan|technical spec|design doc|rfc/i,
    ~r/refactor|re-architect|implement (a|an|the) (new|full|complete)? (feature|module|service|system|engine|api|backend|frontend|compiler|parser)|scaffold (a|an|the)? (new )?(app|project|service|repo)|build (a|an|the) (full|complete|new) (app|service|api|backend|frontend|system|compiler|engine)/i,
    ~r/write (a|an|the)? (comprehensive|full|complete) (test suite|spec|algorithm|proof)|debug (this|the) (race condition|deadlock|memory leak|crash|root cause)|root cause analysis/i
  ]

  @recent_context_re ~r/<sky_recent_context>(?:(?!<sky_recent_context>)[\s\S])*?<\/sky_recent_context>/

  @doc "Effort levels that count as quick / non-thinking."
  def fast_efforts, do: @fast_efforts

  @doc "Remove injected rolling-context wrappers before intent checks."
  @spec strip_recent_context(String.t()) :: String.t()
  def strip_recent_context(prompt) when is_binary(prompt) do
    strip_recent_context_loop(prompt, 0)
  end

  def strip_recent_context(_), do: ""

  defp strip_recent_context_loop(text, depth) when depth >= 4, do: text

  defp strip_recent_context_loop(text, depth) do
    next = Regex.replace(@recent_context_re, text, "", global: true)
    if next == text, do: text, else: strip_recent_context_loop(next, depth + 1)
  end

  @doc "True when the prompt asks for deep reasoning/planning work."
  @spec deep_prompt?(String.t() | nil) :: boolean()
  def deep_prompt?(prompt) when is_binary(prompt) do
    cleaned = strip_recent_context(prompt)

    String.trim(cleaned) != "" and
      Enum.any?(@deep_reasoning_patterns, &Regex.match?(&1, cleaned))
  end

  def deep_prompt?(_), do: false

  @doc """
  Clamp a requested effort for a quick turn unless `deep?` is true.

  Quick turns:
    * `"none"` / `"minimal"` are preserved (never raise a user's floor).
    * everything else is clamped to `"low"` (Sky's quick-turn default).

  Deep turns keep the user's requested depth, normalized to the canonical
  string vocabulary `none | minimal | low | medium | high | xhigh | max`.
  """
  @spec clamp_effort(term(), boolean()) :: String.t()
  def clamp_effort(effort, deep? \\ false)

  def clamp_effort(effort, true), do: normalize_effort(effort, :deep)
  def clamp_effort(effort, false), do: normalize_effort(effort, :quick)

  @doc """
  Turn settings for a prompt: deep flag plus the clamped `reasoning_effort`.

  Options: `:effort` (defaults to `Agent.Effort.current/0`).
  """
  @spec turn_settings(String.t() | nil, keyword()) :: %{
          deep?: boolean(),
          reasoning_effort: String.t(),
          requested_effort: String.t()
        }
  def turn_settings(prompt, opts \\ []) do
    effort = Keyword.get(opts, :effort) || current_effort()
    deep? = deep_prompt?(prompt)

    %{
      deep?: deep?,
      reasoning_effort: clamp_effort(effort, deep?),
      requested_effort: normalize_effort(effort, :deep)
    }
  end

  @doc "Canonical string form of an effort value."
  @spec normalize_effort(term(), :quick | :deep) :: String.t()
  def normalize_effort(effort, mode \\ :deep)

  def normalize_effort(effort, :quick) do
    case to_effort_string(effort) do
      "none" -> "none"
      "minimal" -> "minimal"
      _ -> "low"
    end
  end

  def normalize_effort(effort, :deep) do
    case to_effort_string(effort) do
      "off" -> "low"
      "fast" -> "low"
      "low" -> "low"
      "minimal" -> "minimal"
      "none" -> "none"
      "medium" -> "medium"
      "high" -> "high"
      "xhigh" -> "xhigh"
      "max" -> "max"
      "ultra" -> "max"
      _ -> "medium"
    end
  end

  defp to_effort_string(effort) when is_atom(effort),
    do: effort |> Atom.to_string() |> String.downcase()

  defp to_effort_string(effort) when is_binary(effort),
    do: effort |> String.trim() |> String.downcase()

  defp to_effort_string(_), do: ""

  defp current_effort do
    OptimalSystemAgent.Agent.Effort.current()
  rescue
    _ -> "medium"
  catch
    _, _ -> "medium"
  end
end
