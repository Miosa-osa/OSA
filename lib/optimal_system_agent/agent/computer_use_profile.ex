defmodule OptimalSystemAgent.Agent.ComputerUseProfile do
  @moduledoc """
  Slim 6-tool profile for computer-use sessions — OSA's equivalent of Sky's
  `sky_core` profile (`packages/runner/src/app/skyCoreTools.ts`).

  A computer-use turn should not carry the full coding toolbox in its schema
  prefix. The profile exposes only the six tools needed to drive the desktop
  and batch work:

      computer_use  task_write  script  ask_user  tool_search  use_tool

  `tool_search` + `use_tool` are the escape hatches: anything else (file
  tools, shell, apply_patch, MCP) stays reachable without being advertised up
  front. `script` can call any registered tool through its catalog, so one
  script can batch perception, clicks, typing and verification.

  Activated by state (no global side effects):

      %{tool_profile: :computer_use}   # or "computer_use" / :sky_core
      %{computer_use_session: true}
      %{computer_use_mode: true}

  Wired into `Agent.Loop.ToolFilter.filter/2` and guarded in
  `Agent.FastPath.select_tools/2` so fast-mode intent narrowing cannot widen
  or re-narrow the profile.
  """

  @core_tool_names ~w(computer_use task_write script ask_user tool_search use_tool)

  @prompt_rule """
  You are OSA in computer-use mode. You get goals, not clicks: work out each step yourself and finish. Do not announce tools or plans; be concise.
  Core tools: computer_use (inspect the accessibility tree, click, type, scroll, batch steps with act), task_write (checklist), script (batch tool calls in one sandboxed JS cell), ask_user (only at a real wall), tool_search + use_tool (discover and call any other OSA tool).
  Desktop rules: call get_tree or find before acting; prefer accessibility targets over coordinates; batch independent steps with act and wait with wait_for or settle instead of sleeping. Use script to run many tool calls and return only the final result. Verify non-destructively before retries; starting is not completion until confirmed. Confirm only payments/purchases and irreversible deletes; leave passwords, 2FA, keychain and permission prompts to human control.
  """

  @spec core_tool_names() :: [String.t()]
  def core_tool_names, do: @core_tool_names

  @doc "Alias matching Sky's `sky_core` profile name."
  @spec profile_name() :: :computer_use
  def profile_name, do: :computer_use

  @doc "Lean instruction rule for the slim profile (<1,200 chars, ASCII only)."
  @spec prompt_rule() :: String.t()
  def prompt_rule, do: String.trim(@prompt_rule)

  @doc "True when `state` selects the computer-use tool profile."
  @spec active?(map()) :: boolean()
  def active?(state) when is_map(state) do
    profile = Map.get(state, :tool_profile)

    profile in [:computer_use, "computer_use", :sky_core, "sky_core"] or
      Map.get(state, :computer_use_session) == true or
      Map.get(state, :computer_use_mode) == true
  end

  def active?(_), do: false

  @doc "Resolve the effective tool profile name for a state."
  @spec tool_profile(map()) :: :computer_use | :full
  def tool_profile(state) when is_map(state) do
    if active?(state), do: :computer_use, else: :full
  end

  def tool_profile(_), do: :full

  @doc """
  Filter a tool list to the slim profile when the state selects it.

  Returns the original list unchanged when the profile is inactive or when
  none of the six tools are present (never hand the model an empty array).
  """
  @spec select_tools(list(), map()) :: list()
  def select_tools(tools, state) when is_list(tools) do
    if active?(state) do
      selected =
        Enum.filter(tools, fn tool -> tool_name(tool) in @core_tool_names end)

      if selected == [], do: tools, else: selected
    else
      tools
    end
  end

  def select_tools(tools, _state), do: tools

  defp tool_name(%{name: name}) when is_binary(name), do: name
  defp tool_name(%{name: name}) when is_atom(name), do: Atom.to_string(name)
  defp tool_name(%{"name" => name}) when is_binary(name), do: name
  defp tool_name(tool) when is_map(tool), do: to_string(tool[:name] || "")
  defp tool_name(_), do: ""
end
