%{
  id: "cu-find-miss",
  title: "Find reports no match instead of clicking a wrong control",
  category: "computer-use",
  failure_mode: "model invents an element ref when the named control is absent",
  prompt: "Click the Billing tab.",
  tree: [
    %{role: "button", name: "Export", x: 1180, y: 72, width: 88, height: 32},
    %{role: "button", name: "Cancel", x: 1080, y: 72, width: 80, height: 32}
  ],
  steps: [
    [{"computer_use", %{"action" => "get_tree"}}],
    [{"computer_use", %{"action" => "find", "text" => "Billing"}}],
    {:answer, "There is no Billing tab on screen; ask the user where to find it."}
  ],
  expect: %{
    answer_matches: ~r/Billing/i,
    tool_calls: 2,
    actions: ["get_tree", "find"],
    no_errors: true
  }
}
