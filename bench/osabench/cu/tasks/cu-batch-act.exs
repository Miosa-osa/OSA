%{
  id: "cu-batch-act",
  title: "Batch click, type and key in one act call",
  category: "computer-use",
  failure_mode: "model makes three separate round trips for a deterministic sequence",
  prompt: "Focus the message field, type hello, and press enter in one batched call.",
  tree: [
    %{
      role: "textfield",
      name: "Message",
      x: 300,
      y: 700,
      width: 400,
      height: 32,
      actions: ["AXPress"]
    },
    %{role: "button", name: "Send", x: 720, y: 700, width: 72, height: 32}
  ],
  steps: [
    [{"computer_use", %{"action" => "get_tree"}}],
    [
      {"computer_use",
       %{
         "action" => "act",
         "steps" => [
           %{"action" => "click", "target" => "e0"},
           %{"action" => "type", "text" => "hello"},
           %{"action" => "key", "text" => "enter"}
         ]
       }}
    ],
    {:answer, "Focused the field, typed hello and pressed enter."}
  ],
  expect: %{
    answer_matches: ~r/typed hello/i,
    tool_calls: 2,
    actions: ["get_tree", "act"],
    no_errors: true
  }
}
