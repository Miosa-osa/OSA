defmodule OptimalSystemAgent.Tools.Builtins.ComputerUse.CapabilitiesTest do
  use ExUnit.Case, async: true

  alias OptimalSystemAgent.Tools.Builtins.ComputerUse.Adapters.{LinuxWayland, Windows}
  alias OptimalSystemAgent.Tools.Builtins.ComputerUse.Capabilities

  defmodule MinimalAdapter do
    def screenshot(_opts \\ %{}), do: {:ok, "/tmp/x.png"}
    def click(_x, _y), do: :ok
    def double_click(_x, _y), do: :ok
    def type_text(_text), do: :ok
    def key_press(_combo), do: :ok
    def scroll(_dir, _amount), do: :ok
    def move_mouse(_x, _y), do: :ok
    def drag(_fx, _fy, _tx, _ty), do: :ok
    def get_tree, do: {:ok, []}
  end

  defmodule NoTreeAdapter do
    def screenshot(_opts \\ %{}), do: {:ok, "/tmp/x.png"}
    def click(_x, _y), do: :ok
    def double_click(_x, _y), do: :ok
    def type_text(_text), do: :ok
    def key_press(_combo), do: :ok
    def scroll(_dir, _amount), do: :ok
    def move_mouse(_x, _y), do: :ok
    def drag(_fx, _fy, _tx, _ty), do: :ok
  end

  defmodule DeclaredAdapter do
    def supported_actions, do: ["screenshot", "click", "get_tree", "right_click"]
    def screenshot(_opts \\ %{}), do: {:ok, "/tmp/x.png"}
    def click(_x, _y), do: :ok
    def get_tree, do: {:ok, []}
    def right_click(_), do: :ok
  end

  describe "capability inference" do
    test "only advertises actions the adapter exports" do
      actions = Capabilities.supported_actions(MinimalAdapter)

      for a <- ~w(screenshot click double_click type key scroll move_mouse drag get_tree) do
        assert a in actions
      end

      assert "left_click" in actions
      assert "mouse_move" in actions
      assert "left_click_drag" in actions
      assert "act" in actions
      assert "find" in actions
      assert "wait_for" in actions
      assert "settle" in actions

      for a <- ~w(right_click list_windows focus_window clipboard_get snapshot set_value cursor) do
        refute a in actions
      end
    end

    test "tree-based composites disappear without get_tree" do
      actions = Capabilities.supported_actions(NoTreeAdapter)

      assert "screenshot" in actions
      assert "click" in actions
      refute "get_tree" in actions
      refute "find" in actions
      refute "wait_for" in actions
      refute "settle" in actions
    end

    test "supported_actions/0 declaration overrides inference" do
      actions = Capabilities.supported_actions(DeclaredAdapter)

      assert Enum.sort(actions) ==
               Enum.sort(
                 ~w(screenshot click get_tree right_click left_click act find wait_for settle)
               )
    end

    test "supported?/2 answers per action" do
      assert Capabilities.supported?("screenshot", MinimalAdapter)
      assert Capabilities.supported?("left_click", MinimalAdapter)
      refute Capabilities.supported?("right_click", MinimalAdapter)
    end
  end

  describe "capability-aware descriptions and prompts" do
    test "description names only supported actions" do
      text = Capabilities.description(MinimalAdapter)

      assert text =~ "Supported actions on this backend:"
      assert text =~ "screenshot"
      assert text =~ "get_tree"
      refute text =~ "right_click"
      refute text =~ "list_windows"
      refute text =~ "clipboard_get"
    end

    test "description switches to visual mode without an accessibility tree" do
      text = Capabilities.description(NoTreeAdapter)

      assert text =~ "no accessibility tree"
      refute text =~ "get_tree"
      refute text =~ "find"
    end

    test "prompt includes accessibility guidance only when get_tree exists" do
      with_tree = Capabilities.prompt(MinimalAdapter)
      assert with_tree =~ "ACCESSIBILITY FIRST"
      assert with_tree =~ "get_tree"
      assert with_tree =~ "Supported actions on this backend:"
      refute with_tree =~ "right_click"

      without_tree = Capabilities.prompt(NoTreeAdapter)
      assert without_tree =~ "VISUAL MODE"
      assert without_tree =~ "screenshot"
      refute without_tree =~ "ACCESSIBILITY FIRST"
      refute without_tree =~ "get_tree"
    end

    test "unknown platform yields an empty capability set" do
      cap = Capabilities.for_platform(:unknown)
      assert cap.adapter == nil
      assert cap.actions == []
      assert cap.unsupported != []
      assert Capabilities.description(:unknown) =~ "unknown platform"
    end
  end

  describe "real adapters" do
    test "Windows exposes UIA tree, snapshot, list_windows, set_value and semantic press" do
      cap = Capabilities.for_adapter(Windows)

      for a <- ~w(screenshot click type key get_tree snapshot list_windows set_value right_click) do
        assert a in cap.actions
      end

      refute "hold_key" in cap.actions
      refute "list_tabs" in cap.actions
      refute "focus_window" in cap.actions
      assert cap.accessibility_tree
      assert cap.semantic_press
    end

    test "Wayland exposes AT-SPI2 tree but not scroll/cursor/window manager actions" do
      cap = Capabilities.for_adapter(LinuxWayland)

      assert "get_tree" in cap.actions
      assert "snapshot" in cap.actions
      assert "find" in cap.actions
      refute "scroll" in cap.actions
      refute "cursor" in cap.actions
      refute "list_windows" in cap.actions
      refute cap.semantic_press
    end

    test "for_platform resolves the adapter module" do
      cap = Capabilities.for_platform(:windows)
      assert cap.adapter == Windows
      assert cap.platform == :windows
      assert "get_tree" in cap.actions
    end
  end
end
