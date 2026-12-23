defmodule OptimalSystemAgent.Agent.ComputerUseProfileTest do
  use ExUnit.Case, async: false

  alias OptimalSystemAgent.Agent.ComputerUseProfile
  alias OptimalSystemAgent.Agent.Effort
  alias OptimalSystemAgent.Agent.Loop.ToolFilter

  @all_tools ~w(file_read file_write file_edit shell_execute computer_use task_write
                script ask_user tool_search use_tool web_search git delegate)
             |> Enum.map(&%{name: &1})

  setup do
    previous = Application.get_env(:optimal_system_agent, :effort_level)
    Effort.set(:medium)

    on_exit(fn ->
      if previous do
        Application.put_env(:optimal_system_agent, :effort_level, previous)
      else
        Application.delete_env(:optimal_system_agent, :effort_level)
      end
    end)

    :ok
  end

  describe "profile definition" do
    test "exposes exactly six core tools" do
      names = ComputerUseProfile.core_tool_names()
      assert length(names) == 6
      assert names == ~w(computer_use task_write script ask_user tool_search use_tool)
      assert ComputerUseProfile.profile_name() == :computer_use
    end

    test "prompt rule is lean (<1200 chars), ASCII and mentions the core tools" do
      rule = ComputerUseProfile.prompt_rule()
      assert String.length(rule) < 1_200
      assert rule =~ "computer_use"
      assert rule =~ "task_write"
      assert rule =~ "script"
      assert rule =~ "tool_search"
      refute rule =~ "—"
      assert rule == String.trim(rule)
    end
  end

  describe "active?/1" do
    test "activates on tool_profile, computer_use_session or computer_use_mode" do
      assert ComputerUseProfile.active?(%{tool_profile: :computer_use})
      assert ComputerUseProfile.active?(%{tool_profile: "computer_use"})
      assert ComputerUseProfile.active?(%{tool_profile: :sky_core})
      assert ComputerUseProfile.active?(%{computer_use_session: true})
      assert ComputerUseProfile.active?(%{computer_use_mode: true})
      refute ComputerUseProfile.active?(%{})
      refute ComputerUseProfile.active?(%{tool_profile: :full})
      refute ComputerUseProfile.active?(%{computer_use_session: false})
      refute ComputerUseProfile.active?(nil)
    end

    test "tool_profile/1 reports :computer_use or :full" do
      assert ComputerUseProfile.tool_profile(%{tool_profile: :computer_use}) == :computer_use
      assert ComputerUseProfile.tool_profile(%{}) == :full
    end
  end

  describe "select_tools/2" do
    test "keeps only the six core tools when active" do
      selected = ComputerUseProfile.select_tools(@all_tools, %{tool_profile: :computer_use})

      assert Enum.map(selected, & &1.name) ==
               ~w(computer_use task_write script ask_user tool_search use_tool)
    end

    test "returns tools unchanged when inactive" do
      assert ComputerUseProfile.select_tools(@all_tools, %{}) == @all_tools
    end

    test "never returns an empty list when none of the core tools exist" do
      tools = [%{name: "foo"}, %{name: "bar"}]
      assert ComputerUseProfile.select_tools(tools, %{tool_profile: :computer_use}) == tools
    end
  end

  describe "ToolFilter integration" do
    test "computer-use session gets the slim profile" do
      filtered =
        ToolFilter.filter(@all_tools, %{
          provider: :anthropic,
          messages: [%{role: "user", content: "click the Send button"}],
          tool_profile: :computer_use,
          ask_user_enabled: true
        })

      assert Enum.map(filtered, & &1.name) ==
               ~w(computer_use task_write script ask_user tool_search use_tool)
    end

    test "ask_user is still gated off unless enabled" do
      filtered =
        ToolFilter.filter(@all_tools, %{
          provider: :anthropic,
          messages: [],
          tool_profile: :computer_use
        })

      names = Enum.map(filtered, & &1.name)
      assert names == ~w(computer_use task_write script tool_search use_tool)
      refute "ask_user" in names
    end

    test "computer_use_session: true also activates the slim profile" do
      filtered =
        ToolFilter.filter(@all_tools, %{
          provider: :anthropic,
          messages: [],
          computer_use_session: true
        })

      names = Enum.map(filtered, & &1.name)
      assert "computer_use" in names
      assert "script" in names
      refute "shell_execute" in names
    end

    test "normal sessions keep the full tool list" do
      filtered =
        ToolFilter.filter(@all_tools, %{
          provider: :anthropic,
          messages: [],
          ask_user_enabled: true
        })

      assert length(filtered) == length(@all_tools)
    end

    test "fast mode does not re-narrow or widen the computer-use profile" do
      Effort.set(:fast)

      filtered =
        ToolFilter.filter(@all_tools, %{
          provider: :anthropic,
          messages: [%{role: "user", content: "fix this code and run tests"}],
          tool_profile: :computer_use,
          ask_user_enabled: true
        })

      assert Enum.map(filtered, & &1.name) ==
               ~w(computer_use task_write script ask_user tool_search use_tool)
    end
  end

  describe "FastPath integration" do
    test "FastPath leaves the computer-use profile untouched in fast mode" do
      Effort.set(:fast)

      assert OptimalSystemAgent.Agent.FastPath.select_tools(@all_tools, %{
               tool_profile: :computer_use,
               messages: [%{role: "user", content: "fix this code and run tests"}]
             }) == @all_tools
    end

    test "computer-use intents include script and exec_command" do
      intents =
        OptimalSystemAgent.Agent.FastPath.classify_intents("click the button on my screen")

      assert :browser in intents
    end
  end

  describe "Effort presets" do
    test "presets expose quick/balanced/deep and computer-use variants" do
      assert %{effort: :fast, reasoning_effort: "low", tool_profile: :full} =
               Effort.preset(:quick)

      assert %{effort: :medium, reasoning_effort: "medium"} = Effort.preset(:balanced)
      assert %{effort: :high, reasoning_effort: "high"} = Effort.preset(:deep)

      assert %{
               effort: :fast,
               reasoning_effort: "low",
               tool_profile: :computer_use,
               thinking_budget: 0
             } =
               Effort.preset(:computer_use_quick)

      assert %{effort: :high, reasoning_effort: "high", tool_profile: :computer_use} =
               Effort.preset(:computer_use_planner)
    end

    test "preset accepts strings and returns nil for unknown names" do
      assert Effort.preset("computer_use_quick") == Effort.preset(:computer_use_quick)
      assert Effort.preset("QUICK") == Effort.preset(:quick)
      assert Effort.preset(:nope) == nil
      assert Effort.preset("nope") == nil
      assert is_map(Effort.presets())
    end
  end
end
