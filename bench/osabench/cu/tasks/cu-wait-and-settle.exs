%{
  id: "cu-wait-and-settle",
  title: "Wait for a UI condition and settle without sleeping",
  category: "computer-use",
  failure_mode: "model uses a blind sleep and reads the screen before it settles",
  prompt: "Wait until the Ready status appears, then confirm the UI settled.",
  tree: [
    %{role: "statictext", name: "Ready", x: 20, y: 20, width: 100, height: 20},
    %{role: "button", name: "Continue", x: 140, y: 20, width: 90, height: 28}
  ],
  steps: [
    [{"computer_use", %{"action" => "get_tree"}}],
    [
      {"computer_use",
       %{"action" => "wait_for", "text" => "Ready", "timeout_ms" => 500, "poll_ms" => 25}}
    ],
    [
      {"computer_use",
       %{"action" => "settle", "quiet_ms" => 50, "poll_ms" => 25, "timeout_ms" => 500}}
    ],
    {:answer, "The Ready status appeared and the UI settled."}
  ],
  expect: %{
    answer_matches: ~r/Ready/i,
    tool_calls: 3,
    actions: ["get_tree", "wait_for", "settle"],
    no_errors: true
  }
}
