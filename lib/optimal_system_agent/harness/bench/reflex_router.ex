defmodule OptimalSystemAgent.Harness.Bench.ReflexRouter do
  @moduledoc """
  Tier-0 deterministic command router, ported from Optimal Sky's
  `skyReflexRouter.ts` / `sky/reflex/{patterns,normalize,clickTargets}.ts`.

  Pure Elixir, no I/O: routes natural speech like "open WhatsApp", "scroll down
  a bit", "click the Send button" to a concrete action in well under a
  millisecond, and escalates anything compound, explanatory, deictic or
  ambiguous. Used by the SkyBench port (`Harness.Bench.Suite`) and available to
  OSA's agent loop as a cheap pre-LLM fast path.

  `route/2` returns a map `%{action: String.t(), confidence: float(),
  target: String.t() | nil, args: map() | nil}`. `action == "escalate"` means
  the request needs the LLM.
  """

  alias __MODULE__.ClickTargets

  @non_app_open_targets MapSet.new(~w(
    it this that them file folder directory link url page document doc
    project repo repository branch pr issue ticket tab window
  ))

  @miosa_name_pattern "(?:miosa|miasa|mias\\s+a|my\\s+as\\s+a|meosa|mosa|myosa|miyosa|me\\s+also|mi\\s+osa|my\\s+osa|mi\\s+oso|me\\s+osa)"

  @minimize_miosa_re Regex.compile!(
                       "^(?:(?:ok(?:ay)?|hey(?:\\s+sky)?|sky|please|just|um+|uh+|yo)[,\\s]+)*(?:(?:can|could|would)\\s+you\\s+)?(?:please\\s+)?(?:just\\s+)?(?:like\\s+)?(?:(?:lower|minimize|minimise|hide|tuck|collapse)\\s+(?:the\\s+)?#{@miosa_name_pattern}(?:\\s+(?:window|app))?|(?:get|move|push|put)\\s+(?:the\\s+)?#{@miosa_name_pattern}(?:\\s+(?:window|app))?\\s+(?:out\\s+of\\s+(?:the|my)\\s+way|down|away))(?:\\s+(?:for\\s+me|real\\s+quick|right\\s+now|now|please))?[.!?]?$",
                       "iu"
                     )

  @close_app_aliases %{
    "settings" => "System Settings",
    "system settings" => "System Settings",
    "system preferences" => "System Settings",
    "preferences" => "System Settings",
    "mac settings" => "System Settings",
    "arc" => "Arc",
    "chrome" => "Google Chrome",
    "google chrome" => "Google Chrome",
    "safari" => "Safari",
    "finder" => "Finder",
    "slack" => "Slack",
    "spotify" => "Spotify",
    "notes" => "Notes",
    "messages" => "Messages",
    "mail" => "Mail",
    "calendar" => "Calendar",
    "preview" => "Preview",
    "figma" => "Figma",
    "notion" => "Notion",
    "discord" => "Discord",
    "zoom" => "zoom.us",
    "calculator" => "Calculator"
  }

  @close_app_re Regex.compile!(
                  "^(?:(?:ok(?:ay)?|hey(?:\\s+sky)?|sky|please|just|um|uh)[,\\s]+)*(?:(?:can|could|would)\\s+you\\s+)?(?:please\\s+)?(?:just\\s+)?(?:close|quit|exit|dismiss)\\s+(?:the\\s+)?([a-z0-9][a-z0-9 .+-]{1,36}?)(?:\\s+(?:window|app|for\\s+me|right\\s+now|now|please))*[.!?]?$",
                  "iu"
                )

  @polite_prefix "^(?:(?:ok(?:ay)?|hey(?:\\s+sky)?|sky|please|just|um+|uh+|yo)[,\\s]+)*(?:(?:can|could|would)\\s+you\\s+)?(?:please\\s+)?(?:just\\s+)?(?:like\\s+)?"
  @polite_suffix "(?:\\s+(?:a\\s+(?:little\\s+)?bit|real\\s+quick|for\\s+me|right\\s+now|now|please))*[.!?]?$"

  @media_volume_rules [
    {Regex.compile!(
       "#{@polite_prefix}(?:volume\\s+up|(?:turn|crank|bump)\\s+up\\s+(?:the\\s+)?(?:volume|sound|audio)|(?:turn|crank|bump)\\s+(?:the\\s+)?(?:volume|sound|audio)\\s+up|(?:raise|increase)\\s+(?:the\\s+)?(?:volume|sound|audio))#{@polite_suffix}",
       "iu"
     ), ["AudioVolumeUp"], 0.97},
    {Regex.compile!(
       "#{@polite_prefix}(?:volume\\s+down|(?:turn|bring)\\s+down\\s+(?:the\\s+)?(?:volume|sound|audio)|(?:turn|bring)\\s+(?:the\\s+)?(?:volume|sound|audio)\\s+down|(?:lower|decrease|reduce)\\s+(?:the\\s+)?(?:volume|sound|audio))#{@polite_suffix}",
       "iu"
     ), ["AudioVolumeDown"], 0.97},
    {Regex.compile!(
       "#{@polite_prefix}(?:(?:toggle\\s+)?mute|unmute)(?:\\s+(?:that|it|this|(?:the\\s+)?(?:volume|sound|audio)))?#{@polite_suffix}",
       "iu"
     ), ["AudioVolumeMute"], 0.97},
    {Regex.compile!(
       "#{@polite_prefix}(?:play\\s*/\\s*pause|pause\\s*/\\s*play|play\\s+(?:or\\s+)?pause|toggle\\s+(?:play|playback)|(?:play|pause|resume)\\s+(?:the\\s+)?(?:music|media|playback|song|track))#{@polite_suffix}",
       "iu"
     ), ["MediaPlayPause"], 0.97},
    {Regex.compile!(
       "#{@polite_prefix}(?:(?:go\\s+to\\s+|play\\s+)?(?:the\\s+)?next\\s+(?:track|song)|skip\\s+(?:this\\s+|the\\s+)?(?:track|song))#{@polite_suffix}",
       "iu"
     ), ["MediaTrackNext"], 0.97},
    {Regex.compile!(
       "#{@polite_prefix}(?:(?:go\\s+to\\s+|play\\s+)?(?:the\\s+)?(?:previous|prev|last)\\s+(?:track|song))#{@polite_suffix}",
       "iu"
     ), ["MediaTrackPrevious"], 0.97}
  ]

  @word_to_tab_digit %{
    "one" => "1",
    "two" => "2",
    "three" => "3",
    "four" => "4",
    "five" => "5",
    "six" => "6",
    "seven" => "7",
    "eight" => "8",
    "nine" => "9"
  }

  @spoken_modifier_aliases %{
    "command" => "Cmd",
    "cmd" => "Cmd",
    "meta" => "Cmd",
    "super" => "Cmd",
    "control" => "Ctrl",
    "ctrl" => "Ctrl",
    "option" => "Alt",
    "opt" => "Alt",
    "alt" => "Alt",
    "shift" => "Shift"
  }

  @canonical_modifier_order ["Cmd", "Ctrl", "Alt", "Shift"]

  @spoken_special_key_aliases %{
    "tab" => "Tab",
    "backspace" => "Backspace",
    "back space" => "Backspace",
    "delete" => "Delete",
    "del" => "Delete",
    "forward delete" => "Delete",
    "space" => "Space",
    "spacebar" => "Space",
    "space bar" => "Space",
    "enter" => "Return",
    "return" => "Return",
    "escape" => "Escape",
    "esc" => "Escape",
    "up" => "Up",
    "up arrow" => "Up",
    "arrow up" => "Up",
    "down" => "Down",
    "down arrow" => "Down",
    "arrow down" => "Down",
    "left" => "Left",
    "left arrow" => "Left",
    "arrow left" => "Left",
    "right" => "Right",
    "right arrow" => "Right",
    "arrow right" => "Right",
    "home" => "Home",
    "end" => "End",
    "page up" => "PageUp",
    "pageup" => "PageUp",
    "pgup" => "PageUp",
    "page down" => "PageDown",
    "pagedown" => "PageDown",
    "pgdn" => "PageDown"
  }

  @spoken_modified_key_aliases Map.merge(@spoken_special_key_aliases, %{
                                 "zero" => "0",
                                 "one" => "1",
                                 "two" => "2",
                                 "three" => "3",
                                 "four" => "4",
                                 "five" => "5",
                                 "six" => "6",
                                 "seven" => "7",
                                 "eight" => "8",
                                 "nine" => "9",
                                 "plus" => "Plus",
                                 "+" => "Plus",
                                 "equals" => "Plus",
                                 "equal" => "Plus",
                                 "=" => "Plus",
                                 "minus" => "Minus",
                                 "-" => "Minus",
                                 "dash" => "Minus",
                                 "[" => "[",
                                 "left bracket" => "[",
                                 "open bracket" => "[",
                                 "]" => "]",
                                 "right bracket" => "]",
                                 "close bracket" => "]",
                                 "/" => "/",
                                 "slash" => "/",
                                 "," => ",",
                                 "comma" => ",",
                                 "." => ".",
                                 "period" => ".",
                                 "dot" => ".",
                                 "`" => "`",
                                 "backtick" => "`",
                                 "tilde" => "`"
                               })

  @spoken_hotkey_utterance_re Regex.compile!(
                                "^(?:please\\s+)?(?:press|hit|tap)\\s+(?:the\\s+)?(.+?)(?:\\s+please)?[.!?]?$",
                                "iu"
                              )

  @url_tlds "com|ai|io|app|dev|org|net|co|gg|so|sh|xyz|edu|gov"

  @web_first_app_domains MapSet.new(~w(
    linear.app vercel.app cash.app web.app netlify.app fly.app railway.app
  ))

  @open_url_utterance_re Regex.compile!(
                           "^(?:please\\s+)?(?:open|go\\s+to|navigate\\s+to|visit|launch|browse\\s+to)\\s+(?:the\\s+(?:site|website|url|link|page)\\s+)?(\\S+?)(?:\\s+please)?[.!?]?$",
                           "iu"
                         )

  @explicit_http_url_re Regex.compile!("^https?://[^\\s]+$", "iu")
  @localhost_url_re Regex.compile!("^localhost:\\d{1,5}(?:[/?#][^\\s]*)?$", "iu")

  @bare_domain_url_re Regex.compile!(
                        "^([a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)*\\.(?:#{@url_tlds}))(?::\\d{1,5})?(?:[/?#][^\\s]*)?$",
                        "iu"
                      )

  @browser_string_hotkey_rules [
    {Regex.compile!(
       "^(?:please\\s+)?(?:(?:open|show|go\\s+to)\\s+(?:my\\s+|the\\s+)?(?:browser\\s+)?history|browser\\s+history)(?:\\s+please)?[.!?]?$",
       "iu"
     ), :history},
    {Regex.compile!(
       "^(?:please\\s+)?(?:(?:open|show|toggle|go\\s+to)\\s+(?:my\\s+|the\\s+)?bookmarks?|bookmarks?)(?:\\s+please)?[.!?]?$",
       "iu"
     ), :bookmarks},
    {Regex.compile!(
       "^(?:please\\s+)?(?:open|show|go\\s+to)\\s+(?:my\\s+|the\\s+)?downloads(?:\\s+please)?[.!?]?$",
       "iu"
     ), :downloads},
    {Regex.compile!(
       "^(?:please\\s+)?find\\s+(?:on|in)\\s+(?:the\\s+|this\\s+)?page(?:\\s+please)?[.!?]?$",
       "iu"
     ), :find_page},
    {Regex.compile!(
       "^(?:please\\s+)?(?:go\\s+to\\s+|switch\\s+to\\s+)?next\\s+tab(?:\\s+please)?[.!?]?$",
       "iu"
     ), :next_tab},
    {Regex.compile!(
       "^(?:please\\s+)?(?:go\\s+to\\s+|switch\\s+to\\s+)?(?:previous|prev)\\s+tab(?:\\s+please)?[.!?]?$",
       "iu"
     ), :prev_tab},
    {Regex.compile!(
       "^(?:please\\s+)?reopen\\s+(?:the\\s+|last\\s+|closed\\s+|last\\s+closed\\s+)?tab(?:\\s+please)?[.!?]?$",
       "iu"
     ), :reopen_tab}
  ]

  @browser_nav_hotkey_rules [
    {Regex.compile!("^(?:please\\s+)?(?:go|navigate)\\s+back(?:\\s+please)?[.!?]?$", "iu"),
     :back},
    {Regex.compile!("^(?:please\\s+)?(?:go|navigate)\\s+forward(?:\\s+please)?[.!?]?$", "iu"),
     :forward},
    {Regex.compile!(
       "^(?:please\\s+)?(?:refresh|reload)(?:\\s+(?:the\\s+|this\\s+)?page)?(?:\\s+please)?[.!?]?$",
       "iu"
     ), :reload},
    {Regex.compile!(
       "^(?:please\\s+)?(?:open\\s+(?:a\\s+)?)?new\\s+tab(?:\\s+please)?[.!?]?$",
       "iu"
     ), :new_tab},
    {Regex.compile!(
       "^(?:please\\s+)?close\\s+(?:this\\s+|the\\s+|current\\s+)?tab(?:\\s+please)?[.!?]?$",
       "iu"
     ), :close_tab}
  ]

  @universal_hotkey_rules [
    {Regex.compile!(
       "^(?:please\\s+)?copy(?:\\s+(?:that|this|it|selection))?(?:\\s+please)?[.!?]?$",
       "iu"
     ), :copy, 0.96},
    {Regex.compile!(
       "^(?:please\\s+)?paste(?:\\s+(?:that|this|it|here))?(?:\\s+please)?[.!?]?$",
       "iu"
     ), :paste, 0.96},
    {Regex.compile!("^(?:please\\s+)?undo(?:\\s+(?:that|this|it))?(?:\\s+please)?[.!?]?$", "iu"),
     :undo, 0.96},
    {Regex.compile!("^(?:please\\s+)?redo(?:\\s+(?:that|this|it))?(?:\\s+please)?[.!?]?$", "iu"),
     :redo, 0.96},
    {Regex.compile!("^(?:please\\s+)?select\\s+all(?:\\s+please)?[.!?]?$", "iu"), :select_all,
     0.96},
    {Regex.compile!(
       "^(?:please\\s+)?(?:press|hit)\\s+(?:the\\s+)?(?:enter|return)(?:\\s+key)?(?:\\s+please)?[.!?]?$",
       "iu"
     ), :enter, 0.97},
    {Regex.compile!(
       "^(?:please\\s+)?(?:press|hit)\\s+(?:the\\s+)?(?:escape|esc)(?:\\s+key)?(?:\\s+please)?[.!?]?$",
       "iu"
     ), :escape, 0.97},
    {Regex.compile!(
       "^(?:please\\s+)?zoom\\s+in(?:\\s+(?:a\\s+(?:little\\s+)?bit|more|please))*[.!?]?$",
       "iu"
     ), :zoom_in, 0.96},
    {Regex.compile!(
       "^(?:please\\s+)?zoom\\s+out(?:\\s+(?:a\\s+(?:little\\s+)?bit|more|please))*[.!?]?$",
       "iu"
     ), :zoom_out, 0.96}
  ]

  @leading_filler_re Regex.compile!(
                       "^(?:(?:um+|uh+|hmm+|er+|ok(?:ay)?|alright|all\\s+right|cool|well|now|hey|hi|yo|so|please)(?:[,.!?\\s]+|$))+(?:(?:skye?|optimal)(?:[,.!?\\s]+|$))?",
                       "iu"
                     )

  @browser_app_patterns [
    ~r/\b(?:google\s+)?chrome\b/iu,
    ~r/\bchromium\b/iu,
    ~r/\barc\b/iu,
    ~r/\bsafari\b/iu,
    ~r/\bfirefox\b/iu,
    ~r/\bbrave(?:\s+browser)?\b/iu,
    ~r/\b(?:microsoft\s+)?edge\b/iu,
    ~r/\bdia\b/iu,
    ~r/\borion\b/iu,
    ~r/\bopera(?:\s+gs)?\b/iu,
    ~r/\bopera(?:\s+gx)?\b/iu,
    ~r/\bvivaldi\b/iu,
    ~r/\bzen(?:\s+browser)?\b/iu,
    ~r/\bcomet\b/iu,
    ~r/company\.thebrowser\.(?:browser|dia)/iu,
    ~r/com\.kagi\.kagimacos/iu
  ]

  # ── Public API ────────────────────────────────────────────────────────

  @doc "Route an utterance. Options: `:platform` (`:darwin` default, `:linux`, `:win32`)."
  @spec route(String.t(), keyword()) :: map()
  def route(utterance, opts \\ []) when is_binary(utterance) do
    platform = Keyword.get(opts, :platform, :darwin)
    input = %{utterance: utterance, active_app: Keyword.get(opts, :active_app)}

    raw_input = clean_text(utterance, 320)
    raw = strip_leading_fillers(raw_input)
    low = String.downcase(raw)

    if low == "" do
      %{action: "escalate", confidence: 0.5}
    else
      route_low(input, raw, low, platform)
    end
  end

  @doc "True when `active_app` names a known desktop web browser."
  def browser_app?(active_app) when is_binary(active_app) do
    trimmed = String.trim(active_app)
    trimmed != "" and Enum.any?(@browser_app_patterns, &Regex.match?(&1, trimmed))
  end

  def browser_app?(_), do: false

  defp run_regex(regex, str, captures \\ 1) do
    case Regex.run(regex, str, capture: :all) do
      nil -> nil
      [full | rest] -> [full | Enum.map(0..(captures - 1), fn i -> Enum.at(rest, i, "") end)]
    end
  end

  def clean_text(raw, max) do
    raw
    |> String.replace(~r/[\x00-\x1f\x7f-\x9f]/u, " ")
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
    |> String.slice(0, max)
  end

  def strip_trailing_punct(value), do: String.replace(value, ~r/[.!?,;:]+$/, "") |> String.trim()

  def strip_leading_fillers(raw_input) do
    stripped = Regex.replace(@leading_filler_re, raw_input, "") |> String.trim()
    if stripped == "", do: raw_input, else: stripped
  end

  # ── Routing cascade ───────────────────────────────────────────────────

  defp route_low(input, raw, low, platform) do
    cond do
      Regex.match?(@minimize_miosa_re, low) ->
        %{action: "minimize_miosa", confidence: 0.98}

      close_app_match = run_regex(@close_app_re, low) ->
        resolve_close_app(close_app_match) || continue_route(input, raw, low, platform)

      true ->
        continue_route(input, raw, low, platform)
    end
  end

  defp resolve_close_app([_, candidate]) do
    key = candidate |> String.trim() |> String.downcase()

    case Map.get(@close_app_aliases, key) do
      nil ->
        nil

      app ->
        %{action: "close_app", target: app, args: %{app: app}, confidence: 0.97}
    end
  end

  defp resolve_close_app(_), do: nil

  defp continue_route(input, raw, low, platform) do
    media_rule =
      Enum.find(@media_volume_rules, fn {pattern, _keys, _conf} -> Regex.match?(pattern, low) end)

    if media_rule do
      {_pattern, keys, confidence} = media_rule
      %{action: "hotkey", args: %{keys: keys}, confidence: confidence}
    else
      route_after_media(input, raw, low, platform)
    end
  end

  defp route_after_media(input, raw, low, platform) do
    if stop?(low) do
      %{action: "stop", confidence: 0.98}
    else
      is_fly_out_phrase =
        Regex.match?(~r/^fly\s+out(?:\s+(?:and\s+)?(?:check|to|open))?\s+[^,;.!?]{1,40}$/iu, low)

      if explicit_escalation?(low, is_fly_out_phrase) do
        %{action: "escalate", confidence: 0.98}
      else
        route_simple(input, raw, low, platform)
      end
    end
  end

  defp stop?(low) do
    Regex.match?(
      ~r/^(?:(?:wait|hold\s+on)[,\s]+)*(?:please\s+)?(?:stop|cancel|halt|abort|pause|quiet|never\s*mind)(?:[,\s]+(?:stop|cancel|halt|abort|now|please|that|it))*[.!?]?$/iu,
      low
    )
  end

  defp explicit_escalation?(low, is_fly_out_phrase) do
    words = low |> String.split(~r/\s+/, trim: true) |> length()

    Regex.match?(
      ~r/\b(?:show\s+me|point\s+(?:at|to|out)|draw|circle|underline|highlight|annotate|sketch)\b/iu,
      low
    ) or
      Regex.match?(
        ~r/\b(?:refactor|implement|debug|write|explain|summarize|analyze|analyse|compare|translate|draft|compose|fix\s+(?:the\s+)?bug|middleware|function|class|test|review|deploy|architecture|pull\s+request|commit|error|exception|stack\s+trace)\b/iu,
        low
      ) or
      Regex.match?(
        ~r/^(?:what|why|how|when|where|who|which|can\s+you|could\s+you|would\s+you|is\s+there|are\s+there|do\s+you|does|should|tell\s+me)\b/iu,
        low
      ) or
      String.ends_with?(low, "?") or
      Regex.match?(~r/[,;]/u, low) or
      Regex.match?(
        ~r/\b(?:and\s+then|then|after\s+that|after|before|while|once|until|because|so\s+that|if|unless|only\s+if)\b/iu,
        low
      ) or
      (not is_fly_out_phrase and Regex.match?(~r/\band\b/iu, low)) or
      words > 8
  end

  defp route_simple(input, raw, low, platform) do
    is_mac = platform == :darwin
    mod = if is_mac, do: "Meta", else: "Control"
    hotkey_mod = if is_mac, do: "Cmd", else: "Ctrl"
    in_browser = browser_app?(input[:active_app])

    cond do
      # Fly out / fly in
      fly_out_match =
          run_regex(
            ~r/^(?:fly\s+out(?:\s+(?:and\s+)?(?:check|to|open))?|leave\s+space(?:\s+for)?)\s*(.*)$/iu,
            raw
          ) ->
        [_, target] = fly_out_match
        target = strip_trailing_punct(target)

        Map.merge(
          %{action: "fly-out", confidence: 0.96},
          if(target != "", do: %{target: target}, else: %{})
        )

      Regex.match?(
        ~r/^(?:please\s+)?(?:fly\s+in|come\s+back(?:\s+(?:home|inside|in|here))?|return\s+(?:home|inside|to\s+miosa))(?:\s+please)?[.!?]?$/iu,
        low
      ) ->
        %{action: "fly-in", confidence: 0.96}

      # Browser-only hotkeys
      browser_rule =
          Enum.find(@browser_string_hotkey_rules, fn {pattern, _kind} ->
            Regex.match?(pattern, low)
          end) ->
        {_pattern, kind} = browser_rule
        keys = browser_string_keys(kind, is_mac, hotkey_mod)

        if in_browser,
          do: %{action: "hotkey", args: %{keys: keys}, confidence: 0.97},
          else: %{action: "escalate", confidence: 0.5}

      tab_num_match =
          run_regex(
            ~r/^(?:please\s+)?(?:(?:switch|go)\s+to\s+)?tab\s+(1|2|3|4|5|6|7|8|9|one|two|three|four|five|six|seven|eight|nine)(?:\s+please)?[.!?]?$/iu,
            low
          ) ->
        if not in_browser do
          %{action: "escalate", confidence: 0.5}
        else
          [_, token] = tab_num_match
          digit = Map.get(@word_to_tab_digit, String.downcase(token), token)
          %{action: "hotkey", args: %{keys: "#{hotkey_mod}+#{digit}"}, confidence: 0.97}
        end

      # System Settings
      Regex.match?(
        ~r/^(?:please\s+)?(?:(?:open|launch|show|click(?:\s+on)?)\s+)?(?:the\s+)?system\s+(?:settings|preferences)(?:\s+please)?[.!?]?$/iu,
        low
      ) ->
        %{action: "open_app", target: "System Settings", confidence: 0.97}

      Regex.match?(~r/^(?:please\s+)?open\s+(?:the\s+)?settings(?:\s+please)?[.!?]?$/iu, low) ->
        %{action: "open_app", target: "System Settings", confidence: 0.96}

      # Browser navigation hotkeys
      nav_rule =
          Enum.find(@browser_nav_hotkey_rules, fn {pattern, _kind} ->
            Regex.match?(pattern, low)
          end) ->
        {_pattern, kind} = nav_rule

        if in_browser,
          do: %{
            action: "hotkey",
            args: %{keys: browser_nav_keys(kind, platform, mod)},
            confidence: 0.96
          },
          else: %{action: "escalate", confidence: 0.5}

      # Universal OS hotkeys
      univ_rule =
          Enum.find(@universal_hotkey_rules, fn {pattern, _kind, _conf} ->
            Regex.match?(pattern, low)
          end) ->
        {_pattern, kind, confidence} = univ_rule

        %{
          action: "hotkey",
          args: %{keys: universal_keys(kind, platform, mod)},
          confidence: confidence
        }

      # Explicit spoken hotkeys
      spoken_hotkey = match_spoken_hotkey(low) ->
        %{action: "hotkey", args: %{keys: spoken_hotkey}, confidence: 0.97}

      # Snap
      snap_match =
          run_regex(
            ~r/^(?:please\s+)?(?:snap|tile|dock)(?:\s+(?:the\s+|this\s+)?(?:window|app|[a-z0-9._-]{1,24}))?\s+(?:to\s+(?:the\s+)?)?(top-left|top-right|bottom-left|bottom-right|top\s+left|top\s+right|bottom\s+left|bottom\s+right|left|right|full|center|top|bottom)(?:\s+please)?[.!?]?$/iu,
            low
          ) ->
        [_, preset] = snap_match
        preset = String.replace(preset, ~r/\s+/u, "-")
        %{action: "snap", args: %{preset: preset}, confidence: 0.97}

      # Resize
      Regex.match?(
        ~r/^(?:please\s+)?(?:make\s+(?:it|this|that|the\s+card|the\s+window)\s+|resize\s+(?:it\s+)?(?:to\s+)?)?(bigger|larger|expand|grow|huge)(?:\s+please)?[.!?]?$/iu,
        low
      ) ->
        %{action: "resize", args: %{preset: "large"}, confidence: 0.95}

      Regex.match?(
        ~r/^(?:please\s+)?(?:make\s+(?:it|this|that|the\s+card|the\s+window)\s+|resize\s+(?:it\s+)?(?:to\s+)?)?(smaller|shrink|compact|tiny)(?:\s+please)?[.!?]?$/iu,
        low
      ) ->
        %{action: "resize", args: %{preset: "compact"}, confidence: 0.95}

      # Scroll
      scroll_match =
          run_regex(
            ~r/^(?:please\s+)?scroll\s+(?:(up|down|left|right)(?:\s+(?:a\s+bit|a\s+little|more))?|(?:all\s+the\s+way\s+)?(?:to\s+)?(?:the\s+)?(top|bottom))(?:\s+please)?[.!?]?$/iu,
            low,
            2
          ) ->
        [_, dir, edge] = scroll_match
        direction = String.downcase(if(dir != "", do: dir, else: edge))
        %{action: "scroll", args: %{direction: direction}, confidence: 0.96}

      open_url_target = extract_open_url_target(raw) ->
        %{
          action: "open_url",
          target: open_url_target,
          args: %{url: open_url_target},
          confidence: 0.97
        }

      # Switch to / focus / go to desktop app
      switch_match =
          run_regex(
            ~r/^(?:please\s+)?(?:switch\s+to|focus|bring\s+up|go\s+to)\s+([a-z0-9][a-z0-9 ._-]{0,40})[.!?]?$/iu,
            raw
          ) ->
        [_, target] = switch_match
        target = strip_trailing_punct(target)
        target_words = target |> String.downcase() |> String.split(~r/\s+/, trim: true)

        looks_like_url =
          Regex.match?(~r/\.(?:com|org|net|io|ai|dev|app|co|gov|edu|gg|tv)\b/iu, target)

        if not looks_like_url and length(target_words) in 1..4 and
             not MapSet.member?(@non_app_open_targets, hd(target_words)) do
          %{action: "open_app", target: target, confidence: 0.96}
        else
          route_after_app(input, raw, low)
        end

      true ->
        route_after_app(input, raw, low)
    end
  end

  defp route_after_app(_input, raw, _low) do
    cond do
      # Close
      close_match =
          run_regex(
            ~r/^(?:please\s+)?(?:close|dismiss|hide|shut|quit)\s+(?:the\s+)?([a-z0-9][a-z0-9 ._-]{0,40})[.!?]?$/iu,
            raw
          ) ->
        [_, phrase] = close_match
        phrase = strip_trailing_punct(phrase)
        %{action: "close", target: phrase, confidence: 0.95}

      # Open
      open_match =
          run_regex(
            ~r/^(?:please\s+)?(open|launch|create|show(?!\s+me\b))\s+(?:(a|an|the|new)\s+)?([a-z0-9][a-z0-9 ._-]{0,40})[.!?]?$/iu,
            raw,
            3
          ) ->
        [verb, article, phrase] = normalize_run(open_match)
        verb = String.downcase(verb)
        article = String.downcase(article)
        phrase = strip_trailing_punct(phrase)
        phrase_words = phrase |> String.downcase() |> String.split(~r/\s+/, trim: true)

        cond do
          verb in ["open", "launch"] and article == "" and length(phrase_words) in 1..4 and
              not MapSet.member?(@non_app_open_targets, hd(phrase_words)) ->
            clean_app = phrase |> String.replace(~r/\.app$/iu, "") |> String.trim()

            %{
              action: "open_app",
              target: if(clean_app == "", do: phrase, else: clean_app),
              confidence: 0.96
            }

          article in ["a", "an", "new"] or verb == "create" ->
            %{action: "open", target: phrase, confidence: 0.95}

          true ->
            %{action: "escalate", confidence: 0.5}
        end

      ClickTargets.click_utterance?(raw) ->
        target = ClickTargets.match_target(raw)

        if is_nil(target) do
          %{action: "escalate", confidence: 0.98}
        else
          %{action: "click_target", target: target, args: %{target: target}, confidence: 0.92}
        end

      true ->
        %{action: "escalate", confidence: 0.5}
    end
  end

  defp normalize_run(run) do
    case run do
      [_, verb] -> [verb, "", ""]
      [_, verb, article] -> [verb, article, ""]
      [_, verb, article, phrase] -> [verb, article, phrase]
      _ -> ["", "", ""]
    end
  end

  # ── Hotkey key builders ───────────────────────────────────────────────

  defp browser_string_keys(:history, is_mac, _hotkey_mod),
    do: if(is_mac, do: "Cmd+Y", else: "Ctrl+H")

  defp browser_string_keys(:bookmarks, _is_mac, hotkey_mod), do: "#{hotkey_mod}+Shift+B"
  defp browser_string_keys(:downloads, _is_mac, hotkey_mod), do: "#{hotkey_mod}+J"
  defp browser_string_keys(:find_page, _is_mac, hotkey_mod), do: "#{hotkey_mod}+F"
  defp browser_string_keys(:next_tab, _is_mac, _hotkey_mod), do: "Ctrl+Tab"
  defp browser_string_keys(:prev_tab, _is_mac, _hotkey_mod), do: "Ctrl+Shift+Tab"
  defp browser_string_keys(:reopen_tab, _is_mac, hotkey_mod), do: "#{hotkey_mod}+Shift+T"

  defp browser_nav_keys(:back, :darwin, _mod), do: ["Meta", "["]
  defp browser_nav_keys(:back, _platform, _mod), do: ["Alt", "ArrowLeft"]
  defp browser_nav_keys(:forward, :darwin, _mod), do: ["Meta", "]"]
  defp browser_nav_keys(:forward, _platform, _mod), do: ["Alt", "ArrowRight"]
  defp browser_nav_keys(:reload, _platform, mod), do: [mod, "r"]
  defp browser_nav_keys(:new_tab, _platform, mod), do: [mod, "t"]
  defp browser_nav_keys(:close_tab, _platform, mod), do: [mod, "w"]

  defp universal_keys(:copy, _platform, mod), do: [mod, "c"]
  defp universal_keys(:paste, _platform, mod), do: [mod, "v"]
  defp universal_keys(:undo, _platform, mod), do: [mod, "z"]
  defp universal_keys(:redo, :darwin, _mod), do: ["Meta", "Shift", "z"]
  defp universal_keys(:redo, _platform, _mod), do: ["Control", "y"]
  defp universal_keys(:select_all, _platform, mod), do: [mod, "a"]
  defp universal_keys(:enter, _platform, _mod), do: ["Return"]
  defp universal_keys(:escape, _platform, _mod), do: ["Escape"]
  defp universal_keys(:zoom_in, _platform, mod), do: [mod, "="]
  defp universal_keys(:zoom_out, _platform, mod), do: [mod, "-"]

  # ── Spoken hotkeys ────────────────────────────────────────────────────

  defp match_spoken_hotkey(low) do
    case run_regex(@spoken_hotkey_utterance_re, low) do
      [_, body] ->
        body = body |> strip_trailing_punct() |> String.trim()

        cond do
          body == "" ->
            nil

          Regex.match?(~r/\bbutton$/iu, body) ->
            nil

          true ->
            body = body |> String.replace(~r/\s+key$/iu, "") |> String.trim()
            if body == "", do: nil, else: parse_spoken_hotkey(body)
        end

      _ ->
        nil
    end
  end

  defp parse_spoken_hotkey(body) do
    normalized =
      body
      |> String.replace(~r/\+\+$/u, " plus")
      |> String.replace(~r/(?<=[\s+])\+$|^\+$/u, " plus")
      |> String.replace(~r/\s*\+\s*/u, " ")
      |> String.trim()

    tokens = String.split(normalized, ~r/\s+/, trim: true)
    if tokens == [], do: nil, else: parse_hotkey_tokens(tokens)
  end

  defp parse_hotkey_tokens(tokens) do
    {mod_tokens, rest} = Enum.split_while(tokens, &Map.has_key?(@spoken_modifier_aliases, &1))

    mods =
      Enum.reduce(mod_tokens, MapSet.new(), fn token, acc ->
        MapSet.put(acc, Map.fetch!(@spoken_modifier_aliases, token))
      end)

    key_phrase = Enum.join(rest, " ")

    cond do
      key_phrase == "" ->
        nil

      MapSet.size(mods) == 0 ->
        cond do
          special = Map.get(@spoken_special_key_aliases, key_phrase) -> special
          Regex.match?(~r/^f(?:[1-9]|1[0-2])$/u, key_phrase) -> String.upcase(key_phrase)
          true -> nil
        end

      true ->
        key =
          Map.get(@spoken_modified_key_aliases, key_phrase) ||
            cond do
              Regex.match?(~r/^[a-z0-9]$/u, key_phrase) -> String.upcase(key_phrase)
              Regex.match?(~r/^f(?:[1-9]|1[0-2])$/u, key_phrase) -> String.upcase(key_phrase)
              true -> nil
            end

        if key do
          ordered_mods = Enum.filter(@canonical_modifier_order, &MapSet.member?(mods, &1))
          Enum.join(ordered_mods ++ [key], "+")
        else
          nil
        end
    end
  end

  # ── URL extraction ────────────────────────────────────────────────────

  defp extract_open_url_target(raw) do
    case run_regex(@open_url_utterance_re, raw) do
      [_, candidate] ->
        candidate = strip_trailing_punct(candidate)

        normalized =
          cond do
            candidate == "" ->
              nil

            Regex.match?(@explicit_http_url_re, candidate) ->
              downcase_origin(candidate)

            Regex.match?(@localhost_url_re, candidate) ->
              "http://" <> candidate

            domain_match = run_regex(@bare_domain_url_re, candidate) ->
              [_, host_full] = domain_match
              host = String.downcase(host_full)

              rest =
                binary_part(
                  candidate,
                  byte_size(host_full),
                  byte_size(candidate) - byte_size(host_full)
                )

              single_label_dot_app = Regex.match?(~r/^[^.]+\.app$/u, host)

              if single_label_dot_app and rest == "" and
                   not MapSet.member?(@web_first_app_domains, host) do
                nil
              else
                "https://" <> host <> rest
              end

            true ->
              nil
          end

        if normalized && valid_http_url?(normalized), do: normalized, else: nil

      _ ->
        nil
    end
  end

  defp downcase_origin(url) do
    Regex.replace(~r/^(https?:\/\/[^\/?#]+)/iu, url, fn _whole, origin ->
      String.downcase(origin)
    end)
  end

  defp valid_http_url?(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        not Regex.match?(~r/[\s\x00-\x1f]/u, url)

      _ ->
        false
    end
  end
end
