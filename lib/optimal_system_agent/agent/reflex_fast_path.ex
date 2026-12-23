defmodule OptimalSystemAgent.Agent.ReflexFastPath do
  @moduledoc """
  Pre-LLM fast path hook for `OptimalSystemAgent.Signal.Reflex` (Tier-0).

  `intercept/2` is the single entry point the agent loop calls at turn start,
  BEFORE building context or issuing an LLM request. A simple UI command
  ("open Finder", "scroll down a bit", "press command t", "click Settings")
  resolves to a deterministic decision and the loop can execute it without
  paying for a model round trip. Everything else returns `:passthrough`.

  ## Integration point (one line, in `Agent.Loop.ReactLoop.run/1`)

  `react_loop.ex` is owned by another workstream, so this module is not wired
  into it directly. At the top of `ReactLoop.run/1` (after the `iter == 0`
  turn-state reset and BEFORE the cancellation check / `do_iteration`):

      case OptimalSystemAgent.Agent.ReflexFastPath.intercept(state) do
        {:handled, decision} ->
          {OptimalSystemAgent.Agent.ReflexFastPath.fast_response(decision), state}

        :passthrough ->
          # ... existing loop body unchanged ...
      end

  Callers that want to execute the action instead of returning text can use
  `to_computer_use_call/1` (returns `%{"action" => ...}` args for the
  `computer_use` tool, or `nil` for actions with no direct equivalent).

  Repeat memory (15 s, same active app) is stored per session in the lazily
  created public ETS table `:osa_reflex_repeat_memory`. Pass `:memory` in opts
  to use a caller-owned map instead (tests).
  """

  alias OptimalSystemAgent.Signal.Reflex

  @table :osa_reflex_repeat_memory

  @doc """
  Try to handle the latest user message without an LLM.

  Options:
    * `:now` — millisecond clock (default monotonic time)
    * `:platform` — `"darwin" | "linux" | "win32"`
    * `:memory` — explicit repeat-memory map (overrides ETS)
    * `:active_app` — override the frontmost app name
    * `:session_id` — override `state.session_id`

  Returns `{:handled, decision}` or `:passthrough`.
  """
  @spec intercept(map(), keyword()) :: {:handled, Reflex.decision()} | :passthrough
  def intercept(state, opts \\ []) when is_map(state) do
    case latest_user_text(state) do
      nil ->
        :passthrough

      text ->
        input = %{
          utterance: text,
          active_app: Keyword.get(opts, :active_app) || active_app(state)
        }

        session_id = Keyword.get(opts, :session_id) || Map.get(state, :session_id)
        memory = Keyword.get(opts, :memory, load_memory(session_id))
        route_opts = Keyword.drop(opts, [:memory, :active_app, :session_id])

        {decision, updated_memory} = Reflex.route(input, [memory: memory] ++ route_opts)

        if Keyword.get(opts, :memory) == nil do
          store_memory(session_id, updated_memory)
        end

        if decision.action == "escalate" do
          :passthrough
        else
          {:handled, decision}
        end
    end
  end

  @doc """
  Human-readable fast response for a handled decision. The caller may instead
  execute the decision through `to_computer_use_call/1`.
  """
  @spec fast_response(Reflex.decision()) :: String.t()
  def fast_response(%{action: "minimize_miosa"}), do: "Minimized."
  def fast_response(%{action: "stop"}), do: "Stopped."

  def fast_response(%{action: action, target: target}) when action in ["open_app", "open_url"] do
    "Opening #{target}."
  end

  def fast_response(%{action: "close_app", target: target}), do: "Closed #{target}."
  def fast_response(%{action: "scroll", args: %{direction: dir}}), do: "Scrolling #{dir}."
  def fast_response(%{action: "snap", args: %{preset: preset}}), do: "Snapped #{preset}."
  def fast_response(%{action: "resize", args: %{preset: preset}}), do: "Resized #{preset}."

  def fast_response(%{action: "click_target", target: target}) do
    "Clicking #{target}."
  end

  def fast_response(%{action: "hotkey", args: %{keys: keys}}) do
    "Pressed #{format_keys(keys)}."
  end

  def fast_response(%{action: action}), do: "Done (#{action})."

  @doc """
  Map a Tier-0 decision to `computer_use` tool arguments where a direct
  equivalent exists. Returns `nil` when the caller should execute it through
  another adapter (or fall back to the LLM).
  """
  @spec to_computer_use_call(Reflex.decision()) :: map() | nil
  def to_computer_use_call(%{action: "open_app", target: app}) when is_binary(app) do
    %{"action" => "launch", "app" => app}
  end

  def to_computer_use_call(%{action: "hotkey", args: %{keys: keys}}) do
    %{"action" => "key", "text" => format_keys(keys)}
  end

  def to_computer_use_call(%{action: "scroll", args: %{direction: dir}}) do
    %{"action" => "scroll", "direction" => dir}
  end

  def to_computer_use_call(_), do: nil

  @doc "Latest non-scaffold user message text, or nil."
  @spec latest_user_text(map()) :: String.t() | nil
  def latest_user_text(%{messages: messages}) when is_list(messages) do
    messages
    |> Enum.reverse()
    |> Enum.find(fn msg ->
      role = to_string(msg[:role] || msg["role"] || "")
      role == "user" and msg[:scaffold] != true
    end)
    |> case do
      nil ->
        nil

      msg ->
        content = msg[:content] || msg["content"]

        text =
          cond do
            is_binary(content) -> content
            is_list(content) -> extract_text_blocks(content)
            true -> ""
          end

        if String.trim(text) == "", do: nil, else: text
    end
  end

  def latest_user_text(_), do: nil

  # ── Repeat-memory storage ────────────────────────────────────────────────

  defp load_memory(nil), do: nil

  defp load_memory(session_id) do
    case :ets.whereis(@table) do
      :undefined ->
        nil

      _ ->
        case :ets.lookup(@table, session_id) do
          [{^session_id, memory}] -> memory
          _ -> nil
        end
    end
  rescue
    ArgumentError -> nil
  end

  defp store_memory(nil, _memory), do: :ok

  defp store_memory(session_id, memory) do
    table = ensure_table()

    if memory == nil do
      :ets.delete(table, session_id)
    else
      :ets.insert(table, {session_id, memory})
    end

    :ok
  end

  defp ensure_table do
    case :ets.whereis(@table) do
      :undefined ->
        try do
          :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
        rescue
          ArgumentError -> @table
        end

      _ ->
        @table
    end
  end

  @doc false
  def clear_memory(session_id) do
    store_memory(session_id, nil)
  end

  defp active_app(state) do
    Map.get(state, :active_app) || Map.get(state, :frontmost_app) ||
      Map.get(state, :frontmost_application)
  end

  defp extract_text_blocks(blocks) do
    blocks
    |> Enum.map(fn
      %{type: "text", text: text} when is_binary(text) -> text
      %{"type" => "text", "text" => text} when is_binary(text) -> text
      text when is_binary(text) -> text
      _ -> ""
    end)
    |> Enum.join(" ")
  end

  defp format_keys(keys) when is_list(keys), do: Enum.join(keys, "+")
  defp format_keys(keys) when is_binary(keys), do: keys
  defp format_keys(_), do: ""
end
