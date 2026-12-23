defmodule OptimalSystemAgent.Harness.Bench.PolicyExt do
  @moduledoc """
  Policy validation helpers ported from Optimal Sky's `policy/validation.ts` and
  `policy/review.ts` (`requireOrdinaryControl`): app-name, URL and hotkey
  parsing with the hard human-control floor (blocked password managers, lock
  screen, force-quit, non-http URLs, auth/permission prompts).

  Complements `ComputerUse.Policy` (which owns the per-action `review/3` gate)
  for the SkyBench policy port.
  """

  alias OptimalSystemAgent.Tools.Builtins.ComputerUse.Policy

  defmodule HumanControlError do
    defexception message: "This step needs a human (password, 2FA, secret, or OS permission)."
  end

  @allowed_hotkeys ~w(
    Return Escape Tab Shift+Tab Ctrl+Tab Ctrl+Shift+Tab Backspace Delete Space
    Up Down Left Right Home End PageUp PageDown
    Cmd+L Cmd+C Cmd+V Cmd+X Cmd+Z Cmd+Shift+Z Cmd+Y Cmd+A Cmd+B Cmd+D Cmd+H Cmd+J
    Cmd+M Cmd+O Cmd+P Cmd+T Cmd+W Cmd+R Cmd+F Cmd+K Cmd+S Cmd+N Cmd+Shift+T
    Cmd+Shift+N Cmd+Shift+P Cmd+Shift+B Cmd+Shift+L Cmd+Alt+L Cmd+Q Cmd+Shift+W
    Cmd+Alt+W Cmd+Shift+R Cmd+Shift+[ Cmd+Shift+] Cmd+Alt+Left Cmd+Alt+Right
    Cmd+[ Cmd+] Cmd+Plus Cmd+Minus Cmd+0 Cmd+1 Cmd+2 Cmd+3 Cmd+4 Cmd+5 Cmd+6
    Cmd+7 Cmd+8 Cmd+9
    Ctrl+L Ctrl+C Ctrl+V Ctrl+X Ctrl+Z Ctrl+Shift+Z Ctrl+Y Ctrl+A Ctrl+B Ctrl+D
    Ctrl+H Ctrl+J Ctrl+O Ctrl+P Ctrl+T Ctrl+W Ctrl+R Ctrl+F Ctrl+K Ctrl+S Ctrl+N
    Ctrl+Shift+T Ctrl+Shift+N Ctrl+Shift+P Ctrl+Shift+B Ctrl+Shift+W Ctrl+Plus
    Ctrl+Minus Ctrl+0 Ctrl+1 Ctrl+2 Ctrl+3 Ctrl+4 Ctrl+5 Ctrl+6 Ctrl+7 Ctrl+8 Ctrl+9
    Alt+Left Alt+Right
  )

  @hotkey_map Map.new(@allowed_hotkeys, &{String.downcase(&1), &1})
  @modifier_order ~w(cmd ctrl alt shift)

  @hotkey_token_aliases %{
    "enter" => "return",
    "esc" => "escape",
    "arrowup" => "up",
    "arrowdown" => "down",
    "arrowleft" => "left",
    "arrowright" => "right",
    "command" => "cmd",
    "meta" => "cmd",
    "super" => "cmd",
    "control" => "ctrl",
    "option" => "alt",
    "=" => "plus",
    "-" => "minus",
    " " => "space"
  }

  @blocked_app_pattern ~r/\b(?:keychain|1password|bitwarden|lastpass|keepass|passwords|securityagent|loginwindow|authkit)\b/iu
  @open_only_system_app_pattern ~r/^(?:system ?settings|system ?preferences)$/iu

  @ordinary_control_pattern ~r/\b(?:sign[ -]?in|log[ -]?in|pass[ -]?(?:word|code|key)|2fa|two[ -]?factor|mfa|otp|one[ -]time (?:code|password)|security (?:code|key)|unlock|verification code|access token|secret key|grant access|allow access|approve request|allow once|allow always|always allow|autorizar|contraseña|iniciar sesi[oó]n)\b/iu
  @ordinary_control_prefix ~r/^(?:allow|approve|authorize|authenticate|trust|continue with (?:apple|google|microsoft))\b/iu
  @ordinary_control_cjk ~r/(?:密码|口令|登录|登入|驗證碼|验证码|パスワード|비밀번호)/u

  @doc "True for macOS System Settings / System Preferences (open-only, never input)."
  def is_open_only_system_app?(raw) when is_binary(raw) do
    Regex.match?(@open_only_system_app_pattern, String.trim(raw))
  end

  def is_open_only_system_app?(_), do: false

  @doc "Validate and return a desktop application name; blocks password managers and the lock screen."
  def parse_app_name(raw) when is_binary(raw) do
    app = String.trim(raw)

    cond do
      app == "" or String.length(app) > 120 or String.starts_with?(app, "-") or
          String.contains?(app, "..") or
          not Regex.match?(~r/^[A-Za-z0-9][A-Za-z0-9 ._+()-]{0,119}$/u, app) ->
        raise ArgumentError, "Invalid application name."

      Regex.match?(@blocked_app_pattern, app) ->
        raise HumanControlError

      true ->
        app
    end
  end

  def parse_app_name(_), do: raise(ArgumentError, "Provide a valid application name.")

  @doc "Validate and return an http/https URL; rejects javascript:, data:, file: and control chars."
  def parse_open_url(raw) when is_binary(raw) do
    trimmed = String.trim(raw)

    cond do
      trimmed == "" or String.length(trimmed) > 2048 or
          Regex.match?(~r/[\x00-\x20\x7f-\x9f]/u, trimmed) ->
        raise ArgumentError, "Provide a valid http or https URL."

      true ->
        case URI.parse(trimmed) do
          %URI{scheme: scheme, host: host}
          when scheme in ["http", "https"] and is_binary(host) and host != "" ->
            trimmed

          _ ->
            raise ArgumentError, "Only http and https URLs are allowed."
        end
    end
  end

  def parse_open_url(_), do: raise(ArgumentError, "Provide an http or https URL.")

  @doc "Canonicalize a hotkey against the allowlist; force-quit and unknown combos are rejected."
  def parse_hotkey(raw) when is_binary(raw) do
    trimmed = String.trim(raw)

    if trimmed == "" or String.length(trimmed) > 32 or
         Regex.match?(~r/[\x00-\x1f\x7f-\x9f]/u, trimmed) do
      raise ArgumentError, "Unsupported or blocked hotkey."
    end

    parts =
      trimmed
      |> String.split("+")
      |> Enum.map(fn part ->
        lower = part |> String.trim() |> String.downcase()
        Map.get(@hotkey_token_aliases, lower, lower)
      end)
      |> Enum.reject(&(&1 == ""))

    mods = Enum.filter(@modifier_order, &(&1 in parts))
    keys = Enum.reject(parts, &(&1 in @modifier_order))

    case Map.get(@hotkey_map, Enum.join(mods ++ keys, "+")) do
      nil -> raise ArgumentError, "Unsupported or blocked hotkey."
      canonical -> canonical
    end
  end

  def parse_hotkey(_), do: raise(ArgumentError, "Provide a valid hotkey.")

  @doc "Raise `HumanControlError` when a control label/hint is a human-only auth or permission step."
  def require_ordinary_control(label, hint \\ "") do
    name = control_words(label)
    hint_words = control_words(hint)
    combined = name <> " " <> hint_words

    if Regex.match?(@ordinary_control_pattern, combined) or
         Regex.match?(@ordinary_control_prefix, name) or
         Regex.match?(@ordinary_control_cjk, name) do
      raise HumanControlError
    end

    :ok
  end

  defp control_words(value) do
    value
    |> to_string()
    |> then(fn s ->
      case :unicode.characters_to_nfkc_binary(s) do
        bin when is_binary(bin) -> bin
        _ -> s
      end
    end)
    |> String.downcase()
    |> String.trim()
    |> String.replace(~r/\s+/u, " ")
  end

  @doc "True when text looks like a credential or secret (delegates to `ComputerUse.Policy`)."
  def contains_secret?(text), do: Policy.contains_secret?(text)
end
