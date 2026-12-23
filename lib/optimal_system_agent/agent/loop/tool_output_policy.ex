defmodule OptimalSystemAgent.Agent.Loop.ToolOutputPolicy do
  @moduledoc """
  Per-tool-result output cap policy (SP-10).

  The shipped default is the deliberate 16 KB cap (`:compact`): at 50 KB a
  single result is ~12.8k tokens, and a real session sat at 370.5k input
  tokens before reasoning. Raising the cap trades prefix/token cost for fewer
  follow-up round trips on tasks whose tool output is genuinely dense (build
  logs, large test runs).

  Operators can select a profile without touching code:

      config :optimal_system_agent, tool_output_profile: :compact | :balanced | :generous

  or via `OSA_TOOL_OUTPUT_PROFILE` (see `config/runtime.exs`):

      :compact   — 16 KB (16_384 bytes)  default
      :balanced  — 24 KB (24_576 bytes)
      :generous  — 32 KB (32_768 bytes)

  An explicit `:max_tool_output_bytes` (e.g. `OSA_TOOL_OUTPUT_MAX_CHARS`) still
  wins when no profile is configured; the two knobs never fight because the
  profile is only consulted when explicitly set.
  """

  @profiles %{
    compact: 16_384,
    balanced: 24_576,
    generous: 32_768
  }

  @default_profile :compact

  @doc "The profile → byte-cap table."
  @spec profiles() :: %{atom() => pos_integer()}
  def profiles, do: @profiles

  @doc "The explicitly configured profile, or `nil` when none is set."
  @spec configured_profile() :: atom() | nil
  def configured_profile do
    case Application.get_env(:optimal_system_agent, :tool_output_profile) do
      p when is_atom(p) ->
        if Map.has_key?(@profiles, p), do: p, else: nil

      p when is_binary(p) ->
        case p |> String.trim() |> String.downcase() do
          "compact" -> :compact
          "balanced" -> :balanced
          "generous" -> :generous
          _ -> nil
        end

      _ ->
        nil
    end
  end

  @doc "The byte cap for a profile (defaults to `:compact`)."
  @spec cap_for(atom() | String.t() | nil) :: pos_integer()
  def cap_for(profile) when is_binary(profile) do
    case profile |> String.trim() |> String.downcase() do
      "compact" -> @profiles[:compact]
      "balanced" -> @profiles[:balanced]
      "generous" -> @profiles[:generous]
      _ -> @profiles[@default_profile]
    end
  end

  def cap_for(profile) when is_atom(profile),
    do: Map.get(@profiles, profile, @profiles[@default_profile])

  def cap_for(_), do: @profiles[@default_profile]

  @doc """
  The effective per-result byte cap: explicit profile first, then
  `:max_tool_output_bytes`, then the `:compact` default.
  """
  @spec byte_cap() :: pos_integer()
  def byte_cap do
    case configured_profile() do
      nil ->
        case Application.get_env(:optimal_system_agent, :max_tool_output_bytes) do
          n when is_integer(n) and n > 0 -> n
          _ -> @profiles[@default_profile]
        end

      profile ->
        cap_for(profile)
    end
  end
end
