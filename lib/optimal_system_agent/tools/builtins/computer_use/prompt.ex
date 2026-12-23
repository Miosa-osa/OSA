defmodule OptimalSystemAgent.Tools.Builtins.ComputerUse.Prompt do
  @moduledoc """
  Dynamic prompt for `computer_use`.

  Covers all supported actions and hints at adapter selection so the model
  understands the platform-specific routing that happens under the hood.
  """

  alias OptimalSystemAgent.Tools.Builtins.ComputerUse.Constants

  @spec render(keyword()) :: String.t()
  def render(_opts \\ []) do
    actions = Constants.valid_actions() |> Enum.map(&to_string/1) |> Enum.join(", ")

    """
    Control the computer desktop through semantic accessibility first and visual coordinates only
    as a fallback. This tool is provider-independent: accessibility snapshots are structured text,
    so they work even when the active model cannot receive images.

    REQUIRED OPERATING LOOP for multi-step work:
      0. For a goal with more than two steps, first call `task_write` (add_multiple) with a
         short checklist, then work through it. Mark each item in progress when you start it and
         complete it only after you saw it done. Do not end the turn while an item is open.
         Stop and ask ONE specific question only at a real wall: a sign-in or code only the user
         has (password, 2FA, SMS), a captcha, a payment, or an irreversible step needing consent.
      1. Call `get_tree` (or `find` when you know the text) before acting.
      2. Prefer `target: "eN"` over coordinates. A target action is re-resolved and checked for
         staleness before the native accessibility action runs.
      3. After every action, call `get_tree` again to verify the expected state change.
      4. Use `screenshot` only when the accessibility tree is missing, sparse, or the app uses a
         canvas/custom-rendered surface. Never claim to see a screenshot that was not delivered.
      5. Batch independent steps with `act` and wait with `wait_for`/`settle` instead of sleeping.
      6. Never tell the user to click, type, copy or paste something your own tools can do, and
         never say you cannot do what your tools can do. If a repeated action produces the same
         result twice, stop and change approach instead of repeating it.

    CROSS-APPLICATION SAFETY:
      - Identify the target with `list_windows` or `list_tabs` before acting. Never substitute the
        frontmost application merely because its controls are easier to inspect.
      - For browser-tab requests, use `list_tabs`, then one `close_tabs` call with the narrow URL or
        title substring the user named, then inspect `verified`/`remaining_matches`. Do not click tab
        bar coordinates and do not use a generic close shortcut.
      - Preserve every non-matching tab/window. Never report success from an action result alone;
        report it only after the verification response shows zero remaining matches.

    Supported actions: #{actions}

    ## Actions

    **screenshot** — Capture the full screen or a region.
      - Optional `region` object: `{x, y, width, height}` (all non-negative integers; width/height > 0).
      - Returns an image payload the model can inspect for visual context.
      - On macOS the image is normalized to logical-point size and JPEG-encoded; coordinates you
        read from the returned image are mapped back to OS points automatically.
      - Pass `raw: true` to receive the unresized PNG.

    **find** — Search the accessibility tree by visible text (case-insensitive) instead of
      reading the whole tree. Optional `role` filter (e.g. `"button"`) and `limit` (default 5).
      Returns matching elements with their refs, positions, and scores. Prefer this before
      `get_tree` when you know what you are looking for.

    **click** — Single left-click at coordinates or an accessibility element ref.
      - Provide `x` + `y` (non-negative integers), OR
      - Provide `target` (element ref from `get_tree`, e.g. `"e3"`).

    **double_click** — Double-click at `x`, `y` (required).

    **type** — Type a string of text into the focused element.
      - `text` (required): string, 1–#{Constants.max_text_bytes()} bytes.

    **key** — Press a key or key combination.
      - `text` (required): combo string, e.g. `"ctrl+c"`, `"super+space"`, `"F4"`.
      - Allowed characters: letters, digits, `+`, `-`, `_`, space. Max #{Constants.max_key_combo_len()} chars.

    **scroll** — Scroll the view.
      - `direction` (required): one of `up`, `down`, `left`, `right`.
      - `amount` (optional): integer number of wheel steps (default 3).

    **move_mouse** — Move the pointer without clicking.
      - `x`, `y` required.

    **drag** — Click-and-drag from `x`, `y`.
      - `x`, `y` required. Use `region` to specify the drag target area if needed.

    **get_tree** — Return a compact accessibility tree for the active application.
      - To inspect an application behind the active window, pass its `app` or a `window_id`
        returned by `list_windows`. Do not act on the foreground application as a substitute.
      - After the first snapshot, calls return only the changes since the previous one (with
        the unchanged refs still valid). Pass `full: true` to force the whole tree, or
        `force_refresh: true` to bypass the short cache.
      - `compact: true` drops non-interactive lines and caps the output length.

    **act** — Run several actions in ONE tool call, in order.
      - `steps` (required): non-empty list of action objects, e.g.
        `[{"action":"click","target":"e3"},{"action":"type","text":"hello"},{"action":"key","text":"enter"}]`.
      - Stops at the first failing step and marks the rest "Not executed".
      - Use this instead of separate calls whenever the next action does not depend on what
        the screen looks like in between.

    **wait_for** — Wait until a UI condition becomes true (polls the tree; no blind sleep).
      - Conditions: `text` (visible text), `window_title`, or `target` (element ref appears).
      - Optional `gone: true` waits until the condition is no longer true.
      - `timeout_ms` (default 5000, max 30000), `poll_ms` (default 200).

    **settle** — Wait until the accessibility tree stops changing (default quiet 250 ms,
      timeout 3000 ms). Use after a click that opens a panel or navigates, before reading the
      new state.

    SAFETY:
      - Hard human-control floor (never overridable): typing API keys, tokens, passwords, or
        private keys, and acting on password / 2FA / OTP / verification-code controls, is
        blocked. Ask the user to do that step themselves.
      - Consequential controls (Pay, Buy, Delete, Send, Submit, Confirm, Subscribe, ...) return
        "Approval required". Call `ask_user` for explicit confirmation, then retry the action
        with `confirmed: true`.

    **close_window** — Close exactly one window identified by `list_windows`.
      - Re-run `list_windows` afterward and only report success when the target is absent.
      - Interactive controls receive refs such as `[e3] button "Close"`.
      - On macOS, target clicks use direct AX actions rather than coordinate clicks when possible.

    **list_tabs** — List browser tabs semantically by title and URL. Requires `app`.

    **close_tabs** — Close only browser tabs matching `url_contains` or `title_contains`.
      - Requires `app` and at least one non-empty matcher.
      - Returns `closed`, `remaining_matches`, and `verified`; trust only `verified: true`.

    **wait** — Pause server-side for `seconds` (0–30).

    **list_windows** — Return open windows when supported by the platform adapter.

    **focus_window** — Focus a window by `window_id`.

    **launch** — Launch an application by `app` name or command.

    **cursor** — Return the current mouse cursor coordinates.

    **snapshot** — Return an AI-friendly semantic UI snapshot with refs.
      - Optional filters: `app`, `window_id`, `surface`, `root`, `max_depth`, `interactive_only`, `compact`.

    **right_click** / **triple_click** — Click at `x`/`y` or a snapshot `target` ref.

    **set_value** — Set an element value using `target` or `x`/`y` plus `text`.

    **clipboard_get** / **clipboard_set** / **clipboard_clear** — Read, write, or clear text clipboard.

    **list_apps** — Return running applications when supported by the platform adapter.

    **list_surfaces** — Return observable surfaces such as windows, menus, sheets, popovers, or alerts.

    **resize_window** / **move_window** — Change a window by `window_id`.

    **scroll_to** — Scroll an element or coordinate into view.

    **left_click** / **mouse_move** — Aliases for `click` / `move_mouse` matching the standard
    computer-use contract.

    **middle_click** — Middle-click at `x`, `y`.

    **left_mouse_down** / **left_mouse_up** — Press or release the left button at `x`, `y`
    (compose your own drag/hold gestures).

    **hold_key** — Hold a key combo (`text`) down for `duration` seconds (default 1).

    **left_click_drag** — Press at `x`, `y` and release at `target_x`, `target_y` (or `region`).

    **cursor_position** — Alias for `cursor`; return the current pointer coordinates.

    > Coverage varies by platform. Linux X11 supports the full set above; Linux Wayland and
    > Windows cover screenshot + click/type/key/scroll/drag + clipboard. MIOSA exposes most
    > remote desktop actions but not a local accessibility tree or pointer-only movement.
    > Actions unsupported by the active backend return a clear
    > "not supported" error rather than failing silently.

    ## Parameters

    - `window` (optional): Window name/title to focus before executing the action.
      Only effective on Linux X11 via xdotool. Silently skipped on other platforms.

    ## Adapter selection

    The platform adapter is selected automatically:
      - macOS: native AXUIElement tree/actions; CGEvent/cliclick and screenshots as fallbacks
      - Linux X11: xdotool + maim/scrot
      - Linux Wayland: grim + wtype/ydotool + wl-clipboard
      - Windows: PowerShell (screen capture + user32 input)
      - Docker/headless: virtual framebuffer (Xvfb)
      - Remote SSH: tunnelled X11 or platform VM adapter
      - Platform VM: OSA compute layer integration
      - MIOSA: REST API for cloud computers and OpenComputers (`computer_use_platform: :miosa`)

    Computer use is enabled by default. Set `OSA_COMPUTER_USE=false` only when desktop control must
    be disabled for a managed or headless deployment.
    """
  end
end
