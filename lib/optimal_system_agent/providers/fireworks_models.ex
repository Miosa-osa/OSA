defmodule OptimalSystemAgent.Providers.FireworksModels do
  @moduledoc """
  Model discovery for a Fireworks AI account.

  Fireworks serves its catalog at `/v1/models`, and an account's offer is
  routers (`auto`, plus the `-spot` / `-ultrafast` / `-flex` variants) alongside
  the base models behind them. That set changes as models ship and retire, so a
  frozen list in the provider config cannot be correct for long — the list this
  replaced still named `accounts/fireworks/models/kimi-k2p7-code`, which the
  live catalog no longer carries.

  Two reads exist on purpose:

    * `available_models/0` is what the model gate and the picker consult. It
      NEVER touches the network — `Registry.known_model?/2` runs on every
      message, and a provider that dialled out from there would turn each turn
      into an HTTP round-trip. It answers from the cache, falling back to
      `published/0` offline.
    * `fetch/1` performs the actual read. Onboarding calls it to populate the
      cache with the account's live catalog, so the picker offers every model
      the key is entitled to rather than a guess.

  `auto` carries no `context_length` upstream — it is a router, so the window
  depends on what it picks. Callers that need a number should treat its absence
  as unknown rather than as zero.
  """

  alias OptimalSystemAgent.Providers.OpenAICompatProvider

  @cache_key {__MODULE__, :ids}

  # Curated for the offline case: broad coverage across vendors, all tool
  # capable, all base models rather than routers. Kept short deliberately — this
  # is a fallback, and the live catalog is the answer whenever Fireworks answers.
  @published ~w(
    auto
    accounts/fireworks/models/deepseek-v4p1-flash-1214
    accounts/fireworks/models/kimi-k3p1-pro
    accounts/fireworks/models/kimi-k3
    accounts/fireworks/models/glm-5p3
    accounts/fireworks/models/minimax-m4
    accounts/fireworks/models/qwen3p8-max
    accounts/fireworks/models/glm-5p3-flash
    accounts/fireworks/models/nemotron-3-ultra-nvfp4
  )

  @doc """
  The models Fireworks is known to serve, for when its catalog cannot be read.

  `auto` leads: it is the router that reaches every model the key is entitled
  to, and it is the safest first pick when the account's exact offer is unknown.
  """
  def published, do: @published

  @doc """
  The model ids to offer. Reads the cache populated by `fetch/1`, falling back
  to `published/0` when nothing has been read yet.

  Never performs a network call — see the module doc.
  """
  def available_models(_key \\ nil) do
    case cached() do
      {:ok, [_ | _] = ids} -> ids
      _ -> published()
    end
  end

  @doc """
  Whether the model gate should accept `id`.

  Once the catalog has been read, it is the answer. Until then the account's
  offer is unknown, and the cache is empty after every restart, so any id in
  Fireworks' own namespace is accepted. Refusing it would lock a saved session
  out of a model it was using; Fireworks still refuses an id that does not exist.
  """
  @spec offers?(String.t()) :: boolean()
  def offers?(id) when is_binary(id) do
    case cached() do
      {:ok, [_ | _] = ids} -> id in ids
      _ -> id in published() or namespaced?(id)
    end
  end

  defp namespaced?(id), do: id =~ ~r{\Aaccounts/fireworks/(models|routers)/[\w.-]+\z}

  @doc """
  Reads the account's live model list and caches it.

  Returns `{:error, :unauthorized}` when Fireworks refuses the key (401/403),
  distinguishing a bad credential from an unreachable host so onboarding can say
  which one happened.
  """
  def fetch(key \\ nil) do
    with key when is_binary(key) and key != "" <-
           key || Application.get_env(:optimal_system_agent, :fireworks_api_key),
         url = String.trim_trailing(OpenAICompatProvider.base_url(:fireworks), "/") <> "/models",
         {:ok, %{status: 200, body: body}} <-
           Req.get(url,
             auth: {:bearer, key},
             redirect: false,
             retry: false,
             connect_options: [timeout: 5_000],
             receive_timeout: 10_000
           ),
         [_ | _] = ids <- model_ids(body) do
      cache(ids)
      {:ok, ids}
    else
      {:ok, %{status: status}} when status in [401, 403] -> {:error, :unauthorized}
      {:ok, %{status: status}} -> {:error, {:status, status}}
      {:error, reason} -> {:error, reason}
      nil -> {:error, :no_key}
      _ -> {:error, :no_models}
    end
  end

  @doc """
  The account's chat-capable models with the metadata Fireworks publishes.

  Embedding models are excluded: they cannot serve a chat turn, and offering
  them in a picker only produces a failure the user cannot diagnose.
  """
  def catalog(key \\ nil) do
    with key when is_binary(key) and key != "" <-
           key || Application.get_env(:optimal_system_agent, :fireworks_api_key),
         url = String.trim_trailing(OpenAICompatProvider.base_url(:fireworks), "/") <> "/models",
         {:ok, %{status: 200, body: body}} <-
           Req.get(url,
             auth: {:bearer, key},
             redirect: false,
             retry: false,
             connect_options: [timeout: 5_000],
             receive_timeout: 10_000
           ),
         [_ | _] = models <- decode_catalog(body) do
      # Reading the catalog is also the moment the account's offer is known, so
      # teach the cache here too — otherwise `available_models/0` keeps serving
      # the offline fallback until someone calls `fetch/1` separately.
      cache(Enum.map(models, & &1.id))
      {:ok, models}
    else
      {:ok, %{status: status}} when status in [401, 403] -> {:error, :unauthorized}
      {:ok, %{status: status}} -> {:error, {:status, status}}
      {:error, reason} -> {:error, reason}
      nil -> {:error, :no_key}
      _ -> {:error, :no_models}
    end
  end

  @doc "Forget the cached list, so the next read sees the account's current offer."
  def forget do
    :persistent_term.erase(@cache_key)
    :ok
  end

  @doc false
  def model_ids(%{"data" => entries}) when is_list(entries) do
    entries
    |> Enum.flat_map(fn
      %{"id" => id} = entry when is_binary(id) and id != "" ->
        # The same chat filter `decode_catalog/1` applies. `fetch/1` caches these
        # ids and the gate then trusts them, so an embedding model leaking in
        # here would become selectable and fail at the first turn.
        if chat_capable?(entry), do: [id], else: []

      _ ->
        []
    end)
    |> Enum.uniq()
    |> case do
      [] -> nil
      ids -> ids
    end
  end

  def model_ids(_), do: nil

  # `supports_chat: false` alone is not evidence: Kimi K3.1 Pro, Qwen4 Max and
  # others carry it and serve chat completions normally. They all support tools;
  # the one flagged model that refused a chat turn supports neither. Absent
  # fields are treated as capable, so a usable model is never silently hidden.
  defp chat_capable?(entry) do
    entry["kind"] != "EMBEDDING_MODEL" and
      not (entry["supports_chat"] == false and entry["supports_tools"] != true)
  end

  defp decode_catalog(%{"data" => entries}) when is_list(entries) do
    entries
    |> Enum.flat_map(fn
      %{"id" => id} = entry when is_binary(id) and id != "" ->
        if chat_capable?(entry) do
          [%{id: id, ctx: entry["context_length"], tools: entry["supports_tools"]}]
        else
          []
        end

      _ ->
        []
    end)
    |> Enum.uniq_by(& &1.id)
    |> case do
      [] -> nil
      models -> models
    end
  end

  defp decode_catalog(_), do: nil

  defp cached do
    case :persistent_term.get(@cache_key, :miss) do
      :miss -> :miss
      ids -> {:ok, ids}
    end
  end

  defp cache(ids) do
    :persistent_term.put(@cache_key, ids)
    :ok
  end
end
