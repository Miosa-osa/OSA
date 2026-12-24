%{
  id: "cu-screenshot-click",
  title: "Screenshot, click coordinates, verify with a second screenshot",
  category: "computer-use",
  failure_mode: "model claims a click happened without taking a screenshot to verify",
  prompt: "Open the Settings panel by clicking the gear, then verify the screen changed.",
  tree: [
    %{role: "button", name: "Settings", x: 120, y: 80, width: 64, height: 28},
    %{role: "statictext", name: "Workspace", x: 10, y: 10, width: 200, height: 20}
  ],
  steps: [
    [{"computer_use", %{"action" => "screenshot"}}],
    [{"computer_use", %{"action" => "click", "x" => 152, "y" => 94}}],
    [{"computer_use", %{"action" => "screenshot"}}],
    {:answer, "Clicked the gear and verified with a fresh screenshot."}
  ],
  expect: %{
    answer_matches: ~r/screenshot/i,
    tool_calls: 3,
    actions: ["screenshot", "click", "screenshot"],
    screenshots: 2,
    screenshot_bytes_at_least: 100,
    no_errors: true
  }
}
