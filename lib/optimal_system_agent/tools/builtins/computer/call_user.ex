defmodule OptimalSystemAgent.Tools.Builtins.Computer.CallUser do
  @moduledoc """
  Ask the user a specific question before proceeding.

  Ported from Optimal CUA's `computer.call_user`, wired into OSA's existing
  `ask_user` flow: this delegates to `AskUser.Handler.execute/2`, which emits
  the `ask_user` event, blocks for the user's answer, and returns it as the
  tool result. When questions are disabled or nobody is attached, the ask_user
  handler returns its standard model-readable refusal instead of hanging.
  """

  use OptimalSystemAgent.Tools.Behaviour

  alias OptimalSystemAgent.Tools.Builtins.AskUser.Handler, as: AskUserHandler
  alias OptimalSystemAgent.Tools.Builtins.Computer.Helpers
  alias OptimalSystemAgent.Tools.UseContext

  @impl true
  def name, do: "computer.call_user"

  @impl true
  def search_hint, do: "ask the user a specific question when the desktop task is blocked"

  @impl true
  def description do
    "Pause and ask the user a question. Use only when you cannot proceed without human input — " <>
      "prefer autonomous action when possible."
  end

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "question" => %{
          "type" => "string",
          "description" => "The question to present to the user. Must be specific and actionable."
        },
        "reason" => %{
          "type" => "string",
          "description" =>
            "Why autonomous action is not possible. Helps the user understand the blocker."
        },
        "options" => %{
          "type" => "array",
          "description" => "Optional set of suggested answers for the UI to render as buttons.",
          "items" => %{"type" => "string"}
        },
        "header" => %{
          "type" => "string",
          "description" => "Optional category chip, at most 12 characters"
        }
      },
      "required" => ["question"]
    }
  end

  @impl true
  def available?, do: Helpers.enabled?()

  @impl true
  def should_defer?, do: false

  @impl true
  def concurrency_safe?(_input, _ctx), do: false

  @impl true
  def read_only?(_input, _ctx), do: true

  @impl true
  def destructive?(_input, _ctx), do: false

  @impl true
  def validate_input(%{"question" => question} = input, _ctx) when is_binary(question) do
    cond do
      String.trim(question) == "" ->
        Helpers.invalid("question must be non-empty")

      not valid_options?(input["options"]) ->
        Helpers.invalid("options must be a list of strings")

      true ->
        {:ok, input}
    end
  end

  def validate_input(%{"question" => _}, _ctx), do: Helpers.invalid("question must be a string")
  def validate_input(_input, _ctx), do: Helpers.invalid("Missing required parameter: question")

  @impl true
  def execute(%{"question" => question} = args, %UseContext{} = ctx)
      when is_binary(question) and question != "" do
    options = if is_list(args["options"]), do: args["options"], else: []

    :telemetry.execute(
      [:osa, :session, :user_handoff],
      %{question_length: String.length(question)},
      %{session_id: ctx.session_id}
    )

    ask_params =
      %{"question" => question, "options" => options}
      |> maybe_put("header", args["header"])

    case AskUserHandler.execute(ask_params, ctx) do
      {:ok, answer} when is_binary(answer) -> {:ok, answer}
      {:ok, other} -> {:ok, inspect(other)}
      other -> {:ok, inspect(other)}
    end
  rescue
    e -> {:error, "call_user failed: #{Exception.message(e)}"}
  end

  def execute(%{"question" => question}, _ctx) when is_binary(question) and question == "" do
    {:error, "question must be non-empty"}
  end

  def execute(%{"question" => _}, _ctx), do: {:error, "question must be a string"}
  def execute(_args, _ctx), do: {:error, "Missing required parameter: question"}

  @impl true
  def execute(args) when is_map(args), do: execute(args, UseContext.new(%{}))
  def execute(_), do: {:error, "Missing required parameter: question"}

  defp valid_options?(nil), do: true
  defp valid_options?(opts) when is_list(opts), do: Enum.all?(opts, &is_binary/1)
  defp valid_options?(_), do: false

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, val), do: Map.put(map, key, val)
end
