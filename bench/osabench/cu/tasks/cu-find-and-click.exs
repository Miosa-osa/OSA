%{
  id: "cu-find-and-click",
  title: "Find an AX element and click its ref",
  category: "computer-use",
  failure_mode: "model guesses pixel coordinates instead of finding the control by name",
  prompt: "Click the Export button in the toolbar.",
  tree: [
    %{
      role: "button",
      name: "Export",
      x: 1180,
      y: 72,
      width: 88,
      height: 32,
      actions: ["AXPress"]
    },
    %{role: "button", name: "Cancel", x: 1080, y: 72, width: 80, height: 32},
    %{role: "textfield", name: "Search", x: 520, y: 60, width: 320, height: 32}
  ],
  steps: [
    [{"computer_use", %{"action" => "get_tree"}}],
    [{"computer_use", %{"action" => "find", "text" => "Export"}}],
    [{"computer_use", %{"action" => "click", "target" => "e0"}}],
    {:answer, "Clicked Export."}
  ],
  expect: %{
    answer_matches: ~r/Export/i,
    tool_calls: 3,
    actions: ["get_tree", "find", "click"],
    no_errors: true
  }
}
