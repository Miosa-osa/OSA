defmodule OptimalSystemAgent.Tools.Builtins.ComputerUse.Policy do
  @moduledoc """
  Safety review for computer-use actions.

  Ported from Optimal Sky's single `inputReview` gate (apps/desktop/src/sky/
  policy/review.ts): one pure decision function every action passes through.

  Decisions:
    * `:allow` — proceed
    * `{:ask, reason}` — consequential action (payment, delete, send, submit,
      confirm, checkout-page commit, ...) that needs explicit user confirmation.
      The caller asks the user (via the existing "Approval required" flow) and
      marks the action `confirmed: true` only after the user said yes.
    * `{:deny, reason}` — hard human-control floor, never overridable:
      typing secrets or acting on password / 2FA / OTP / verification-code
      controls, OS permission dialogs, and the lock screen. A human must do
      these themselves.

  ## Confirmation timeout (30 s)

  Confirmation requests surface through the existing "Approval required" tool
  result. The UI/approval layer must treat a confirmation card as expiring
  after `confirmation_timeout_ms/0` (30 000 ms); a timeout is a **deny** — the
  action is never executed and the model must not retry it unless the person
  asks. `review/3` is pure and does not sleep or wait: it only returns `:ask`.
  """

  @confirmation_timeout_ms 30_000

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

  @benign_payment_context ~r/\b(?:file\s+transfer|payment\s+history|order\s+history|billing\s+history|transaction\s+history|receipt\s+history)\b/iu

  @checkout_page ~r/\b(?:check\s*out|shopping\s+cart|your\s+cart|cart\s*[-|:–—]|shopping\s+bag|billing\s+(?:info|information|details|address|page)|payment\s+(?:method|details|page|info)|order\s+(?:summary|review|confirmation)|place\s+(?:your\s+)?order|complete\s+(?:your\s+)?order|upgrade\s+(?:plan|account|now)|subscription\s+checkout)\b/iu

  @checkout_submit_hotkey ~r/^(?:(?:(?:cmd|command|ctrl|control|meta|super)\s*\+\s*)?(?:return|enter)|space)$/iu

  @checkout_action_label ~r/\b(?:confirm|continue|submit|start\s+(?:a\s+)?free\s+trial|free\s+trial|reserve|book)\b/iu

  @os_permission_window ~r/(?:would like to (?:access|control|record|use|send|find)|wants to (?:access|control|record|use)|is requesting (?:to )?(?:access|control|record)|screen\s+recording|full\s+disk\s+access|privacy\s*&\s*security|accessibility\s+(?:permission|access)|allow\s+.*\s+to\s+(?:control|access|record)|microphone|camera|automation|local\s+network|system\s+events)/iu

  @os_permission_control ~r/^(?:allow|don'?t allow|deny|ok|open system settings|allow once|allow always|allow for one day|allow until i quit|grant|enable)\b/iu

  @os_permission_names ~r/(?:would like to access|wants to access|is requesting (?:to )?(?:access|control)|enter your (?:password|passcode|apple id)|touch id|unlock with|allow access|grant access|approve request|allow once|allow always|always allow)/iu

  @security_agents ~r/\b(?:securityagent|loginwindow|coreduetd|tccd|usernotificationcenter|corservicesuiagent)\b/iu

  @lock_screen ~r/\b(?:loginwindow|lock\s*screen|screen\s*saver|securityagent|enter password|touch id to unlock|locked screen)\b/iu

  @doc "Confirmation cards expire after 30 s; a timeout is a deny."
  @spec confirmation_timeout_ms() :: pos_integer()
  def confirmation_timeout_ms, do: @confirmation_timeout_ms

  @doc """
  Review one action.

  Options:
    * `:target_name` — resolved accessibility name of the target element
    * `:target_role` — resolved accessibility role
    * `:window_title` / `:url` / `:app` — current context (checkout page,
      OS permission dialog, lock screen detection)
    * `:confirmed` — true once the user explicitly approved this consequential action
  """
  @spec review(String.t(), map(), keyword()) ::
          :allow | {:ask, String.t()} | {:deny, String.t()}
  def review(action, params, opts \\ []) when is_binary(action) and is_map(params) do
    action = to_string(action)
    target_name = to_string(Keyword.get(opts, :target_name) || "")
    target_role = to_string(Keyword.get(opts, :target_role) || "")
    confirmed = Keyword.get(opts, :confirmed) == true

    context = %{
      window_title: Keyword.get(opts, :window_title) || params["window_title"],
      url: Keyword.get(opts, :url) || params["url"],
      app: Keyword.get(opts, :app) || params["app"]
    }

    text = to_string(params["text"] || "")

    cond do
      action in ["type", "click"] and contains_secret?(text) ->
        {:deny,
         "typing a credential or secret (API key, token, private key) is a human-only step"}

      lock_screen_context?(context) ->
        {:deny, "the screen is locked; only the person can unlock it"}

      os_permission_dialog?(target_name, context) ->
        {:deny,
         "OS permission dialogs are a human-only step; ask the user to approve or deny it themselves"}

      action in @mutating_actions and sensitive_target?(target_name, target_role) ->
        {:deny, "password / 2FA / verification-code controls are a human-only step"}

      not confirmed and checkout_always_ask?(action, params, target_name, context) ->
        {:ask,
         "Continue with payment? (Continue once / Payment pending) — this looks like a checkout " <>
           "page; ask the user to confirm, then retry with confirmed: true"}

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

  # ── Checkout-page always-ask ────────────────────────────────────────

  @doc "True when the window title / URL looks like a checkout or payment page."
  @spec is_checkout_page_context?(map() | String.t() | nil) :: boolean()
  def is_checkout_page_context?(context) when is_map(context) do
    [Map.get(context, :window_title), Map.get(context, :url)]
    |> Enum.any?(fn field ->
      is_binary(field) and String.trim(field) != "" and
        field
        |> clean_context_text()
        |> then(&Regex.replace(@benign_payment_context, &1, " "))
        |> String.replace(~r/\s+/u, " ")
        |> String.trim()
        |> then(fn cleaned -> cleaned != "" and Regex.match?(@checkout_page, cleaned) end)
    end)
  end

  def is_checkout_page_context?(title) when is_binary(title) do
    is_checkout_page_context?(%{window_title: title})
  end

  def is_checkout_page_context?(_), do: false

  @doc """
  On a checkout page, always ask (even in hands-on mode) before clicking an
  unnamed button or Confirm/Continue/Submit/Start free trial/Reserve/Book,
  pressing Return/Enter/Cmd+Return/Space, or typing text containing a newline.
  """
  def checkout_always_ask?(action, params, name, context) do
    text = to_string(params["text"] || "")

    if is_checkout_page_context?(context) do
      name = String.downcase(to_string(name))

      cond do
        action == "click" ->
          name == "" or Regex.match?(@checkout_action_label, name) or
            Regex.match?(@checkout_action_label, to_string(params["label"] || "")) or
            Regex.match?(~r/[\r\n]/, text)

        action in ["key", "hotkey", "keyboard_combo"] ->
          Regex.match?(@checkout_submit_hotkey, String.trim(text)) or
            Regex.match?(@checkout_action_label, name)

        action == "type" ->
          Regex.match?(~r/[\r\n]/, text)

        true ->
          false
      end
    else
      false
    end
  end

  # ── OS permission dialogs / lock screen ─────────────────────────────

  @doc """
  True when the action targets an OS permission dialog (TCC prompt, "X would
  like to access…", Touch ID / password sheet, SecurityAgent).
  """
  @spec os_permission_dialog?(String.t(), map()) :: boolean()
  def os_permission_dialog?(name, context) do
    name = clean_context_text(name)
    window = clean_context_text(Map.get(context, :window_title))
    app = clean_context_text(Map.get(context, :app))
    url = clean_context_text(Map.get(context, :url))

    cond do
      Regex.match?(@security_agents, app) or Regex.match?(@security_agents, window) ->
        true

      Regex.match?(@os_permission_names, name) ->
        true

      name != "" and Regex.match?(@os_permission_control, name) and
          Regex.match?(@os_permission_window, window) ->
        true

      Regex.match?(@os_permission_window, app) and Regex.match?(@os_permission_control, name) ->
        true

      url != "" and Regex.match?(~r/^x-apple\.systempreferences:security/i, url) ->
        true

      true ->
        false
    end
  end

  @doc "True when the context looks like the macOS lock screen or login window."
  @spec lock_screen_context?(map()) :: boolean()
  def lock_screen_context?(context) when is_map(context) do
    window = clean_context_text(Map.get(context, :window_title))
    app = clean_context_text(Map.get(context, :app))

    Regex.match?(@lock_screen, app) or Regex.match?(@lock_screen, window)
  end

  def lock_screen_context?(_), do: false

  defp clean_context_text(nil), do: ""

  defp clean_context_text(value) do
    value
    |> to_string()
    |> then(fn v ->
      try do
        String.normalize(v, :nfkc)
      rescue
        _ -> v
      end
    end)
    |> String.replace(~r/[\p{Cc}\p{Cf}]/u, "")
    |> String.downcase()
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
  end
end
