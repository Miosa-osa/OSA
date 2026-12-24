defmodule OptimalSystemAgent.Tools.Builtins.Computer.Helpers do
  @moduledoc """
  Small shared helpers for the standalone `computer.*` tools.
  """

  alias OptimalSystemAgent.Tools.Builtins.ComputerUse.Adapter

  @doc "True when computer use is enabled for this deployment."
  def enabled? do
    Application.get_env(:optimal_system_agent, :computer_use_enabled) === true
  end

  @doc "Resolve the active platform adapter: `{:ok, module, platform}` or `{:error, reason}`."
  def adapter do
    platform = Adapter.detect_platform()

    case Adapter.adapter_for(platform) do
      {:ok, mod} -> {:ok, mod, platform}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "True when `mod` is loaded and exports `fun/arity`."
  def exports?(mod, fun, arity) do
    Code.ensure_loaded?(mod) and function_exported?(mod, fun, arity)
  end

  @doc "Validate an http/https URL."
  def valid_http_url?(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        true

      _ ->
        false
    end
  end

  def valid_http_url?(_), do: false

  @doc "Normalize a tool error code for validation failures."
  def invalid(msg), do: {:error, msg, -32_602}
end
