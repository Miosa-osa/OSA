defmodule OptimalSystemAgent.Tools.Builtins.ComputerUse.Tool do
  @moduledoc """
  Structured-layout entry point for `computer_use`.

  Declarations only — all logic lives in sibling modules:

    * `ComputerUse.Constants` — exported atoms and limits
    * `ComputerUse.Prompt`    — dynamic prompt covering all actions
    * `ComputerUse.Handler`   — validate / check_permissions / execute
    * `ComputerUse.UI`        — render callbacks for the Rust TUI

  The existing `computer_use/` subdirectory (adapters, accessibility,
  executor, keyframe, planner, server) is untouched — Handler delegates
  to Server and Adapter exactly as the original flat module did.
  """

  use OptimalSystemAgent.Tools.Behaviour

  alias OptimalSystemAgent.Tools.Builtins.ComputerUse.{Constants, Handler, Prompt, UI}

  # ── Identity ───────────────────────────────────────────────────────────

  @impl true
  def name, do: Constants.tool_name()

  @impl true
  def aliases, do: ["computer", "desktop_control"]

  @impl true
  def search_hint,
    do:
      "control the desktop semantically: inspect accessibility tree, press controls, type, scroll"

  # ── Schema & description ───────────────────────────────────────────────

  @impl true
  def description do
    base =
      "Control the desktop with semantic accessibility refs and grounded labels first; use " <>
        "screenshots and coordinates only when the UI has no usable accessibility tree. Batch " <>
        "several steps in one `act` call, wait for UI changes with `wait_for`/`settle` instead of " <>
        "sleeping, and use `zoom` to inspect small regions."

    base <> " " <> OptimalSystemAgent.Tools.Builtins.ComputerUse.Capabilities.description()
  end

  @impl true
  def prompt(opts), do: Prompt.render(opts)

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "action" => %{
          "type" => "string",
          "description" => "The action to perform",
          "enum" => Constants.valid_actions() |> Enum.map(&to_string/1)
        },
        "x" => %{"type" => "integer", "description" => "X coordinate"},
        "y" => %{"type" => "integer", "description" => "Y coordinate"},
        "text" => %{"type" => "string", "description" => "Text to type or key combo"},
        "target" => %{
          "type" => "string",
          "description" => "Element ref from accessibility tree (e.g. \"e3\")"
        },
        "direction" => %{
          "type" => "string",
          "description" => "Scroll direction: up, down, left, right"
        },
        "region" => %{
          "type" => "object",
          "description" => "Screen region for screenshot or drag target",
          "properties" => %{
            "x" => %{"type" => "integer"},
            "y" => %{"type" => "integer"},
            "width" => %{"type" => "integer"},
            "height" => %{"type" => "integer"}
          }
        },
        "window" => %{
          "type" => "string",
          "description" => "Window name/title to focus before executing the action"
        },
        "window_id" => %{
          "type" => "string",
          "description" =>
            "Window ID returned by list_windows; used by focus_window, close_window, or get_tree"
        },
        "app" => %{
          "type" => "string",
          "description" =>
            "Application name for launch, targeted get_tree, list_tabs, or close_tabs"
        },
        "url_contains" => %{
          "type" => "string",
          "description" => "URL substring used by close_tabs"
        },
        "title_contains" => %{
          "type" => "string",
          "description" => "Title substring used by close_tabs"
        },
        "seconds" => %{
          "type" => "number",
          "description" => "Seconds to wait for wait action"
        },
        "amount" => %{
          "type" => "integer",
          "description" => "Scroll amount (number of wheel steps, default 3)"
        },
        "duration" => %{
          "type" => "number",
          "description" => "Seconds to hold a key for hold_key (0-30)"
        },
        "width" => %{
          "type" => "integer",
          "description" => "Window width for resize_window"
        },
        "height" => %{
          "type" => "integer",
          "description" => "Window height for resize_window"
        },
        "target_x" => %{
          "type" => "integer",
          "description" => "Target X coordinate for drag"
        },
        "target_y" => %{
          "type" => "integer",
          "description" => "Target Y coordinate for drag"
        },
        "surface" => %{
          "type" => "string",
          "description" => "Surface to observe for snapshot/list_surfaces"
        },
        "root" => %{
          "type" => "string",
          "description" => "Element ref root for a scoped snapshot"
        },
        "max_depth" => %{
          "type" => "integer",
          "description" => "Maximum accessibility tree depth for snapshot"
        },
        "interactive_only" => %{
          "type" => "boolean",
          "description" => "Only return interactive elements in snapshot"
        },
        "compact" => %{
          "type" => "boolean",
          "description" => "Return compact snapshot output"
        },
        "force_refresh" => %{
          "type" => "boolean",
          "description" => "Bypass the tree cache and the diff (get_tree)"
        },
        "full" => %{
          "type" => "boolean",
          "description" => "Return the full tree instead of a diff (get_tree)"
        },
        "diff" => %{
          "type" => "boolean",
          "description" =>
            "Return a diff against the previous snapshot (default true when one exists)"
        },
        "steps" => %{
          "type" => "array",
          "description" =>
            "For act: ordered list of action objects, e.g. [{\"action\":\"click\",\"target\":\"e3\"},{\"action\":\"type\",\"text\":\"hi\"}]. Stops at the first error.",
          "items" => %{"type" => "object"}
        },
        "stop_on_error" => %{
          "type" => "boolean",
          "description" => "For act: stop at the first failing step (default true)"
        },
        "timeout_ms" => %{
          "type" => "integer",
          "description" =>
            "For wait_for/settle: maximum wait in milliseconds (default 5000/3000, max 30000)"
        },
        "poll_ms" => %{
          "type" => "integer",
          "description" => "For wait_for/settle: polling interval in milliseconds"
        },
        "quiet_ms" => %{
          "type" => "integer",
          "description" => "For settle: how long the tree must stay unchanged (default 250)"
        },
        "gone" => %{
          "type" => "boolean",
          "description" => "For wait_for: wait until the condition is no longer true"
        },
        "raw" => %{
          "type" => "boolean",
          "description" => "For screenshot: skip resizing/JPEG normalization"
        },
        "role" => %{
          "type" => "string",
          "description" => "For find: optional element role filter (e.g. button, textfield, link)"
        },
        "limit" => %{
          "type" => "integer",
          "description" => "For find: maximum number of matches (default 5, max 20)"
        },
        "confirmed" => %{
          "type" => "boolean",
          "description" =>
            "Set true ONLY after the user explicitly confirmed a consequential action (pay, send, delete, submit, confirm)"
        },
        "frame" => %{
          "type" => "string",
          "description" =>
            "For zoom: optional frame id returned by screenshot; defaults to the most recent frame"
        },
        "label" => %{
          "type" => "string",
          "description" =>
            "Optional human-readable target label (used by policy context for checkout/permission checks)"
        }
      },
      "required" => ["action"]
    }
  end

  # ── Loading semantics ──────────────────────────────────────────────────

  @impl true
  # Not deferred — once available, the model must be able to call it immediately.
  def should_defer?, do: false

  @impl true
  # Only loaded when computer use is enabled — the model uses ToolSearch to
  # discover it at runtime rather than having it pre-loaded in every prompt.
  def always_load?, do: false

  @impl true
  def available? do
    Application.get_env(:optimal_system_agent, :computer_use_enabled) === true
  end

  # ── Execution semantics ────────────────────────────────────────────────

  @impl true
  # UI events are inherently sequential — the OS serializes desktop input.
  # Concurrent computer_use calls would produce garbled results.
  def concurrency_safe?(_input, _ctx), do: false

  @impl true
  # Perception calls must not incur write approval or be described as desktop
  # mutations. Keeping these cheap is essential to the observe/verify loop.
  def read_only?(%{"action" => action}, _ctx)
      when action in [
             "screenshot",
             "get_tree",
             "snapshot",
             "list_apps",
             "list_windows",
             "list_surfaces",
             "list_tabs",
             "cursor",
             "cursor_position",
             "clipboard_get",
             "wait",
             "wait_for",
             "settle",
             "find",
             "zoom"
           ],
      do: true

  def read_only?(_input, _ctx), do: false

  @impl true
  # Click/type/key/scroll interactions are reversible at the OS level
  # (Ctrl+Z, close window, etc.), so we classify as non-destructive.
  def destructive?(_input, _ctx), do: false

  @impl true
  # Computer use touches the live OS UI — it is inherently open-world.
  def open_world?(_input, _ctx), do: true

  # On interrupt: cancel the pending action. Blocking would stall the agent
  # loop while a human has seized the keyboard/mouse.

  # ── Flat-layout compatibility ──────────────────────────────────────────

  @impl true
  # Maps to the original flat-layout `:write_destructive` tier — computer use
  # can mutate any application on the desktop, but interactions are reversible
  # (clicks, types, keyframes) rather than terminal-equivalent shell access.
  def safety, do: :write_destructive

  # ── Two-stage permissioning ────────────────────────────────────────────

  @impl true
  def validate_input(input, ctx), do: Handler.validate(input, ctx)

  @impl true
  def check_permissions(input, ctx), do: Handler.check_permissions(input, ctx)

  # ── Execution ──────────────────────────────────────────────────────────

  @impl true
  def execute(input, ctx), do: Handler.execute(input, ctx)

  # ── Rendering ─────────────────────────────────────────────────────────

  @impl true
  def render(stage, payload, opts), do: UI.render(stage, payload, opts)

  # ── Classifier input ──────────────────────────────────────────────────

  @impl true
  def to_classifier_input(%{"action" => a} = input) do
    %{action: a, target: input["target"], x: input["x"], y: input["y"]}
  end

  def to_classifier_input(_), do: ""
end
