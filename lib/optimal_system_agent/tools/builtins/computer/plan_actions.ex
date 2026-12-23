defmodule OptimalSystemAgent.Tools.Builtins.Computer.PlanActions do
  @moduledoc """
  Break a desktop automation goal into an ordered action skeleton.

  Ported from Optimal CUA's `computer.plan_actions`: creates a
  `ComputerUse.Planner`, seeds it with a perception step, and returns the
  initial plan shape without executing anything. The agent loop fills in
  concrete refs/coordinates after it perceives the screen.
  """

  use OptimalSystemAgent.Tools.Behaviour

  alias OptimalSystemAgent.Tools.Builtins.Computer.Helpers
  alias OptimalSystemAgent.Tools.Builtins.ComputerUse.Planner
  alias OptimalSystemAgent.Tools.UseContext

  @max_steps 20
  @default_steps 10

  @impl true
  def name, do: "computer.plan_actions"

  @impl true
  def search_hint, do: "plan a desktop automation goal as ordered steps"

  @impl true
  def description do
    "Decompose a desktop automation goal into ordered actions. " <>
      "Returns [{action, args, reasoning}, ...] up to max_steps. " <>
      "Does not execute — use for planning before acting."
  end

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "goal" => %{
          "type" => "string",
          "description" => "Natural-language description of what to accomplish on the desktop"
        },
        "max_steps" => %{
          "type" => "integer",
          "description" =>
            "Maximum number of actions to plan (1–#{@max_steps}, default: #{@default_steps})",
          "minimum" => 1,
          "maximum" => @max_steps,
          "default" => @default_steps
        }
      },
      "required" => ["goal"]
    }
  end

  @impl true
  def available?, do: Helpers.enabled?()

  @impl true
  def should_defer?, do: true

  @impl true
  def concurrency_safe?(_input, _ctx), do: true

  @impl true
  def read_only?(_input, _ctx), do: true

  @impl true
  def destructive?(_input, _ctx), do: false

  @impl true
  def validate_input(%{"goal" => goal} = input, _ctx) when is_binary(goal) do
    cond do
      String.trim(goal) == "" ->
        Helpers.invalid("goal must be non-empty")

      not valid_max_steps?(input["max_steps"]) ->
        Helpers.invalid("max_steps must be an integer between 1 and #{@max_steps}")

      true ->
        {:ok, input}
    end
  end

  def validate_input(_input, _ctx), do: Helpers.invalid("Missing required parameter: goal")

  @impl true
  def execute(%{"goal" => goal} = args, %UseContext{} = _ctx) when is_binary(goal) do
    max_steps = clamp_steps(args["max_steps"])

    planner = Planner.new(goal)
    planner = Planner.set_perception(planner, "Perception: inspect the screen before acting.")
    actions = skeleton(goal, max_steps)
    planner = Planner.set_plan(planner, actions)

    {:ok,
     %{
       goal: goal,
       phase: to_string(planner.phase),
       actions: actions,
       summary: Planner.summary(planner),
       note:
         "Action plan is a skeleton — refine it turn-by-turn with computer_use after perceiving the screen."
     }}
  end

  def execute(_args, _ctx), do: {:error, "Missing required parameter: goal"}

  @impl true
  def execute(args) when is_map(args), do: execute(args, UseContext.new(%{}))
  def execute(_), do: {:error, "Missing required parameter: goal"}

  @doc false
  def skeleton(goal, max_steps) do
    base = [
      %{
        action: "computer_use",
        args: %{"action" => "get_tree"},
        reasoning: "Perceive current desktop state"
      },
      %{
        action: "computer_use",
        args: %{"action" => "find", "text" => goal},
        reasoning: "Locate target element"
      },
      %{
        action: "computer_use",
        args: %{"action" => "click", "target" => "eN"},
        reasoning: "Interact with target (ref TBD after snapshot)"
      },
      %{
        action: "computer_use",
        args: %{"action" => "get_tree"},
        reasoning: "Verify action completed"
      }
    ]

    Enum.take(base, max_steps)
  end

  defp valid_max_steps?(nil), do: true

  defp valid_max_steps?(v), do: is_integer(v) and v >= 1 and v <= @max_steps

  defp clamp_steps(nil), do: @default_steps
  defp clamp_steps(v) when is_integer(v), do: v |> max(1) |> min(@max_steps)
  defp clamp_steps(_), do: @default_steps
end
