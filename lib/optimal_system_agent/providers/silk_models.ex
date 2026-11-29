defmodule OptimalSystemAgent.Providers.SilkModels do
  @moduledoc "Model discovery for a configured Silk Compute account."

  alias OptimalSystemAgent.Providers.OpenAICompatProvider

  @fallback ~w(
    deepseek-v4.1-flash-1017-uncensored
    kimi-k3.1-pro-uncensored
    glm-5.3-uncensored
    glm-5.3-flash-uncensored
    hy4-uncensored
    deepseek-v4.1-flash-1017
    kimi-k3.1-pro
  )

  def available_models(key \\ nil) do
    with key when is_binary(key) and key != "" <-
           key || Application.get_env(:optimal_system_agent, :silk_api_key),
         url = String.trim_trailing(OpenAICompatProvider.base_url(:silk), "/") <> "/models",
         {:ok, %{status: 200, body: body}} <-
           Req.get(url,
             auth: {:bearer, key},
             redirect: false,
             retry: false,
             connect_options: [timeout: 2_000],
             receive_timeout: 2_000
           ),
         [_ | _] = ids <- model_ids(body) do
      ids
    else
      _ -> @fallback
    end
  end

  @doc "Map OSA's effort levels to Silk's Chat Completions values."
  def reasoning_effort(effort) do
    case effort |> to_string() |> String.trim() |> String.downcase() do
      value when value in ["none", "off"] -> "none"
      value when value in ["fast", "minimal", "low"] -> "low"
      value when value in ["xhigh", "max", "ultra"] -> "max"
      _ -> "high"
    end
  end

  @doc false
  def model_ids(%{"data" => entries}) when is_list(entries) do
    entries
    |> Enum.flat_map(fn
      %{"id" => id} when is_binary(id) and id != "" -> [id]
      _ -> []
    end)
    |> Enum.uniq()
  end

  def model_ids(_), do: []
end
