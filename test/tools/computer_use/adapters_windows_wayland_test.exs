defmodule OptimalSystemAgent.Tools.Builtins.ComputerUse.AdaptersWindowsWaylandTest do
  use ExUnit.Case, async: false

  alias OptimalSystemAgent.Tools.Builtins.ComputerUse.Adapters.{LinuxWayland, Windows}

  @uia_fixture """
  [
    {"role":"ControlType.Button","name":"Save","value":"","x":10,"y":20,"width":80,"height":30,
     "pid":123,"path":[0,1],"identifier":"saveBtn","actions":["InvokePattern"],"enabled":true,
     "focused":false,"selected":false,"password":false,"runtime_id":[42,7]},
    {"role":"ControlType.Edit","name":"Email","value":"a@b.co","x":100,"y":40,"width":200,"height":25,
     "pid":123,"path":[0,2],"identifier":"email","actions":["ValuePattern"],"enabled":true,
     "focused":true,"selected":false,"password":false,"runtime_id":[42,8]},
    {"role":"ControlType.Edit","name":"Password","value":"hunter2","x":100,"y":70,"width":200,"height":25,
     "pid":123,"path":[0,3],"identifier":"pw","actions":["ValuePattern"],"enabled":true,
     "focused":false,"selected":false,"password":true,"runtime_id":[42,9]},
    {"role":"ControlType.Hyperlink","name":"Help","value":"","x":1,"y":2,"width":10,"height":10,
     "pid":123,"path":[0,4],"identifier":"","actions":[],"enabled":true,"focused":false,
     "selected":false,"password":false,"runtime_id":[42,10]},
    {"role":"ControlType.CheckBox","name":"Remember me","value":"","x":100,"y":100,"width":20,"height":20,
     "pid":123,"path":[0,5],"identifier":"","actions":["TogglePattern"],"enabled":true,"focused":false,
     "selected":true,"password":false,"runtime_id":[42,11]},
    {"role":"ControlType.SplitButton","name":"More","value":"","x":1,"y":1,"width":10,"height":10,
     "pid":123,"path":[0,6],"identifier":"","actions":[],"enabled":false,"focused":false,
     "selected":false,"password":false,"runtime_id":[42,12]}
  ]
  """

  describe "Windows UIA parser" do
    test "parses a JSON array into Accessibility-compatible elements" do
      assert {:ok, elements} = Windows.parse_uia_json(@uia_fixture)
      assert length(elements) == 6

      save = Enum.find(elements, &(&1.name == "Save"))
      assert save.role == "button"
      assert save.actions == ["AXPress"]
      assert save.pid == 123
      assert save.x == 10 and save.y == 20 and save.width == 80 and save.height == 30
      assert save.identifier == "saveBtn"
      assert save.runtime_id == [42, 7]
      assert save.enabled == true

      email = Enum.find(elements, &(&1.name == "Email"))
      assert email.role == "textfield"
      assert email.value == "a@b.co"
      assert email.actions == ["AXValue"]
      assert email.focused == true

      password = Enum.find(elements, &(&1.name == "Password"))
      assert password.value == ""

      help = Enum.find(elements, &(&1.name == "Help"))
      assert help.role == "link"

      remember = Enum.find(elements, &(&1.name == "Remember me"))
      assert remember.role == "checkbox"
      assert remember.actions == ["AXPress"]
      assert remember.selected == true

      more = Enum.find(elements, &(&1.name == "More"))
      assert more.role == "button"
      assert more.enabled == false
    end

    test "accepts a single JSON object as a one-element tree" do
      assert {:ok, [el]} =
               Windows.parse_uia_json(~s({"role":"ControlType.Edit","name":"Only","x":1.5,"y":2}))

      assert el.role == "textfield"
      assert el.name == "Only"
      assert el.x == 2
      assert el.y == 2
    end

    test "reports invalid JSON clearly" do
      assert {:error, msg} = Windows.parse_uia_json("not json")
      assert msg =~ "UIA JSON parse error"
    end

    test "normalizes UIA control types to OSA roles" do
      assert Windows.normalize_uia_role("ControlType.Button") == "button"
      assert Windows.normalize_uia_role("ControlType.Edit") == "textfield"
      assert Windows.normalize_uia_role("ControlType.RadioButton") == "radio"
      assert Windows.normalize_uia_role("ControlType.TabItem") == "tab"
      assert Windows.normalize_uia_role("ControlType.ToggleButton") == "toggle"
      assert Windows.normalize_uia_role("ControlType.Spinner") == "incrementor"
      assert Windows.normalize_uia_role("ControlType.Window") == "window"
      assert Windows.normalize_uia_role("ControlType.Text") == "statictext"
      assert Windows.normalize_uia_role(nil) == "unknown"
    end
  end

  describe "Windows list_windows parser" do
    test "parses a JSON array of windows" do
      json =
        ~s([{"id":"100","title":"Untitled - Notepad","app":"4242","x":0,"y":0,"width":800,"height":600}])

      assert {:ok, [win]} = Windows.parse_windows_json(json)
      assert win["id"] == "100"
      assert win["title"] == "Untitled - Notepad"
      assert win["app"] == "4242"
      assert win["width"] == 800
    end

    test "parses a single window object" do
      assert {:ok, [win]} = Windows.parse_windows_json(~s({"id":7,"title":"Only"}))
      assert win["id"] == "7"
      assert win["title"] == "Only"
    end
  end

  describe "Windows PowerShell script builders (never executed here)" do
    test "tree script embeds limits and UIA assemblies" do
      script = Windows.tree_script(6, 42)
      assert script =~ "UIAutomationClient"
      assert script =~ "$script:maxDepth = 6"
      assert script =~ "$script:maxElements = 42"
      assert script =~ "ConvertTo-Json"
      assert script =~ "ValuePattern"
      assert script =~ "IsPassword"
    end

    test "press script targets the point and tries invoke/toggle/selection" do
      script = Windows.press_script(120, 240)
      assert script =~ "FromPoint"
      assert script =~ "Point(120, 240)"
      assert script =~ "InvokePattern"
      assert script =~ "TogglePattern"
      assert script =~ "SelectionItemPattern"
    end

    test "set_value script escapes single quotes" do
      script = Windows.set_value_script(5, 6, "it's ok")
      assert script =~ "Point(5, 6)"
      assert script =~ "ValuePattern"
      assert script =~ "SetValue('it''s ok')"
    end

    test "windows script lists top-level windows" do
      script = Windows.windows_script()
      assert script =~ "ControlType]::Window"
      assert script =~ "NativeWindowHandle"
    end

    test "perform_element rejects an element without a bounding box without spawning PowerShell" do
      assert {:error, msg} =
               Windows.perform_element(%{x: 0, y: 0, width: 0, height: 0}, :press, nil)

      assert msg =~ "bounding box"
    end
  end

  describe "Wayland AT-SPI2" do
    test "parses helper JSON into element maps" do
      json =
        ~s([{"role":"button","name":"Save","x":500,"y":300,"width":80,"height":30},{"role":"textfield","name":"Email","x":200,"y":150,"width":200,"height":25}])

      assert {:ok, [save, email]} = LinuxWayland.parse_atspi_json(json)
      assert save.role == "button"
      assert save.name == "Save"
      assert save.x == 500 and save.y == 300 and save.width == 80 and save.height == 30
      assert save.actions == []
      assert email.role == "textfield"
      assert email.name == "Email"
    end

    test "handles a single object and invalid JSON" do
      assert {:ok, [el]} = LinuxWayland.parse_atspi_json(~s({"role":"button","name":"One"}))
      assert el.name == "One"

      assert {:error, msg} = LinuxWayland.parse_atspi_json("oops")
      assert msg =~ "AT-SPI2"
    end

    test "get_tree reports an honest error when no accessibility bus address is present" do
      prev_atspi = System.get_env("AT_SPI_BUS_ADDRESS")
      prev_dbus = System.get_env("DBUS_SESSION_BUS_ADDRESS")

      on_exit(fn ->
        restore_env("AT_SPI_BUS_ADDRESS", prev_atspi)
        restore_env("DBUS_SESSION_BUS_ADDRESS", prev_dbus)
      end)

      System.delete_env("AT_SPI_BUS_ADDRESS")
      System.delete_env("DBUS_SESSION_BUS_ADDRESS")

      refute LinuxWayland.atspi_bus_available?()
      assert {:error, msg} = LinuxWayland.get_tree()
      assert msg =~ "AT-SPI2"
      assert msg =~ "screenshots"
    end

    test "declares capability list excluding unsupported scroll/cursor" do
      actions = LinuxWayland.supported_actions()
      assert "get_tree" in actions
      assert "snapshot" in actions
      refute "scroll" in actions
      refute "cursor" in actions
      refute "list_windows" in actions
    end

    defp restore_env(name, nil), do: System.delete_env(name)
    defp restore_env(name, value), do: System.put_env(name, value)
  end
end
