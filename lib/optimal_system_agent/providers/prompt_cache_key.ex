defmodule OptimalSystemAgent.Providers.PromptCacheKey do
  @moduledoc """
  Provider-appropriate, session-derived `prompt_cache_key` (Codex parity).

  The key identifies a conversation to the provider's prompt cache. It must be
  **stable for the whole session** — a key regenerated per request asserts a
  different cache identity every turn, which is worse than sending none — and
  it must only be sent to providers that accept the field.

  * Explicit `:prompt_cache_key` wins (e.g. a sub-agent scope).
  * Otherwise the key derives from `:session_id` (or `:cache_scope`).
  * Providers that do not speak the field (`:anthropic`, `:google`, `:bedrock`,
    `:ollama`, …) get `nil`: Anthropic uses its own block-level cache markers
    instead,
    and an unknown top-level field is a 400 on many endpoints.
  * Keys longer than #{64} bytes are hashed to a deterministic SHA-256 hex
    digest so a long session id never overflows a provider's field limit.
  """

  @max_key_bytes 64

  @accepting_providers [
    :openai,
    :openai_compat,
    :openai_responses,
    :codex,
    :openai_codex,
    :azure,
    :miosa_gateway
  ]

  @doc "Whether `provider` accepts a top-level `prompt_cache_key` field."
  @spec provider_accepts?(atom() | String.t() | nil) :: boolean()
  def provider_accepts?(nil), do: true

  def provider_accepts?(provider) when is_binary(provider),
    do: provider_accepts?(safe_atom(provider))

  def provider_accepts?(provider) when is_atom(provider), do: provider in @accepting_providers
  def provider_accepts?(_), do: false

  @doc """
  The `prompt_cache_key` for a request, or `nil` when the provider does not
  accept one / there is no session identity.
  """
  @spec for_request(keyword(), atom() | String.t() | nil) :: String.t() | nil
  def for_request(opts, provider \\ nil)

  def for_request(opts, provider) when is_list(opts) do
    if provider_accepts?(provider) do
      case explicit(opts) || session_identity(opts) do
        key when is_binary(key) and key != "" -> normalize(key)
        _ -> nil
      end
    end
  end

  def for_request(_, _), do: nil

  @doc "Normalize a key to at most #{@max_key_bytes} bytes, hashing longer ones."
  @spec normalize(String.t()) :: String.t()
  def normalize(key) when is_binary(key) do
    if byte_size(key) <= @max_key_bytes do
      key
    else
      :crypto.hash(:sha256, key) |> Base.encode16(case: :lower)
    end
  end

  defp explicit(opts) do
    case Keyword.get(opts, :prompt_cache_key) do
      k when is_binary(k) and k != "" -> k
      _ -> nil
    end
  end

  defp session_identity(opts) do
    case Keyword.get(opts, :session_id) || Keyword.get(opts, :cache_scope) do
      k when is_binary(k) and k != "" -> k
      k when is_atom(k) and not is_nil(k) -> Atom.to_string(k)
      _ -> nil
    end
  end

  defp safe_atom(str) do
    String.to_existing_atom(str)
  rescue
    ArgumentError -> :unknown
  end
end
