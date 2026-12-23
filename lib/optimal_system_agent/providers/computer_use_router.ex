defmodule OptimalSystemAgent.Providers.ComputerUseRouter do
  @moduledoc """
  Planner-vs-grounder model routing for computer-use turns.

  Extends `OptimalSystemAgent.Providers.StepRouter` (kept untouched) for
  computer-use sessions:

    * **Planner steps stay on the strong model** — the first call of a turn
      (`iteration == 0`), any turn whose prompt asks for deep work
      (`Agent.ReasoningPolicy.deep_prompt?/1`), any continuation carrying a
      signed thinking block, and any step after a risky or planning tool
      (`shell_execute`, `act`, `delegate`, …).
    * **Grounder / simple action steps go to the fast model** — after a
      mechanical read-only tool or after a simple `computer_use` action
      (grounding: `screenshot`, `get_tree`, `find`, `wait_for`, `settle`,
      `snapshot`, `list_*`, `cursor`; simple action: `click`, `type`, `key`,
      `scroll`, `drag`, `move_mouse`, `focus_window`, `set_value`,
      `close_window`, …).

  Decisions use the same shape as `StepRouter.decide/1` (`:route`, `:provider`,
  `:model`, `:reason`, `:explain`) plus `:role` (`:planner | :grounder`).
  `apply/2` mirrors `StepRouter.apply/2`.

  Fast-model resolution: explicit `opts[:fast_model]` / `state[:computer_use_fast_model]`
  wins, then `StepRouter.fast_model_for/2`, then the computer-use defaults
  (`gpt-4.1-mini`, `gemini-2.5-flash`, `deepseek-chat`, `claude-haiku-4-5`, …).

  ## Integration point (not wired into `react_loop.ex`)

  Replace the `StepRouter.decide(state)` / `StepRouter.apply(state, routing)`
  pair in `Agent.Loop.ReactLoop.do_iteration/1` with:

      routing = OptimalSystemAgent.Providers.ComputerUseRouter.decide(state)
      {state, restore_route} = OptimalSystemAgent.Providers.ComputerUseRouter.apply(state, routing)

  For non-computer-use states `decide/2` delegates to `StepRouter.decide/1`
  unchanged, so the swap is behavior-preserving outside computer use.
  """

  alias OptimalSystemAgent.Agent.ComputerUseProfile
  alias OptimalSystemAgent.Agent.ReasoningPolicy
  alias OptimalSystemAgent.Providers.ModelLimits
  alias OptimalSystemAgent.Providers.StepRouter

  @type role :: :planner | :grounder

  @cu_fast_models %{
    openai: "gpt-4.1-mini",
    anthropic: "claude-haiku-4-5",
    gemini: "gemini-2.5-flash",
    deepseek: "deepseek-chat",
    openrouter: "google/gemini-2.5-flash",
    xai: "grok-4.20-non-reasoning",
    ollama_cloud: "glm-5.3-flash:cloud"
  }

  # `computer_use` actions that are perception or simple mechanical input.
  @simple_cu_actions ~w(
    screenshot get_tree find wait_for settle wait cursor snapshot
    list_windows list_tabs list_apps list_surfaces list_controls
    clipboard_get click double_click triple_click right_click middle_click
    left_click type key scroll move_mouse drag left_click_drag
    left_mouse_down left_mouse_up hold_key focus_window set_value
    close_window scroll_to resize_window move_window clipboard_set
    clipboard_clear
  )

  # Actions that represent planning / multi-step work and stay on the strong model.
  @planning_cu_actions ~w(act)

  @doc "Fast model defaults per provider for computer-use grounding steps."
  def fast_models, do: @cu_fast_models

  @doc "True when `state` describes a computer-use turn/session."
  @spec computer_use_state?(map()) :: boolean()
  def computer_use_state?(state) when is_map(state) do
    ComputerUseProfile.active?(state) or
      Map.get(state, :computer_use) == true or
      Map.get(state, :computer_use_routing) == true or
      previous_tool_names(state) == ["computer_use"]
  end

  def computer_use_state?(_), do: false

  @doc "True for computer_use actions that are safe to follow with a fast step."
  @spec simple_cu_action?(term()) :: boolean()
  def simple_cu_action?(action) when is_atom(action),
    do: simple_cu_action?(Atom.to_string(action))

  def simple_cu_action?(action) when is_binary(action),
    do: String.downcase(String.trim(action)) in @simple_cu_actions

  def simple_cu_action?(_), do: false

  @doc "True for computer_use actions that plan/batch and stay on the strong model."
  @spec planning_cu_action?(term()) :: boolean()
  def planning_cu_action?(action) when is_atom(action),
    do: planning_cu_action?(Atom.to_string(action))

  def planning_cu_action?(action) when is_binary(action),
    do: String.downcase(String.trim(action)) in @planning_cu_actions

  def planning_cu_action?(_), do: false

  @doc """
  Decide the next step's route.

  Options:
    * `:enabled` — force on/off (default: on for computer-use states unless
      `config :optimal_system_agent, :computer_use_routing_enabled, false`;
      otherwise `StepRouter.enabled?/1`)
    * `:fast_model` — explicit fast model override
  """
  @spec decide(map(), keyword()) :: map()
  def decide(state, opts \\ [])

  def decide(state, opts) when is_map(state) do
    provider = Map.get(state, :provider)
    model = Map.get(state, :model)

    cond do
      not enabled?(state, opts) ->
        keep(provider, model, :disabled, "computer-use routing is disabled")

      not computer_use_state?(state) ->
        StepRouter.decide(state)
        |> Map.put(:role, :planner)

      true ->
        decide_cu(state, provider, model, opts)
    end
  end

  def decide(_state, _opts), do: keep(nil, nil, :invalid_state, "state was not a map")

  defp decide_cu(state, provider, model, opts) do
    fast_model = fast_model_for(provider, state, opts)
    tools = previous_tool_names(state)

    cond do
      (Map.get(state, :iteration) || 0) <= 0 ->
        keep(provider, model, :turn_start, "first call of the turn plans the work")

      ReasoningPolicy.deep_prompt?(latest_user_text(state)) ->
        keep(provider, model, :deep_prompt, "prompt asks for deep reasoning/planning")

      carries_thinking_continuation?(state) ->
        keep(
          provider,
          model,
          :thinking_continuity,
          "pending signed thinking block must be replayed to the same model"
        )

      fast_model == nil ->
        keep(
          provider,
          model,
          :no_fast_pairing,
          "no fast model configured for #{inspect(provider)}"
        )

      StepRouter.unavailable?(provider, fast_model) ->
        keep(
          provider,
          model,
          :fast_model_unavailable,
          "#{fast_model} was marked unavailable for #{provider} this run"
        )

      not tool_capable?(provider, fast_model, state) ->
        keep(
          provider,
          model,
          :fast_model_lacks_tools,
          "#{fast_model} cannot make tool calls and this turn needs tools"
        )

      tools == [] ->
        keep(provider, model, :no_prior_tools, "no prior tool call to classify")

      cu_step_kind(tools, state, opts) == :planning ->
        keep(
          provider,
          model,
          :planning_or_risky_step,
          "previous step used a planning/risky tool (#{inspect(tools)})"
        )

      cu_step_kind(tools, state, opts) == :cu_grounding ->
        route_fast(
          provider,
          fast_model,
          :cu_grounding_action,
          "previous step was a computer_use grounding/action step (#{inspect(tools)})"
        )

      cu_step_kind(tools, state, opts) == :mechanical ->
        route_fast(
          provider,
          fast_model,
          :mechanical_tool_mix,
          "previous step's tool mix (#{inspect(tools)}) was mechanical"
        )

      true ->
        keep(
          provider,
          model,
          :ambiguous_tool_mix,
          "previous step used an unclassified tool (#{inspect(tools)})"
        )
    end
  end

  @doc "Apply a decision to `state` for one LLM call, returning `{call_state, restore}`."
  @spec apply(map(), map()) :: {map(), (map() -> map())}
  def apply(state, %{route: :fast, provider: provider, model: model}) when is_map(state) do
    original_provider = Map.get(state, :provider)
    original_model = Map.get(state, :model)
    call_state = %{state | provider: provider, model: model}
    {call_state, fn s -> %{s | provider: original_provider, model: original_model} end}
  end

  def apply(state, _decision), do: {state, & &1}

  @doc "Effort preset for a routing decision (computer_use_quick / computer_use_planner)."
  @spec effort_preset(map()) :: atom()
  def effort_preset(%{route: :fast}), do: :computer_use_quick
  def effort_preset(_), do: :computer_use_planner

  @doc "True when routing is enabled for this state."
  @spec enabled?(map(), keyword()) :: boolean()
  def enabled?(state, opts \\ []) do
    case Keyword.fetch(opts, :enabled) do
      {:ok, value} ->
        value == true

      :error ->
        if computer_use_state?(state) do
          Application.get_env(:optimal_system_agent, :computer_use_routing_enabled, true) == true
        else
          StepRouter.enabled?(state)
        end
    end
  end

  @doc "Fast model for a provider in computer-use routing, or nil."
  @spec fast_model_for(atom() | nil, map(), keyword()) :: String.t() | nil
  def fast_model_for(provider, state \\ %{}, opts \\ []) do
    Keyword.get(opts, :fast_model) ||
      Map.get(state, :computer_use_fast_model) ||
      Map.get(@cu_fast_models, provider) ||
      safe_step_router_fast_model(provider, state)
  end

  defp safe_step_router_fast_model(provider, state) when is_atom(provider) and provider != nil do
    StepRouter.fast_model_for(provider, state)
  rescue
    _ -> nil
  end

  defp safe_step_router_fast_model(_, _), do: nil

  # Classify the previous step's tools into :grounding (fast-safe),
  # :planning (strong) or :other.
  defp cu_step_kind(tools, state, opts) do
    cond do
      Enum.any?(tools, &StepRouter.risky?/1) and not Enum.all?(tools, &(&1 == "computer_use")) ->
        :planning

      Enum.all?(tools, &(&1 == "computer_use")) ->
        action =
          Keyword.get(opts, :previous_action) ||
            previous_cu_action(state) ||
            Process.get(:osa_cu_previous_action)

        case action do
          nil ->
            :planning

          action ->
            cond do
              planning_cu_action?(action) -> :planning
              simple_cu_action?(action) -> :cu_grounding
              true -> :planning
            end
        end

      Enum.all?(tools, &StepRouter.mechanical?/1) ->
        :mechanical

      true ->
        :other
    end
  end

  defp previous_cu_action(state) do
    (Map.get(state, :messages) || [])
    |> Enum.reverse()
    |> Enum.find_value(fn
      %{role: "assistant", tool_calls: tcs} when is_list(tcs) and tcs != [] ->
        Enum.find_value(tcs, fn tc ->
          name = Map.get(tc, :name) || Map.get(tc, "name")

          if name == "computer_use" do
            args = Map.get(tc, :arguments) || Map.get(tc, "arguments") || %{}

            if is_map(args) do
              Map.get(args, :action) || Map.get(args, "action")
            end
          end
        end)

      _ ->
        nil
    end)
  end

  @doc """
  Record the previous step's computer_use action for the next `decide/2` call.
  Call this from the loop after a tool result (optional; tests can call it or
  use `decide/2` with `:previous_action` option).
  """
  @spec record_previous_action(String.t() | atom() | nil) :: :ok
  def record_previous_action(action) do
    Process.put(:osa_cu_previous_action, action && to_string(action))
    :ok
  end

  @doc "Clear recorded previous-step computer-use action."
  @spec clear_previous_action() :: :ok
  def clear_previous_action do
    Process.delete(:osa_cu_previous_action)
    :ok
  end

  # ── Helpers ──────────────────────────────────────────────────────────────

  defp previous_tool_names(state) do
    (Map.get(state, :messages) || [])
    |> Enum.reverse()
    |> Enum.find_value([], fn
      %{role: "assistant", tool_calls: tcs} when is_list(tcs) and tcs != [] ->
        Enum.map(tcs, fn tc -> Map.get(tc, :name) || Map.get(tc, "name") end)

      _ ->
        nil
    end)
    |> Enum.reject(&is_nil/1)
  end

  defp carries_thinking_continuation?(state) do
    (Map.get(state, :messages) || [])
    |> Enum.reverse()
    |> Enum.find_value(false, fn
      %{role: "assistant", thinking_blocks: blocks} when is_list(blocks) and blocks != [] -> true
      %{role: "assistant"} -> false
      _ -> nil
    end)
  end

  defp latest_user_text(state) do
    (Map.get(state, :messages) || [])
    |> Enum.reverse()
    |> Enum.find_value("", fn
      %{role: "user", content: content} when is_binary(content) -> content
      %{role: "user", content: content} when is_list(content) -> content_text(content)
      _ -> nil
    end)
  end

  defp content_text(blocks) do
    Enum.map_join(blocks, " ", fn
      %{type: type, text: text} when type in ["text", :text] and is_binary(text) -> text
      _ -> ""
    end)
  end

  defp tool_capable?(provider, model, state) do
    tools_required? = (Map.get(state, :tools) || []) != []

    if tools_required? do
      ModelLimits.tool_call(provider, model) != false
    else
      true
    end
  rescue
    _ -> true
  end

  defp route_fast(provider, model, reason, explain) do
    %{
      route: :fast,
      provider: provider,
      model: model,
      reason: reason,
      explain: explain,
      role: :grounder
    }
  end

  defp keep(provider, model, reason, explain) do
    %{
      route: :strong,
      provider: provider,
      model: model,
      reason: reason,
      explain: explain,
      role: :planner
    }
  end
end
