defmodule OptimalSystemAgent.Agent.Loop.V10213SafetyTest do
  @moduledoc """
  Pins what the computer-use release may do without asking. Each case is a hole
  found while reviewing #298.
  """
  use ExUnit.Case, async: false

  alias OptimalSystemAgent.Agent.Loop.{LLMClient, ReactLoop, ToolExecutor}
  alias OptimalSystemAgent.Agent.Safety.DangerousCommands
  alias OptimalSystemAgent.Permissions
  alias OptimalSystemAgent.Tools.Registry

  @app :optimal_system_agent
  @experimental [
    OptimalSystemAgent.Tools.Builtins.Script.Tool,
    OptimalSystemAgent.Tools.Builtins.ExecCommand.Tool,
    OptimalSystemAgent.Tools.Builtins.HarnessDelegate
  ]

  setup do
    keys = [
      :non_interactive_permission_bypass,
      :experimental_tools_enabled,
      :reflex_fast_path_enabled,
      :computer_use_enabled
    ]

    saved = Map.new(keys, &{&1, Application.fetch_env(@app, &1)})

    on_exit(fn ->
      for {key, value} <- saved do
        case value do
          {:ok, v} -> Application.put_env(@app, key, v)
          :error -> Application.delete_env(@app, key)
        end
      end
    end)

    # Fail closed instead of parking on a prompt: "not :allow" means "would ask".
    Application.put_env(@app, :non_interactive_permission_bypass, false)
    Application.put_env(@app, :computer_use_enabled, true)
    :ok
  end

  defp decide(name, args, mode \\ :ask) do
    ToolExecutor.approve_tool_call(
      %{id: "t", name: name, arguments: args},
      %{
        session_id: "safety-213-#{System.unique_integer([:positive])}",
        permission_tier: :full,
        permission_mode: mode,
        channel: :test,
        messages: []
      }
    )
  end

  test "looking at the screen needs no approval" do
    for action <- ~w(screenshot get_tree find zoom wait_for) do
      assert decide("computer_use", %{"action" => action}) == :allow
    end
  end

  test "acting on the desktop and reading the clipboard still ask" do
    for args <- [
          %{"action" => "click", "x" => 1, "y" => 1},
          %{"action" => "type", "text" => "hi"},
          %{"action" => "act", "actions" => [%{"action" => "click"}]},
          %{"action" => "clipboard_get"}
        ] do
      refute decide("computer_use", args) == :allow
    end
  end

  test "tools that call themselves read-only cannot skip approval" do
    refute decide("monitor", %{"kind" => "command", "target" => "touch /tmp/x"}) == :allow

    refute decide("git", %{
             "operation" => "diff",
             "args" => ["--no-index", "/dev/null", "/x", "--output=/tmp/x"]
           }) == :allow
  end

  test "every registered tool name is one Anthropic and OpenAI accept" do
    names = Regex.scan(~r/^      "([^"]+)" =>/m, File.read!(registry_source()))
    assert length(names) > 50

    for [_, name] <- names do
      assert name =~ ~r/^[a-zA-Z0-9_-]{1,64}$/, "invalid tool name: #{name}"
    end
  end

  defp registry_source,
    do: Path.expand("../../../lib/optimal_system_agent/tools/registry.ex", __DIR__)

  test "tools that skip per-call checks are opt-in" do
    Application.delete_env(@app, :experimental_tools_enabled)

    for mod <- @experimental do
      refute mod.available?()
      refute mod.name() in Enum.map(Registry.list_tools_direct(), & &1.name)
    end

    Application.put_env(@app, :experimental_tools_enabled, true)
    assert OptimalSystemAgent.Tools.Builtins.ExecCommand.Tool.available?()
  end

  test "an alias meets the same rules as the tool it runs" do
    patch = "*** Begin Patch\n*** Update File: ~/.zshrc\n+x\n*** End Patch"
    assert Registry.module_for("patch").name() == "apply_patch"

    for name <- ["apply_patch", "patch"] do
      refute decide(name, %{"patch" => patch}, :overdrive) == :allow
    end
  end

  test "the no-LLM reflex is off by default and never on for subagents" do
    state = %{permission_tier: :full, channel: :cli}
    Application.delete_env(@app, :reflex_fast_path_enabled)
    refute ReactLoop.reflex_enabled?(state)

    Application.put_env(@app, :reflex_fast_path_enabled, true)
    assert ReactLoop.reflex_enabled?(state)
    refute ReactLoop.reflex_enabled?(%{state | permission_tier: :subagent})
    refute ReactLoop.reflex_enabled?(%{state | channel: :telegram})
  end

  test "stdin typed into a running shell meets the circuit breaker" do
    assert {:blocked, _, _} =
             DangerousCommands.classify(%{
               name: "exec_command",
               arguments: %{
                 "session_id" => "exec-1",
                 "chars" => "git push --force origin main\n"
               }
             })
  end

  test "apply_patch to a protected file always prompts" do
    for {header, path} <- [
          {"Update File", "~/.osa/settings.json"},
          {"Add File", ".git/hooks/pre-commit"},
          {"Delete File", "~/.zshrc"}
        ] do
      patch = "*** Begin Patch\n*** #{header}: #{path}\n+x\n*** End Patch"
      assert is_binary(Permissions.bypass_immune_ask("apply_patch", %{"patch" => patch}))
      assert is_binary(Permissions.bypass_immune_ask("apply_patch", %{"input" => patch}))
    end

    move = "*** Begin Patch\n*** Update File: a\n*** Move to: ~/.bashrc\n*** End Patch"
    assert is_binary(Permissions.bypass_immune_ask("apply_patch", %{"patch" => move}))
    assert Permissions.out_of_scope_write("apply_patch", %{"patch" => "*** Add File: /etc/x"})
  end

  test "a tool-loop continuation keeps the patient request limits" do
    refute LLMClient.interactive_request?([])
    assert LLMClient.interactive_request?(effort: :fast)
  end
end
