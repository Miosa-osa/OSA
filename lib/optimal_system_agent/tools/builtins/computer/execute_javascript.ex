defmodule OptimalSystemAgent.Tools.Builtins.Computer.ExecuteJavascript do
  @moduledoc """
  Run JavaScript in the foreground browser tab via a CDP bridge.

  Ported from Optimal CUA's `computer.execute_javascript`. OSA has no CDP
  bridge wired to the computer-use adapters yet, so without a configured
  `:computer_js_executor` hook this returns a clear error pointing at the
  `browser` tool's `evaluate` action (which uses the Playwright sidecar).

  Marked destructive: JS execution can read credentials, mutate the DOM, make
  network requests, or exfiltrate data.
  """

  use OptimalSystemAgent.Tools.Behaviour

  alias OptimalSystemAgent.Tools.Builtins.Computer.Helpers
  alias OptimalSystemAgent.Tools.UseContext

  @max_js_bytes 16_384

  @impl true
  def name, do: "computer.execute_javascript"

  @impl true
  def search_hint, do: "execute JavaScript in the foreground browser tab"

  @impl true
  def description do
    "Execute JavaScript in the foreground browser tab. Returns the serialized return value. " <>
      "Destructive — can read and modify page state. Requires a CDP backend."
  end

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "js_source" => %{
          "type" => "string",
          "description" => "JavaScript source to evaluate (max #{@max_js_bytes} bytes)",
          "maxLength" => @max_js_bytes
        }
      },
      "required" => ["js_source"]
    }
  end

  @impl true
  def available?, do: Helpers.enabled?()

  @impl true
  def should_defer?, do: true

  @impl true
  def concurrency_safe?(_input, _ctx), do: false

  @impl true
  def read_only?(_input, _ctx), do: false

  @impl true
  def destructive?(_input, _ctx), do: true

  @impl true
  def validate_input(%{"js_source" => src} = input, _ctx) when is_binary(src) do
    cond do
      String.trim(src) == "" ->
        Helpers.invalid("js_source must be non-empty")

      byte_size(src) > @max_js_bytes ->
        Helpers.invalid("js_source exceeds #{@max_js_bytes} byte limit")

      true ->
        {:ok, input}
    end
  end

  def validate_input(_input, _ctx), do: Helpers.invalid("Missing required parameter: js_source")

  @impl true
  def execute(%{"js_source" => src} = _args, %UseContext{} = ctx) when is_binary(src) do
    case Application.get_env(:optimal_system_agent, :computer_js_executor) do
      fun when is_function(fun, 2) ->
        normalize_result(fun.(src, ctx))

      fun when is_function(fun, 1) ->
        normalize_result(fun.(src))

      _ ->
        {:error,
         "execute_javascript requires a CDP backend, which is not wired for computer use yet. " <>
           "For web pages use the `browser` tool's `evaluate` action, or configure " <>
           "`:computer_js_executor`."}
    end
  rescue
    e -> {:error, "JavaScript execution failed: #{Exception.message(e)}"}
  end

  def execute(_args, _ctx), do: {:error, "Missing required parameter: js_source"}

  @impl true
  def execute(args) when is_map(args), do: execute(args, UseContext.new(%{}))
  def execute(_), do: {:error, "Missing required parameter: js_source"}

  defp normalize_result({:ok, %{} = map}), do: {:ok, map}
  defp normalize_result({:ok, value}), do: {:ok, %{result: value}}
  defp normalize_result({:error, _} = err), do: err
  defp normalize_result(value), do: {:ok, %{result: value}}
end
