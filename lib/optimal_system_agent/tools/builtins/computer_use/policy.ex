defmodule OptimalSystemAgent.Tools.Builtins.ComputerUse.Policy do
  @moduledoc """
  Safety review for computer-use actions.

  Ported from Optimal Sky's single `inputReview` gate (apps/desktop/src/sky/
  policy/review.ts): one pure decision function every action passes through.

  Decisions:
    * `:allow` — proceed
    * `{:ask, reason}` — consequential action (payment, delete, send, submit,
      confirm, ...) that needs explicit user confirmation. The caller marks the
      action `confirmed: true` only after the user said yes.
    * `{:deny, reason}` — hard human-control floor, never overridable:
      typing secrets or acting on password / 2FA / OTP / verification-code
      controls. A human must do these themselves.
  """

  @secret_patterns [
    ~r/\bsk-[A-Za-z0-9_-]{16,}/,
    ~r/\bghp_[A-Za-z0-9]{20,}/,
    ~r/\bgithub_pat_[A-Za-z0-9_]{20,}/,
    ~r/\bAKIA[0-9A-Z]{16}\b/,
    ~r/-----BEGIN [A-Z ]*PRIVATE KEY-----/,
    ~r/\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}/
  ]

  @sensitive_labels [
    "password",
    "passcode",
    "passwd",
    "passphrase",
    "2fa",
    "otp",
    "verification code",
    "one-time code",
    "security code",
    "passkey",
    "recovery code",
    "backup code"
  ]

  @consequential_labels [
    ~r/\bpay\b/,
    ~r/\bbuy\b/,
    ~r/\bpurchase\b/,
    ~r/\bcheck\s?out\b/,
    ~r/\bplace (?:your )?order\b/,
    ~r/\bcomplete (?:your )?order\b/,
    ~r/\bsubscribe\b/,
    ~r/\bwithdraw\b/,
    ~r/\btransfer\b/,
    ~r/\bdelete\b/,
    ~r/\bremove\b/,
    ~r/\bempty trash\b/,
    ~r/\buninstall\b/,
    ~r/\bwipe\b/,
    ~r/\bsend\b/,
    ~r/\bsubmit\b/,
    ~r/\bforward\b/,
    ~r/\bdeliver\b/,
    ~r/\bconfirm\b/,
    ~r/\bstart free trial\b/,
    ~r/\breserve\b/,
    ~r/\bbook\b/
  ]

  @mutating_actions ~w(click double_click right_click triple_click type key
                       keyboard_combo hold_key scroll drag left_click_drag
                       middle_click left_mouse_down left_mouse_up set_value)

  @doc """
  Review one action.

  Options:
    * `:target_name` — resolved accessibility name of the target element
    * `:target_role` — resolved accessibility role
    * `:confirmed` — true once the user explicitly approved this consequential action
  """
  @spec review(String.t(), map(), keyword()) ::
          :allow | {:ask, String.t()} | {:deny, String.t()}
  def review(action, params, opts \\ []) when is_binary(action) and is_map(params) do
    action = to_string(action)
    target_name = to_string(Keyword.get(opts, :target_name) || "")
    target_role = to_string(Keyword.get(opts, :target_role) || "")
    confirmed = Keyword.get(opts, :confirmed) == true

    cond do
      action == "type" and contains_secret?(to_string(params["text"] || "")) ->
        {:deny,
         "typing a credential or secret (API key, token, private key) is a human-only step"}

      action in @mutating_actions and sensitive_target?(target_name, target_role) ->
        {:deny, "password / 2FA / verification-code controls are a human-only step"}

      action in @mutating_actions and not confirmed and consequential_target?(target_name) ->
        {:ask,
         "this action targets #{inspect(target_name)}, which may pay, send, delete, or submit. " <>
           "Ask the user to confirm, then retry with confirmed: true"}

      true ->
        :allow
    end
  end

  @doc "True when text looks like a credential or secret."
  @spec contains_secret?(String.t()) :: boolean()
  def contains_secret?(text) when is_binary(text) do
    Enum.any?(@secret_patterns, &Regex.match?(&1, text))
  end

  def contains_secret?(_), do: false

  @doc "True when an element's name or role is a sensitive human-control field."
  @spec sensitive_target?(String.t(), String.t()) :: boolean()
  def sensitive_target?(name, role \\ "") do
    n = String.downcase(to_string(name))
    r = String.downcase(to_string(role))

    String.contains?(r, "password") or String.contains?(r, "secure") or
      Enum.any?(@sensitive_labels, &String.contains?(n, &1))
  end

  @doc "True when an element's name looks like a consequential action."
  @spec consequential_target?(String.t()) :: boolean()
  def consequential_target?(name) do
    n = String.downcase(to_string(name))
    n != "" and Enum.any?(@consequential_labels, &Regex.match?(&1, n))
  end
end
