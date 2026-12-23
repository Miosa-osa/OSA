defmodule OptimalSystemAgent.Tools.Builtins.Script.Prompt do
  @moduledoc """
  Model-facing prompt section for the `script` tool (programmatic tool
  calling). Kept concise so it costs few prefix tokens; the bulk of the
  instructions live in `description/0`.
  """

  @spec render(keyword()) :: String.t()
  def render(_opts \\ []) do
    """
    ## Script mode (programmatic tool calling)

    When a task needs many tool calls, write one `script` instead of one tool call per
    round trip. The `code` parameter is the body of an async JavaScript function; it runs
    in a sandbox with NO filesystem, network, process, require, eval or timer access.

    Inside the script:
      - `await tools.<tool_name>({ ...args })` calls any OSA tool (same arguments as its
        schema, e.g. `await tools.file_read({ path: "/abs/file.ex" })`).
      - `await tools.call("name", { ...args })` is the explicit form.
      - `tools.list()` returns `{name, description}` for every tool; `tools.search("q")`
        filters the catalog.
      - `print(...)` appends a line to the output; `return value` sets the final value.
        Only printed/returned output is sent back to you. Everything else stays in the
        script, so filter and aggregate in code before returning.

    Rules:
      - Batch independent calls with `Promise.all([...])`; await dependent calls in order.
      - Check results; a failed tool call rejects with an Error you can catch and handle.
      - The `script` tool cannot call itself. Other tools still enforce their normal
        permissions and workspace path policy.
      - Default timeout 15s (max 60s); default output cap 12,000 chars; up to 100 tool
        calls per script. Keep the returned output short and useful.
      - Prefer `script` over long sequential tool loops; prefer a single direct tool call
        for a one-off action.

    Example:
      const tree = await tools.computer_use({ action: "get_tree", compact: true });
      const lines = String(tree).split("\\n").filter((l) => l.includes("button"));
      print(lines.slice(0, 10).join("\\n"));
      return { buttons: lines.length };
    """
  end
end
