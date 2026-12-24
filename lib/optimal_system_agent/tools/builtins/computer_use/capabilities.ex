defmodule OptimalSystemAgent.Tools.Builtins.ComputerUse.Capabilities do
  @moduledoc """
  Capability-aware action discovery for the active computer-use adapter.

  Different backends support different subsets of the `computer_use` action
  surface (e.g. Linux Wayland has no global cursor query or scroll, Windows
  has UIA tree/Invoke/Value but no window manager, macOS has the full set).
  This helper introspects the adapter module and returns only the actions it
  can actually serve, plus a description/prompt that advertises only those.

  Integration (owned elsewhere, not edited here):

      # ComputerUse.Tool.description/0
      Capabilities.description()

      # ComputerUse.Prompt.render/1
      Capabilities.prompt(opts)

  Adapters may declare `supported_actions/0` to override inference (needed
  when a callback exists only to return a "not supported" error).
  """

  alias OptimalSystemAgent.Tools.Builtins.ComputerUse.{Adapter, Constants}

  @requirements %{
    "screenshot" => {:screenshot, 1},
    "click" => {:click, 2},
    "double_click" => {:double_click, 2},
    "type" => {:type_text, 1},
    "key" => {:key_press, 1},
    "scroll" => {:scroll, 2},
    "move_mouse" => {:move_mouse, 2},
    "drag" => {:drag, 4},
    "get_tree" => {:get_tree, 0},
    "wait" => {:wait, 1},
    "list_windows" => {:list_windows, 0},
    "focus_window" => {:focus_window, 1},
    "close_window" => {:close_window, 1},
    "list_tabs" => {:list_tabs, 1},
    "close_tabs" => {:close_tabs, 1},
    "launch" => {:launch, 1},
    "cursor" => {:cursor, 0},
    "snapshot" => {:snapshot, 1},
    "right_click" => {:right_click, 1},
    "triple_click" => {:triple_click, 1},
    "set_value" => {:set_value, 1},
    "clipboard_get" => {:clipboard_get, 0},
    "clipboard_set" => {:clipboard_set, 1},
    "clipboard_clear" => {:clipboard_clear, 0},
    "list_apps" => {:list_apps, 0},
    "list_surfaces" => {:list_surfaces, 1},
    "resize_window" => {:resize_window, 1},
    "move_window" => {:move_window, 1},
    "scroll_to" => {:scroll_to, 1},
    "middle_click" => {:middle_click, 2},
    "left_mouse_down" => {:left_mouse_down, 2},
    "left_mouse_up" => {:left_mouse_up, 2},
    "hold_key" => {:hold_key, 2}
  }

  @aliases %{
    "left_click" => "click",
    "mouse_move" => "move_mouse",
    "left_click_drag" => "drag",
    "cursor_position" => "cursor"
  }

  @tree_composites ~w(find wait_for settle)

  @type capability :: %{
          platform: atom() | nil,
          adapter: module() | nil,
          actions: [String.t()],
          unsupported: [String.t()],
          semantic_press: boolean(),
          accessibility_tree: boolean()
        }

  @doc "Capabilities for the active platform adapter."
  @spec current() :: capability()
  def current, do: for_platform(Adapter.detect_platform())

  @doc "Capabilities for a platform atom."
  @spec for_platform(atom()) :: capability()
  def for_platform(platform) do
    case Adapter.adapter_for(platform) do
      {:ok, adapter} -> for_adapter(adapter, platform: platform)
      {:error, _} -> empty(platform)
    end
  end

  @doc "Capabilities for an adapter module (or platform atom, for convenience)."
  @spec for_adapter(module() | atom(), keyword()) :: capability()
  def for_adapter(adapter_or_platform, opts \\ [])

  def for_adapter(platform, opts) when not is_nil(platform) and is_atom(platform) do
    if module_atom?(platform) do
      build(platform, opts)
    else
      for_platform(platform)
    end
  end

  def for_adapter(_other, opts), do: empty(Keyword.get(opts, :platform))

  @doc "Actions the adapter can serve, in canonical order."
  @spec supported_actions(module() | atom()) :: [String.t()]
  def supported_actions(adapter_or_platform) do
    for_adapter(adapter_or_platform).actions
  end

  @doc "Actions in the canonical surface that the adapter cannot serve."
  @spec unsupported_actions(module() | atom()) :: [String.t()]
  def unsupported_actions(adapter_or_platform) do
    for_adapter(adapter_or_platform).unsupported
  end

  @doc "True when the adapter can serve `action`."
  @spec supported?(String.t(), module() | atom()) :: boolean()
  def supported?(action, adapter_or_platform) do
    action = to_string(action)
    action in supported_actions(adapter_or_platform)
  end

  @doc """
  A capability-aware description that names only actions the active adapter
  supports. Drop-in replacement for `ComputerUse.Tool.description/0`.
  """
  @spec description(module() | atom() | nil) :: String.t()
  def description(adapter_or_platform \\ nil) do
    cap = resolve(adapter_or_platform)
    actions = Enum.join(cap.actions, ", ")
    label = label(cap)

    guidance =
      if cap.accessibility_tree do
        "Inspect with get_tree or find and act on refs first; use screenshots and coordinates only when the tree is missing or the UI is canvas/custom-rendered."
      else
        "This backend has no accessibility tree: use screenshot for visual state and coordinates for input."
      end

    action_line =
      if cap.actions == [] do
        "No desktop actions are available on this backend."
      else
        "Supported actions on this backend: #{actions}."
      end

    "Control the desktop (#{label}). #{guidance} " <>
      "Batch independent steps with act and wait with wait_for/settle instead of sleeping. " <>
      action_line
  end

  @doc """
  A fuller capability-aware prompt for the `computer_use` tool. Only supported
  actions are advertised; unsupported ones are simply omitted.
  """
  @spec prompt(module() | atom() | nil, keyword()) :: String.t()
  def prompt(adapter_or_platform \\ nil, _opts \\ []) do
    cap = resolve(adapter_or_platform)
    actions = Enum.join(cap.actions, ", ")
    label = label(cap)

    tree_section =
      if cap.accessibility_tree do
        """
        ACCESSIBILITY FIRST:
          - Call get_tree (or find when you know the text) before acting.
          - Prefer target: "eN" refs over coordinates. A target action is re-resolved and checked
            for staleness before the action runs.
          - After every action, call get_tree again (or wait_for/settle) to verify the expected change.
          - Use screenshot only when the tree is missing, sparse, or the app uses a canvas/custom UI.
        """
      else
        """
        VISUAL MODE:
          - This backend has no accessibility tree. Call screenshot to observe, then act with
            coordinates (x, y).
          - Take a screenshot after each mutating action to verify the result.
        """
      end

    press_section =
      if cap.semantic_press do
        "  - Semantic element presses (Invoke/Value) are available on this backend.\n"
      else
        "  - Element refs are clicked at their bounding-box center on this backend.\n"
      end

    """
    Control the computer desktop. Active backend: #{label}.

    #{tree_section}
    BATCHING:
      - Use act with ordered steps when the next action does not depend on new observation.
      - Use wait_for/settle instead of blind sleeps when supported.
      - Never repeat an identical action that produced no change; change approach instead.

    SAFETY:
      - Hard human-control floor: typing secrets or acting on password/2FA/OTP controls is blocked.
      - Consequential controls (Pay, Buy, Delete, Send, Submit, Confirm) require user confirmation.

    Supported actions on this backend: #{actions}.

    #{press_section}
    """
    |> String.trim()
  end

  # ── Internal ─────────────────────────────────────────────────────────

  defp resolve(nil), do: current()

  defp resolve(adapter_or_platform) do
    if module_atom?(adapter_or_platform) do
      for_adapter(adapter_or_platform)
    else
      for_platform(adapter_or_platform)
    end
  end

  defp build(adapter, opts) do
    declared = declared_actions(adapter)
    tree? = supported_by?(adapter, "get_tree", declared)

    actions =
      Constants.valid_actions()
      |> Enum.map(&to_string/1)
      |> Enum.filter(&supported_by?(adapter, &1, declared, tree?))

    all = Constants.valid_actions() |> Enum.map(&to_string/1)
    unsupported = all -- actions

    %{
      platform: Keyword.get(opts, :platform),
      adapter: adapter,
      actions: actions,
      unsupported: unsupported,
      semantic_press: exports?(adapter, :perform_element, 3),
      accessibility_tree: tree?
    }
  end

  defp empty(platform) do
    all = Constants.valid_actions() |> Enum.map(&to_string/1)

    %{
      platform: platform,
      adapter: nil,
      actions: [],
      unsupported: all,
      semantic_press: false,
      accessibility_tree: false
    }
  end

  defp declared_actions(adapter) do
    if exports?(adapter, :supported_actions, 0) do
      adapter.supported_actions() |> List.wrap() |> MapSet.new(&to_string/1)
    else
      nil
    end
  rescue
    _ -> nil
  end

  defp supported_by?(adapter, action, declared, tree? \\ nil)
  defp supported_by?(_adapter, "act", _declared, _tree?), do: true

  defp supported_by?(adapter, action, declared, tree?) when action in @tree_composites do
    tree? || supported_by?(adapter, "get_tree", declared)
  end

  defp supported_by?(adapter, action, declared, _tree?) do
    case Map.get(@aliases, action) do
      nil -> base_supported?(adapter, action, declared)
      target -> base_supported?(adapter, target, declared)
    end
  end

  defp base_supported?(_adapter, action, %MapSet{} = declared),
    do: MapSet.member?(declared, action)

  defp base_supported?(adapter, action, nil) do
    case Map.get(@requirements, action) do
      {fun, arity} -> exports?(adapter, fun, arity)
      nil -> false
    end
  end

  defp exports?(mod, fun, arity) do
    Code.ensure_loaded?(mod) and function_exported?(mod, fun, arity)
  end

  defp module_atom?(atom) when is_atom(atom) do
    atom |> Atom.to_string() |> String.starts_with?("Elixir.")
  end

  defp module_atom?(_), do: false

  defp label(%{adapter: nil, platform: platform}) when platform in [nil, :unknown],
    do: "unknown platform"

  defp label(%{adapter: nil, platform: platform}), do: platform_label(platform)

  defp label(%{adapter: adapter, platform: platform}) do
    short = adapter |> Module.split() |> List.last()
    if platform, do: "#{short} (#{platform_label(platform)})", else: short
  end

  defp platform_label(nil), do: "unknown platform"

  defp platform_label(platform) when is_atom(platform) do
    platform |> Atom.to_string() |> String.replace("_", " ")
  end
end
