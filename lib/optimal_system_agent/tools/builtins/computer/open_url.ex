defmodule OptimalSystemAgent.Tools.Builtins.Computer.OpenUrl do
  @moduledoc """
  Open a web page in the desktop's default browser in one step.

  Ported from Optimal CUA's `computer.open_url`: owns the launch so the model
  does not have to shell out to a browser binary. Delegates to the active
  adapter's `open_url/1` when it exports one, otherwise to OSA's safe
  `Utils.Browser.open/1` (which is disabled in test/headless environments via
  `browser_open_enabled`). Also honours a `:computer_open_url` hook for
  deterministic tests/integrations.
  """

  use OptimalSystemAgent.Tools.Behaviour

  alias OptimalSystemAgent.Tools.Builtins.Computer.Helpers
  alias OptimalSystemAgent.Tools.UseContext
  alias OptimalSystemAgent.Utils.Browser, as: SystemBrowser

  @impl true
  def name, do: "computer.open_url"

  @impl true
  def search_hint, do: "open a URL in the desktop browser"

  @impl true
  def description do
    "Open a web page in the desktop browser. Pass an http(s) `url`. " <>
      "Then take one computer_use screenshot to check it. Do not launch the browser from the shell yourself."
  end

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "url" => %{"type" => "string", "description" => "http(s) URL to open."}
      },
      "required" => ["url"]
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
  def destructive?(_input, _ctx), do: false

  @impl true
  def validate_input(%{"url" => url} = input, _ctx) do
    cond do
      not is_binary(url) or String.trim(url) == "" ->
        Helpers.invalid("Missing required parameter: url")

      not Helpers.valid_http_url?(url) ->
        Helpers.invalid("Invalid URL: #{url} (only http and https are allowed)")

      true ->
        {:ok, input}
    end
  end

  def validate_input(_input, _ctx), do: Helpers.invalid("Missing required parameter: url")

  @impl true
  def execute(%{"url" => url}, %UseContext{} = _ctx) when is_binary(url) do
    cond do
      not Helpers.valid_http_url?(url) ->
        {:error, "Invalid URL: #{url} (only http and https are allowed)"}

      true ->
        case Application.get_env(:optimal_system_agent, :computer_open_url) do
          fun when is_function(fun, 1) ->
            case fun.(url) do
              :ok -> {:ok, "Opened #{url} on the desktop. Take one screenshot to check it."}
              {:ok, msg} when is_binary(msg) -> {:ok, msg}
              {:error, _} = err -> err
              other -> {:error, "open_url hook failed: #{inspect(other)}"}
            end

          _ ->
            open_with_adapter_or_system(url)
        end
    end
  end

  def execute(_args, _ctx), do: {:error, "Missing required parameter: url"}

  @impl true
  def execute(args) when is_map(args), do: execute(args, UseContext.new(%{}))
  def execute(_), do: {:error, "Missing required parameter: url"}

  defp open_with_adapter_or_system(url) do
    case Helpers.adapter() do
      {:ok, mod, _platform} ->
        if Helpers.exports?(mod, :open_url, 1) do
          case mod.open_url(url) do
            :ok -> {:ok, "Opened #{url} on the desktop. Take one screenshot to check it."}
            {:ok, msg} when is_binary(msg) -> {:ok, msg}
            {:error, _} = err -> err
            other -> {:error, "open_url failed: #{inspect(other)}"}
          end
        else
          open_with_system(url)
        end

      {:error, _reason} ->
        open_with_system(url)
    end
  end

  defp open_with_system(url) do
    if SystemBrowser.enabled?() do
      SystemBrowser.open(url)
      {:ok, "Opened #{url} in the default browser. Take one screenshot to check it."}
    else
      {:ok,
       "Browser launch is disabled in this environment; the URL is #{url}. " <>
         "Enable browser_open_enabled or use the browser tool instead."}
    end
  end
end
