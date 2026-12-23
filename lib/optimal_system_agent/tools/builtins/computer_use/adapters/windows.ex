defmodule OptimalSystemAgent.Tools.Builtins.ComputerUse.Adapters.Windows do
  @moduledoc """
  Windows adapter — drives the desktop through PowerShell.

  Screenshots use System.Drawing; the pointer uses user32 `SetCursorPos` +
  `mouse_event`; the keyboard uses `System.Windows.Forms.SendKeys`; the
  clipboard uses `Set-Clipboard`/`Get-Clipboard`. The accessibility tree and
  semantic actions use UI Automation (`UIAutomationClient`): `get_tree/0`
  walks the focused top-level window, and `perform_element/3` invokes
  Invoke/Toggle/SelectionItem patterns or sets a value via ValuePattern at the
  element's bounding-box center. Requires `powershell` (or `pwsh`) on PATH —
  standard on Windows 10/11.
  """

  @behaviour OptimalSystemAgent.Tools.Builtins.ComputerUse.Adapter

  require Logger

  alias OptimalSystemAgent.Tools.Builtins.ComputerUse.AppAllowlist

  @supported_actions ~w(
    screenshot click double_click type key scroll move_mouse drag get_tree snapshot
    right_click middle_click wait clipboard_get clipboard_set clipboard_clear launch
    list_windows set_value
  )

  # A single desktop action must not hang the adapter forever.
  @ps_timeout_ms 30_000

  @sendkeys_keys %{
    "enter" => "{ENTER}",
    "return" => "{ENTER}",
    "tab" => "{TAB}",
    "esc" => "{ESC}",
    "escape" => "{ESC}",
    "backspace" => "{BACKSPACE}",
    "delete" => "{DELETE}",
    "space" => " ",
    "up" => "{UP}",
    "down" => "{DOWN}",
    "left" => "{LEFT}",
    "right" => "{RIGHT}",
    "home" => "{HOME}",
    "end" => "{END}",
    "pageup" => "{PGUP}",
    "pagedown" => "{PGDN}",
    "f1" => "{F1}",
    "f2" => "{F2}",
    "f3" => "{F3}",
    "f4" => "{F4}",
    "f5" => "{F5}",
    "f6" => "{F6}",
    "f7" => "{F7}",
    "f8" => "{F8}",
    "f9" => "{F9}",
    "f10" => "{F10}",
    "f11" => "{F11}",
    "f12" => "{F12}"
  }

  # ── Base behaviour callbacks ─────────────────────────────────────────

  @impl true
  def available? do
    match?({:win32, _}, :os.type()) and powershell() != nil
  end

  @impl true
  def screenshot(opts \\ %{}) do
    dir = Path.expand("~/.osa/screenshots")
    File.mkdir_p!(dir)
    path = Path.join(dir, "screenshot_#{System.system_time(:millisecond)}.png")
    win_path = String.replace(path, "/", "\\\\")

    bounds =
      case region(opts) do
        %{"x" => x, "y" => y, "width" => w, "height" => h} ->
          "New-Object Drawing.Rectangle(#{x}, #{y}, #{w}, #{h})"

        _ ->
          "[Windows.Forms.SystemInformation]::VirtualScreen"
      end

    script = """
    Add-Type -AssemblyName System.Drawing
    Add-Type -AssemblyName System.Windows.Forms
    $b = #{bounds}
    $bmp = New-Object Drawing.Bitmap $b.Width, $b.Height
    $g = [Drawing.Graphics]::FromImage($bmp)
    $g.CopyFromScreen($b.Location, [Drawing.Point]::Empty, $b.Size)
    $bmp.Save('#{win_path}', [Drawing.Imaging.ImageFormat]::Png)
    $g.Dispose(); $bmp.Dispose()
    """

    case ps(script, "Screenshot") do
      :ok -> {:ok, path}
      {:error, _} = err -> err
    end
  end

  @impl true
  def click(x, y), do: ps(mouse_script(x, y, "0x02", "0x04"), "Click")

  @impl true
  def double_click(x, y) do
    with :ok <- ps(mouse_script(x, y, "0x02", "0x04"), "Double click") do
      ps(mouse_script(x, y, "0x02", "0x04"), "Double click")
    end
  end

  @impl true
  def move_mouse(x, y), do: ps(move_script(x, y), "Move mouse")

  @impl true
  def drag(fx, fy, tx, ty) do
    script = """
    #{user32()}
    [Win.U]::SetCursorPos(#{fx}, #{fy})
    [Win.U]::mouse_event(0x02, 0, 0, 0, 0)
    [Win.U]::SetCursorPos(#{tx}, #{ty})
    [Win.U]::mouse_event(0x04, 0, 0, 0, 0)
    """

    ps(script, "Drag")
  end

  @impl true
  def type_text(text) do
    script = """
    Add-Type -AssemblyName System.Windows.Forms
    [System.Windows.Forms.SendKeys]::SendWait('#{sendkeys_escape(text)}')
    """

    ps(script, "Type")
  end

  @impl true
  def key_press(combo) do
    script = """
    Add-Type -AssemblyName System.Windows.Forms
    [System.Windows.Forms.SendKeys]::SendWait('#{sendkeys_combo(combo)}')
    """

    ps(script, "Key press")
  end

  @impl true
  def scroll(direction, amount) do
    steps = amount || 3

    delta =
      case direction do
        "up" -> 120 * steps
        "down" -> -120 * steps
        _ -> 0
      end

    if delta == 0 do
      {:error, "Windows scroll supports up/down only"}
    else
      script = """
      #{user32()}
      [Win.U]::mouse_event(0x0800, 0, 0, #{delta}, 0)
      """

      ps(script, "Scroll")
    end
  end

  @impl true
  def get_tree do
    case run_powershell(tree_script(), merge_stderr: false, timeout_ms: 20_000) do
      {:ok, out} ->
        parse_uia_json(out)

      {:error, :no_powershell} ->
        {:error, "Windows accessibility tree requires PowerShell"}

      {:error, {:exit, code, out}} ->
        {:error, "UIA tree failed (exit #{code}): #{String.slice(String.trim(out), 0, 200)}"}

      {:error, {:timeout, _out}} ->
        {:error, "UIA tree walk timed out"}

      {:error, reason} ->
        {:error, "UIA tree failed: #{inspect(reason)}"}
    end
  end

  @doc "Capability list advertised by the capability-aware prompt helper."
  def supported_actions, do: @supported_actions

  @doc "UIA snapshot (same tree as get_tree; params ignored for now)."
  def snapshot(_params \\ %{}), do: get_tree()

  @doc """
  Perform a semantic UIA action on an element map from `get_tree/0`.

  Supports `:press` (Invoke / Toggle / SelectionItem pattern) and
  `:set_value` (ValuePattern) at the element's bounding-box center.
  """
  def perform_element(element, :press, _value) do
    with {:ok, cx, cy} <- element_center(element) do
      ps(press_script(cx, cy), "Press element")
    end
  end

  def perform_element(element, :set_value, value) when is_binary(value) do
    with {:ok, cx, cy} <- element_center(element) do
      ps(set_value_script(cx, cy, value), "Set value")
    end
  end

  def perform_element(_element, _action, _value),
    do: {:error, "Unsupported UIA element action"}

  @doc "Set an element value by element map or by coordinates."
  def set_value(%{"element" => element, "text" => text}) when is_binary(text),
    do: perform_element(element, :set_value, text)

  def set_value(%{"x" => x, "y" => y, "text" => text})
      when is_number(x) and is_number(y) and is_binary(text),
      do: ps(set_value_script(round(x), round(y), text), "Set value")

  def set_value(_), do: {:error, "set_value on Windows requires element or x,y plus text"}

  @doc "List top-level windows via UIA."
  def list_windows do
    case run_powershell(windows_script(), merge_stderr: false, timeout_ms: 15_000) do
      {:ok, out} ->
        parse_windows_json(out)

      {:error, :no_powershell} ->
        {:error, "list_windows requires PowerShell"}

      {:error, {:exit, code, out}} ->
        {:error, "list_windows failed (exit #{code}): #{String.slice(String.trim(out), 0, 200)}"}

      {:error, {:timeout, _out}} ->
        {:error, "list_windows timed out"}

      {:error, reason} ->
        {:error, "list_windows failed: #{inspect(reason)}"}
    end
  end

  # ── Pure UIA parsers / script builders (tested without Windows) ───────

  @doc false
  def tree_script(max_depth \\ 10, max_elements \\ 200) do
    """
    Add-Type -AssemblyName UIAutomationClient
    Add-Type -AssemblyName UIAutomationTypes
    $walker = [System.Windows.Automation.TreeWalker]::ControlViewWalker
    $root = [System.Windows.Automation.AutomationElement]::FocusedElement
    if ($root -eq $null) { $root = [System.Windows.Automation.AutomationElement]::RootElement }
    $top = $root
    for ($i = 0; $i -lt 20; $i++) {
      if ($top -eq $null) { break }
      if ($top.Current.ControlType.ProgrammaticName -eq 'ControlType.Window') { break }
      $parent = $walker.GetParent($top)
      if ($parent -eq $null -or $parent.Current.ControlType.ProgrammaticName -eq 'ControlType.Desktop') { break }
      $top = $parent
    }
    if ($top -eq $null) { $top = [System.Windows.Automation.AutomationElement]::RootElement }
    $script:out = New-Object System.Collections.ArrayList
    $script:maxElements = #{max_elements}
    $script:maxDepth = #{max_depth}
    function Get-UiaActions($el) {
      $actions = @()
      try {
        foreach ($p in $el.GetSupportedPatterns()) {
          $n = $p.ProgrammaticName
          if ($n -match 'Invoke') { $actions += 'AXPress' }
          if ($n -match 'Value') { $actions += 'AXValue' }
          if ($n -match 'Toggle') { $actions += 'AXPress' }
          if ($n -match 'SelectionItem') { $actions += 'AXPress' }
        }
      } catch {}
      return @($actions | Select-Object -Unique)
    }
    function Walk-Uia($el, $depth, $path) {
      if ($depth -gt $script:maxDepth -or $script:out.Count -ge $script:maxElements) { return }
      try {
        $c = $el.Current
        $rect = $c.BoundingRectangle
        $value = ''
        if (-not $c.IsPassword) {
          $vp = $null
          if ($el.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern, [ref]$vp)) {
            $value = [string]$vp.Current.Value
          }
        }
        $rid = @()
        try { $rid = @($c.GetRuntimeId()) } catch {}
        $obj = [ordered]@{
          role = [string]$c.ControlType.ProgrammaticName
          name = [string]$c.Name
          value = $value
          x = [int]$rect.X
          y = [int]$rect.Y
          width = [int]$rect.Width
          height = [int]$rect.Height
          pid = [int]$c.ProcessId
          path = @($path)
          identifier = [string]$c.AutomationId
          actions = @(Get-UiaActions $el)
          enabled = [bool]$c.IsEnabled
          focused = [bool]$c.HasKeyboardFocus
          selected = [bool]$c.IsSelectionItemPatternAvailable
          password = [bool]$c.IsPassword
          runtime_id = @($rid)
        }
        [void]$script:out.Add($obj)
      } catch {}
      $child = $null
      try { $child = $walker.GetFirstChild($el) } catch {}
      $idx = 0
      while ($child -ne $null -and $script:out.Count -lt $script:maxElements) {
        Walk-Uia $child ($depth + 1) ($path + @($idx))
        try { $child = $walker.GetNextSibling($child) } catch { $child = $null }
        $idx++
      }
    }
    Walk-Uia $top 0 @()
    if ($script:out.Count -eq 0) { '[]' } else { $script:out | ConvertTo-Json -Depth 6 -Compress }
    """
  end

  @doc false
  def press_script(cx, cy) do
    """
    Add-Type -AssemblyName UIAutomationClient
    Add-Type -AssemblyName UIAutomationTypes
    $el = [System.Windows.Automation.AutomationElement]::FromPoint((New-Object System.Windows.Point(#{cx}, #{cy})))
    $p = $null
    for ($i = 0; $i -lt 4 -and $el -ne $null; $i++) {
      if ($el.TryGetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern, [ref]$p)) { $p.Invoke(); exit 0 }
      if ($el.TryGetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern, [ref]$p)) { $p.Toggle(); exit 0 }
      if ($el.TryGetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern, [ref]$p)) { $p.Select(); exit 0 }
      $el = [System.Windows.Automation.TreeWalker]::ControlViewWalker.GetParent($el)
    }
    exit 2
    """
  end

  @doc false
  def set_value_script(cx, cy, text) do
    escaped = String.replace(to_string(text), "'", "''")

    """
    Add-Type -AssemblyName UIAutomationClient
    Add-Type -AssemblyName UIAutomationTypes
    $el = [System.Windows.Automation.AutomationElement]::FromPoint((New-Object System.Windows.Point(#{cx}, #{cy})))
    $p = $null
    for ($i = 0; $i -lt 4 -and $el -ne $null; $i++) {
      if ($el.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern, [ref]$p)) {
        $p.SetValue('#{escaped}')
        exit 0
      }
      $el = [System.Windows.Automation.TreeWalker]::ControlViewWalker.GetParent($el)
    }
    exit 2
    """
  end

  @doc false
  def windows_script do
    """
    Add-Type -AssemblyName UIAutomationClient
    Add-Type -AssemblyName UIAutomationTypes
    $root = [System.Windows.Automation.AutomationElement]::RootElement
    $cond = New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Window)
    $wins = $root.FindAll([System.Windows.Automation.TreeScope]::Children, $cond)
    $out = @()
    foreach ($w in $wins) {
      try {
        $c = $w.Current
        $r = $c.BoundingRectangle
        $out += [ordered]@{
          id = [string]$c.NativeWindowHandle
          title = [string]$c.Name
          app = [string]$c.ProcessId
          x = [int]$r.X
          y = [int]$r.Y
          width = [int]$r.Width
          height = [int]$r.Height
        }
      } catch {}
    }
    if ($out.Count -eq 0) { '[]' } else { $out | ConvertTo-Json -Depth 4 -Compress }
    """
  end

  @doc "Parse UIA JSON (array or single object) into Accessibility-compatible maps."
  def parse_uia_json(json) when is_binary(json) do
    case Jason.decode(String.trim(json)) do
      {:ok, list} when is_list(list) -> {:ok, Enum.map(list, &normalize_uia/1)}
      {:ok, map} when is_map(map) -> {:ok, [normalize_uia(map)]}
      {:ok, nil} -> {:ok, []}
      {:error, _} -> {:error, "UIA JSON parse error: #{String.slice(json, 0, 200)}"}
      _ -> {:error, "UIA JSON parse error: #{String.slice(json, 0, 200)}"}
    end
  end

  def parse_uia_json(_), do: {:error, "UIA JSON parse error: output is not a string"}

  @doc "Parse the list_windows JSON into window maps."
  def parse_windows_json(json) when is_binary(json) do
    case Jason.decode(String.trim(json)) do
      {:ok, list} when is_list(list) ->
        {:ok, Enum.map(list, &normalize_window/1)}

      {:ok, map} when is_map(map) ->
        {:ok, [normalize_window(map)]}

      {:ok, nil} ->
        {:ok, []}

      _ ->
        {:error, "Windows JSON parse error: #{String.slice(json, 0, 200)}"}
    end
  end

  def parse_windows_json(_), do: {:error, "Windows JSON parse error: output is not a string"}

  @doc "Normalize a UIA ControlType programmatic name to an OSA accessibility role."
  def normalize_uia_role(role) when is_binary(role) do
    raw =
      role
      |> String.trim()
      |> String.replace(~r/^ControlType\./i, "")
      |> String.downcase()

    case raw do
      "button" -> "button"
      "edit" -> "textfield"
      "text" -> "statictext"
      "checkbox" -> "checkbox"
      "radiobutton" -> "radio"
      "combobox" -> "combobox"
      "menuitem" -> "menuitem"
      "tabitem" -> "tab"
      "listitem" -> "listitem"
      "hyperlink" -> "link"
      "window" -> "window"
      "pane" -> "pane"
      "document" -> "document"
      "slider" -> "slider"
      "spinner" -> "incrementor"
      "treeitem" -> "treeitem"
      "togglebutton" -> "toggle"
      "splitbutton" -> "button"
      "menubar" -> "menubar"
      "toolbar" -> "toolbar"
      "dataitem" -> "dataitem"
      "header" -> "header"
      "image" -> "image"
      "list" -> "list"
      "group" -> "group"
      "calendar" -> "calendar"
      "custom" -> "custom"
      other -> other
    end
  end

  def normalize_uia_role(_), do: "unknown"

  defp normalize_uia(raw) when is_map(raw) do
    password = raw["password"] == true

    %{
      role: normalize_uia_role(raw["role"] || raw["control_type"] || raw["ControlType"]),
      name: to_string(raw["name"] || ""),
      value: if(password, do: "", else: to_string(raw["value"] || "")),
      x: to_int(raw["x"]),
      y: to_int(raw["y"]),
      width: to_int(raw["width"]),
      height: to_int(raw["height"]),
      pid: to_int_or_nil(raw["pid"]),
      path: List.wrap(raw["path"]),
      identifier: to_string(raw["identifier"] || raw["automation_id"] || ""),
      actions: normalize_actions(raw["actions"]),
      enabled: raw["enabled"],
      focused: raw["focused"],
      selected: raw["selected"],
      runtime_id: List.wrap(raw["runtime_id"])
    }
  end

  defp normalize_window(raw) when is_map(raw) do
    %{
      "id" => to_string(raw["id"] || raw["hwnd"] || ""),
      "title" => to_string(raw["title"] || raw["name"] || ""),
      "app" => to_string(raw["app"] || raw["pid"] || ""),
      "x" => to_int(raw["x"]),
      "y" => to_int(raw["y"]),
      "width" => to_int(raw["width"]),
      "height" => to_int(raw["height"])
    }
  end

  defp normalize_actions(actions) do
    actions
    |> List.wrap()
    |> Enum.filter(&is_binary/1)
    |> Enum.flat_map(fn
      a when a in ["AXPress", "AXValue"] -> [a]
      a when a in ["InvokePattern", "TogglePattern", "SelectionItemPattern"] -> ["AXPress"]
      "ValuePattern" -> ["AXValue"]
      _ -> []
    end)
    |> Enum.uniq()
  end

  defp to_int(v) when is_integer(v), do: v
  defp to_int(v) when is_float(v), do: round(v)
  defp to_int(v) when is_binary(v), do: parse_int(v)
  defp to_int(_), do: 0

  defp to_int_or_nil(nil), do: nil
  defp to_int_or_nil(v) when is_integer(v), do: v
  defp to_int_or_nil(v) when is_float(v), do: round(v)
  defp to_int_or_nil(v) when is_binary(v), do: parse_int(v)
  defp to_int_or_nil(_), do: nil

  defp parse_int(v) do
    case Integer.parse(String.trim(v)) do
      {n, _} -> n
      :error -> 0
    end
  end

  defp element_center(element) when is_map(element) do
    x = Map.get(element, :x) || Map.get(element, "x") || 0
    y = Map.get(element, :y) || Map.get(element, "y") || 0
    w = Map.get(element, :width) || Map.get(element, "width") || 0
    h = Map.get(element, :height) || Map.get(element, "height") || 0

    if is_number(w) and is_number(h) and w > 0 and h > 0 do
      {:ok, round(x + w / 2), round(y + h / 2)}
    else
      {:error, "Element has no bounding box"}
    end
  end

  # ── Extended callbacks ───────────────────────────────────────────────

  def right_click(%{"x" => x, "y" => y}) when is_integer(x) and is_integer(y),
    do: ps(mouse_script(x, y, "0x08", "0x10"), "Right click")

  def right_click(_), do: {:error, "right_click on Windows requires x,y coordinates"}

  def middle_click(x, y), do: ps(mouse_script(x, y, "0x20", "0x40"), "Middle click")

  def wait(seconds) do
    Process.sleep(trunc(max(0, min(seconds || 1, 30)) * 1000))
    :ok
  end

  def clipboard_get, do: ps_out("Get-Clipboard -Raw")

  def clipboard_set(text) when is_binary(text) do
    ps("Set-Clipboard -Value '#{String.replace(text, "'", "''")}'", "Clipboard set")
  end

  def clipboard_clear, do: ps("Set-Clipboard -Value ''", "Clipboard clear")

  def launch(app) when is_binary(app) do
    if AppAllowlist.allowed?(app) do
      case ps("Start-Process '#{String.replace(app, "'", "''")}'", "Launch") do
        :ok ->
          Process.sleep(1500)
          :ok

        err ->
          err
      end
    else
      {:error, "'#{app}' is not in the allowed application list"}
    end
  end

  # ── Private ──────────────────────────────────────────────────────────

  defp region(opts), do: Map.get(opts, "region") || Map.get(opts, :region)

  defp user32 do
    ~s/Add-Type -MemberDefinition '[DllImport("user32.dll")]public static extern bool SetCursorPos(int x,int y);[DllImport("user32.dll")]public static extern void mouse_event(int f,int dx,int dy,int d,int e);' -Name U -Namespace Win | Out-Null/
  end

  defp mouse_script(x, y, down, up) do
    """
    #{user32()}
    [Win.U]::SetCursorPos(#{x}, #{y})
    [Win.U]::mouse_event(#{down}, 0, 0, 0, 0)
    [Win.U]::mouse_event(#{up}, 0, 0, 0, 0)
    """
  end

  defp move_script(x, y) do
    """
    #{user32()}
    [Win.U]::SetCursorPos(#{x}, #{y})
    """
  end

  defp sendkeys_escape(text) do
    text
    |> String.replace("'", "''")
    |> String.graphemes()
    |> Enum.map_join(fn
      c when c in ["{", "}", "(", ")", "+", "^", "%", "~", "[", "]"] -> "{#{c}}"
      c -> c
    end)
  end

  defp sendkeys_combo(combo) do
    parts = combo |> String.downcase() |> String.split("+", trim: true)
    mods = Enum.drop(parts, -1)
    key = List.last(parts)
    prefix = Enum.map_join(mods, &sendkeys_mod/1)
    prefix <> sendkeys_key(key)
  end

  defp sendkeys_mod(m) when m in ["ctrl", "control"], do: "^"
  defp sendkeys_mod(m) when m in ["alt", "option"], do: "%"
  defp sendkeys_mod("shift"), do: "+"
  defp sendkeys_mod(_), do: ""

  defp sendkeys_key(key), do: Map.get(@sendkeys_keys, key, key)

  defp powershell, do: System.find_executable("pwsh") || System.find_executable("powershell")

  defp ps(script, label) do
    case run_powershell(script, merge_stderr: true) do
      {:ok, _out} ->
        :ok

      {:error, :no_powershell} ->
        {:error, "#{label} requires PowerShell"}

      {:error, {:exit, code, out}} ->
        {:error, "#{label} failed (exit #{code}): #{String.trim(out)}"}

      {:error, reason} ->
        {:error, "#{label} failed: #{inspect(reason)}"}
    end
  end

  defp ps_out(script) do
    case run_powershell(script, merge_stderr: false) do
      {:ok, out} ->
        {:ok, out}

      {:error, :no_powershell} ->
        {:error, "PowerShell not found"}

      {:error, {:exit, code, out}} ->
        {:error, "PowerShell read failed (exit #{code}): #{String.trim(out)}"}

      {:error, reason} ->
        {:error, "PowerShell read failed: #{inspect(reason)}"}
    end
  end

  defp run_powershell(script, opts) do
    case powershell() do
      nil -> {:error, :no_powershell}
      exe -> run_hidden(exe, ["-NoProfile", "-NonInteractive", "-Command", script], opts)
    end
  end

  @doc false
  # `System.cmd/3` gives Erlang no way to suppress the console window, so every
  # keystroke, key combo and clipboard write flashed a PowerShell console and
  # STOLE FOCUS — which breaks SendKeys, because the keystrokes then land in
  # whatever window grabbed focus instead of the intended target. `Port.open/2`
  # accepts `:hide`, which maps to CREATE_NO_WINDOW on Windows and is a no-op
  # elsewhere. Exposed so the option set can be asserted on.
  @spec port_opts(keyword()) :: list()
  def port_opts(opts \\ []) do
    base = [:binary, :exit_status, :hide]
    if Keyword.get(opts, :merge_stderr, true), do: base ++ [:stderr_to_stdout], else: base
  end

  @doc false
  # Run `exe` with `args` in a hidden console, collecting output until exit.
  # Returns {:ok, output} | {:error, {:exit, code, output}} | {:error, reason}.
  @spec run_hidden(String.t(), [String.t()], keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def run_hidden(exe, args, opts \\ []) do
    timeout = Keyword.get(opts, :timeout_ms, @ps_timeout_ms)
    port = Port.open({:spawn_executable, exe}, port_opts(opts) ++ [args: args])
    collect_output(port, "", System.monotonic_time(:millisecond) + timeout)
  rescue
    e -> {:error, {:spawn_failed, Exception.message(e)}}
  end

  defp collect_output(port, acc, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      close_port(port)
      {:error, {:timeout, acc}}
    else
      receive do
        {^port, {:data, data}} -> collect_output(port, acc <> data, deadline)
        {^port, {:exit_status, 0}} -> {:ok, acc}
        {^port, {:exit_status, code}} -> {:error, {:exit, code, acc}}
      after
        remaining ->
          close_port(port)
          {:error, {:timeout, acc}}
      end
    end
  end

  defp close_port(port) do
    Port.close(port)
    :ok
  catch
    _, _ -> :ok
  end
end
