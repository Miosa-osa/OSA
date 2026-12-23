defmodule OptimalSystemAgent.Agent.Loop.PrefixBudget do
  @moduledoc """
  Static prefix token budget — a CI-able guard on what every turn pays before
  any work happens (SP-1 / docs/BENCHMARKS.md "Prefix cost as of 1.0.101").

  The documented 1.0.101 baseline measured on a clean machine:

      tool schemas        7,259
      static base         6,340
      world state         2,865
      volatile tail       1,215
      total             ≈17.7k

  That baseline predates the current prompt/tool surface (the tree has grown
  since 1.0.101), so the ENFORCED ceilings below carry headroom over today's
  measured values while still catching regressions. Override any ceiling with
  `config :optimal_system_agent, prefix_token_budgets: %{...}`.

  `measure/1` builds a minimal request through the real `Context.build/1` and
  `ToolFilter.filter/2` paths, so a change to the system prompt, world state
  or a tool schema that inflates the cached prefix shows up as a test failure.
  """

  alias OptimalSystemAgent.Agent.Context
  alias OptimalSystemAgent.Agent.Loop.ToolFilter
  alias OptimalSystemAgent.Soul
  alias OptimalSystemAgent.Tools.Registry
  alias OptimalSystemAgent.Utils.Tokens

  @documented_baseline %{
    tool_schemas: 7_259,
    static_base: 6_340,
    world_state: 2_865,
    volatile_tail: 1_215,
    total: 17_679
  }

  @budgets %{
    tool_schemas: 14_000,
    static_base_full: 40_000,
    static_base_lite: 30_000,
    static_base_native: 28_000,
    world_state: 6_000,
    volatile_tail: 3_000,
    total_prefix: 48_000
  }

  @doc "The numbers recorded in docs/BENCHMARKS.md (v1.0.101 baseline)."
  @spec documented_baseline() :: map()
  def documented_baseline, do: @documented_baseline

  @doc "Enforced per-component token ceilings (config-overridable)."
  @spec budgets() :: map()
  def budgets do
    case Application.get_env(:optimal_system_agent, :prefix_token_budgets) do
      map when is_map(map) and map_size(map) > 0 -> Map.merge(@budgets, map)
      _ -> @budgets
    end
  end

  @doc "Minimal state used to assemble a representative first request."
  @spec default_state() :: map()
  def default_state do
    %{
      session_id: "prefix-budget-probe",
      channel: :cli,
      messages: [%{role: "user", content: "hi"}],
      plan_mode: false,
      working_dir: "/tmp",
      provider: :anthropic,
      model: "claude-sonnet-4-6"
    }
  end

  @doc "Measure the static prefix components for `state`."
  @spec measure(map()) :: map()
  def measure(state \\ default_state()) do
    static = %{
      full: Tokens.estimate(Soul.static_base(:full)),
      lite: Tokens.estimate(Soul.static_base(:lite)),
      native: Tokens.estimate(Soul.static_base(:native_tools))
    }

    texts =
      case Context.build(state) do
        %{messages: [%{content: content} | _]} when is_list(content) ->
          Enum.map(content, fn block ->
            if is_map(block), do: block[:text] || block["text"] || "", else: to_string(block)
          end)

        %{messages: [%{content: content} | _]} when is_binary(content) ->
          [content]

        _ ->
          []
      end

    world_state = if length(texts) >= 2, do: Tokens.estimate(Enum.at(texts, 1)), else: 0
    volatile_tail = if length(texts) >= 3, do: Tokens.estimate(List.last(texts)), else: 0
    system_total = Tokens.estimate(Enum.join(texts, "\n\n"))

    tools = Registry.list_active()
    filtered = ToolFilter.filter(tools, state)

    tool_json =
      Jason.encode!(%{
        "tools" =>
          Enum.map(filtered, fn t ->
            %{
              "name" => tool_name(t),
              "description" => tool_field(t, :description, ""),
              "input_schema" => tool_field(t, :parameters, %{})
            }
          end)
      })

    tool_tokens = Tokens.estimate(tool_json)

    %{
      static_base_full: static.full,
      static_base_lite: static.lite,
      static_base_native: static.native,
      world_state: world_state,
      volatile_tail: volatile_tail,
      system_total: system_total,
      tool_schemas: tool_tokens,
      tool_count: length(filtered),
      total_prefix: system_total + tool_tokens
    }
  end

  @doc "List of `{component, actual, budget}` entries that exceed their ceiling."
  @spec violations(map(), map()) :: [{atom(), non_neg_integer(), non_neg_integer()}]
  def violations(measurement \\ measure(), budgets \\ budgets()) do
    for {key, max} <- budgets,
        actual = Map.get(measurement, key, 0),
        actual > max,
        do: {key, actual, max}
  end

  @doc "True when every measured component is within its budget."
  @spec within_budget?(map(), map()) :: boolean()
  def within_budget?(measurement \\ measure(), budgets \\ budgets()) do
    violations(measurement, budgets) == []
  end

  defp tool_name(t) when is_map(t), do: Map.get(t, :name) || Map.get(t, "name")
  defp tool_name(t), do: t.name()

  defp tool_field(t, key, default) when is_map(t), do: Map.get(t, key) || default
  defp tool_field(t, key, default), do: apply(t, key, []) || default
end
