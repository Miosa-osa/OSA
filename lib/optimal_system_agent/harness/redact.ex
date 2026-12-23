defmodule OptimalSystemAgent.Harness.Redact do
  @moduledoc """
  Scrubs key-shaped strings before anything enters a harness journal, ported
  from Miosa Desktop's `journal/redact.ts`: AWS, Anthropic, OpenAI, GitHub and
  Google keys, Stripe/Slack/npm/PyPI tokens, bearer/basic auth, JWTs, private
  key blocks and URL credentials.
  """

  @redacted "[REDACTED]"

  @patterns [
    {~r/-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY-----[\s\S]*?-----END (?:[A-Z0-9]+ )*PRIVATE KEY-----/u,
     @redacted},
    {~r/\b(?:msk|mki)_[A-Za-z0-9_-]{12,}/u, @redacted},
    {~r/\bsk-ant-[A-Za-z0-9_-]{16,}/u, @redacted},
    {~r/\bsk-(?:proj-|svcacct-|admin-)?[A-Za-z0-9_-]{20,}/u, @redacted},
    {~r/\b(?:AKIA|ASIA)[0-9A-Z]{16}\b/u, @redacted},
    {~r/(aws_secret_access_key\s*[=:]\s*["']?)[A-Za-z0-9\/+=]{40}/iu, "\\1#{@redacted}"},
    {~r/\bgh[pousr]_[A-Za-z0-9]{36,}/u, @redacted},
    {~r/\bgithub_pat_[A-Za-z0-9_]{22,}/u, @redacted},
    {~r/\bglpat-[A-Za-z0-9_-]{20,}/u, @redacted},
    {~r/\bxox[bprs]-[A-Za-z0-9-]{10,}/u, @redacted},
    {~r/\b[sr]k_(?:live|test)_[A-Za-z0-9]{16,}/u, @redacted},
    {~r/\bnpm_[A-Za-z0-9]{20,}/u, @redacted},
    {~r/\bpypi-[A-Za-z0-9_-]{20,}/u, @redacted},
    {~r/\bAIza[0-9A-Za-z_-]{35}/u, @redacted},
    {~r/\beyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}/u, @redacted},
    {~r/([a-z][a-z0-9+.-]{0,31}:\/\/[^\/\s:@]*:)([^\/\s@]+)(@)/iu, "\\1#{@redacted}\\3"},
    {~r/(\bBearer\s+)[A-Za-z0-9._~+\/=-]{16,}/iu, "\\1#{@redacted}"},
    {~r/(\bAuthorization\s*:\s*Basic\s+)[A-Za-z0-9+\/=]{4,}/iu, "\\1#{@redacted}"},
    {~r/(\bBasic\s+)(?=[A-Za-z0-9+\/=]*(?:[0-9+\/=]|[a-z][A-Z]))[A-Za-z0-9+\/=]{8,}/u,
     "\\1#{@redacted}"}
  ]

  @doc "Redact every secret-shaped string inside `text`."
  @spec redact_text(String.t()) :: String.t()
  def redact_text(text) when is_binary(text) do
    Enum.reduce(@patterns, text, fn {pattern, replacement}, acc ->
      Regex.replace(pattern, acc, replacement)
    end)
  end

  def redact_text(other), do: other

  @doc "Redact every string value inside a JSON-like value; map keys are left alone."
  @spec redact(term()) :: term()
  def redact(value) when is_binary(value), do: redact_text(value)

  def redact(value) when is_list(value), do: Enum.map(value, &redact/1)

  def redact(value) when is_map(value) do
    Map.new(value, fn {k, v} -> {k, redact(v)} end)
  end

  def redact(value), do: value
end
