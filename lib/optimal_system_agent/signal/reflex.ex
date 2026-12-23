defmodule OptimalSystemAgent.Signal.Reflex do
  @moduledoc """
  Tier-0 deterministic reflex router — a pure Elixir port of Optimal Sky's
  `sky/reflex/*` rules (`patterns.ts`, `normalize.ts`, `clickTargets.ts`).

  Simple spoken/text UI commands (open app, switch window, scroll, hotkeys,
  media keys, zoom, urgent stop, snap/resize, click a named control) resolve
  in well under a millisecond without touching an LLM. Everything ambiguous,
  multi-step, question-shaped, or safety-sensitive escalates with high
  confidence so the full agent loop handles it.

  Pure functions only. The 15-second repeat memory is passed in and returned
  as an immutable map (`route/2` returns `{decision, memory}`); callers that
  want persistence (e.g. `Agent.ReflexFastPath`) own the storage.

  Safety invariants carried over from Sky:
    * Urgent stop (`Wait, stop, stop`) is matched BEFORE the comma/question
      escalation check so it halts immediately.
    * Questions, commas/semicolons, multi-step connectors, coding verbs and
      utterances longer than 8 words always escalate (confidence 0.98).
    * Click targets refuse deictics, colors/visual descriptors, spatial
      ordinals, generic glyph nouns and unnamed buttons (`click that`,
      `click the red icon`, `click the top right button`) and escalate.
    * Browser-only shortcuts only fire when `active_app` is a known browser.
  """

  @type decision :: %{
          required(:action) => String.t(),
          optional(:target) => String.t(),
          optional(:args) => map(),
          required(:confidence) => float(),
          optional(:reason) => String.t(),
          optional(:engine_used) => String.t(),
          optional(:model) => String.t(),
          optional(:provider) => String.t(),
          optional(:latency_ms) => non_neg_integer()
        }

  @repeat_window_ms 15_000
  @default_confidence_threshold 0.7

  # ── Constants ────────────────────────────────────────────────────────────

  @non_app_open_targets MapSet.new(~w(
    it this that them file folder directory link url page document doc
    project repo repository branch pr issue ticket tab window
  ))

  @miosa_name_pattern "(?:miosa|miasa|mias\\s+a|my\\s+as\\s+a|meosa|mosa|myosa|miyosa|me\\s+also|mi\\s+osa|my\\s+osa|mi\\s+oso|me\\s+osa)"

  @minimize_miosa_re Regex.compile!(
                       "^(?:(?:ok(?:ay)?|hey(?:\\s+sky)?|sky|please|just|um+|uh+|yo)[,\\s]+)*(?:(?:can|could|would)\\s+you\\s+)?(?:please\\s+)?(?:just\\s+)?(?:like\\s+)?(?:(?:lower|minimize|minimise|hide|tuck|collapse)\\s+(?:the\\s+)?#{@miosa_name_pattern}(?:\\s+(?:window|app))?|(?:get|move|push|put)\\s+(?:the\\s+)?#{@miosa_name_pattern}(?:\\s+(?:window|app))?\\s+(?:out\\s+of\\s+(?:the|my)\\s+way|down|away))(?:\\s+(?:for\\s+me|real\\s+quick|right\\s+now|now|please))?[.!?]?$",
                       "i"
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
                  "i"
                )

  @polite_prefix "^(?:(?:ok(?:ay)?|hey(?:\\s+sky)?|sky|please|just|um+|uh+|yo)[,\\s]+)*(?:(?:can|could|would)\\s+you\\s+)?(?:please\\s+)?(?:just\\s+)?(?:like\\s+)?"

  @polite_suffix "(?:\\s+(?:a\\s+(?:little\\s+)?bit|real\\s+quick|for\\s+me|right\\s+now|now|please))*[.!?]?$"

  @media_volume_rules [
    {Regex.compile!(
       @polite_prefix <>
         "(?:volume\\s+up|(?:turn|crank|bump)\\s+up\\s+(?:the\\s+)?(?:volume|sound|audio)|(?:turn|crank|bump)\\s+(?:the\\s+)?(?:volume|sound|audio)\\s+up|(?:raise|increase)\\s+(?:the\\s+)?(?:volume|sound|audio))" <>
         @polite_suffix,
       "i"
     ), ["AudioVolumeUp"], 0.97},
    {Regex.compile!(
       @polite_prefix <>
         "(?:volume\\s+down|(?:turn|bring)\\s+down\\s+(?:the\\s+)?(?:volume|sound|audio)|(?:turn|bring)\\s+(?:the\\s+)?(?:volume|sound|audio)\\s+down|(?:lower|decrease|reduce)\\s+(?:the\\s+)?(?:volume|sound|audio))" <>
         @polite_suffix,
       "i"
     ), ["AudioVolumeDown"], 0.97},
    {Regex.compile!(
       @polite_prefix <>
         "(?:(?:toggle\\s+)?mute|unmute)(?:\\s+(?:that|it|this|(?:the\\s+)?(?:volume|sound|audio)))?" <>
         @polite_suffix,
       "i"
     ), ["AudioVolumeMute"], 0.97},
    {Regex.compile!(
       @polite_prefix <>
         "(?:play\\s*\\/\\s*pause|pause\\s*\\/\\s*play|play\\s+(?:or\\s+)?pause|toggle\\s+(?:play|playback)|(?:play|pause|resume)\\s+(?:the\\s+)?(?:music|media|playback|song|track))" <>
         @polite_suffix,
       "i"
     ), ["MediaPlayPause"], 0.97},
    {Regex.compile!(
       @polite_prefix <>
         "(?:(?:go\\s+to\\s+|play\\s+)?(?:the\\s+)?next\\s+(?:track|song)|skip\\s+(?:this\\s+|the\\s+)?(?:track|song))" <>
         @polite_suffix,
       "i"
     ), ["MediaTrackNext"], 0.97},
    {Regex.compile!(
       @polite_prefix <>
         "(?:(?:go\\s+to\\s+|play\\s+)?(?:the\\s+)?(?:previous|prev|last)\\s+(?:track|song))" <>
         @polite_suffix,
       "i"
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
                                "i"
                              )

  @url_tlds "com|ai|io|app|dev|org|net|co|gg|so|sh|xyz|edu|gov"

  @web_first_app_domains MapSet.new(~w(
    linear.app vercel.app cash.app web.app netlify.app fly.app railway.app
  ))

  @open_url_utterance_re Regex.compile!(
                           "^(?:please\\s+)?(?:open|go\\s+to|navigate\\s+to|visit|launch|browse\\s+to)\\s+(?:the\\s+(?:site|website|url|link|page)\\s+)?(\\S+?)(?:\\s+please)?[.!?]?$",
                           "i"
                         )

  @explicit_http_url_re ~r/^https?:\/\/[^\s]+$/i
  @localhost_url_re ~r/^localhost:\d{1,5}(?:[\/?#][^\s]*)?$/i

  @bare_domain_url_re Regex.compile!(
                        "^([a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)*\\.(?:#{@url_tlds}))(?::\\d{1,5})?(?:[\\/?#][^\\s]*)?$",
                        "i"
                      )

  @browser_string_hotkey_rules [
    {~r/^(?:please\s+)?(?:(?:open|show|go\s+to)\s+(?:my\s+|the\s+)?(?:browser\s+)?history|browser\s+history)(?:\s+please)?[.!?]?$/i,
     :history},
    {~r/^(?:please\s+)?(?:(?:open|show|toggle|go\s+to)\s+(?:my\s+|the\s+)?bookmarks?|bookmarks?)(?:\s+please)?[.!?]?$/i,
     :bookmarks},
    {~r/^(?:please\s+)?(?:open|show|go\s+to)\s+(?:my\s+|the\s+)?downloads(?:\s+please)?[.!?]?$/i,
     :downloads},
    {~r/^(?:please\s+)?find\s+(?:on|in)\s+(?:the\s+|this\s+)?page(?:\s+please)?[.!?]?$/i, :find},
    {~r/^(?:please\s+)?(?:go\s+to\s+|switch\s+to\s+)?next\s+tab(?:\s+please)?[.!?]?$/i,
     :next_tab},
    {~r/^(?:please\s+)?(?:go\s+to\s+|switch\s+to\s+)?(?:previous|prev)\s+tab(?:\s+please)?[.!?]?$/i,
     :prev_tab},
    {~r/^(?:please\s+)?reopen\s+(?:the\s+|last\s+|closed\s+|last\s+closed\s+)?tab(?:\s+please)?[.!?]?$/i,
     :reopen_tab}
  ]

  @browser_nav_hotkey_rules [
    {~r/^(?:please\s+)?(?:go|navigate)\s+back(?:\s+please)?[.!?]?$/i, :back},
    {~r/^(?:please\s+)?(?:go|navigate)\s+forward(?:\s+please)?[.!?]?$/i, :forward},
    {~r/^(?:please\s+)?(?:refresh|reload)(?:\s+(?:the\s+|this\s+)?page)?(?:\s+please)?[.!?]?$/i,
     :refresh},
    {~r/^(?:please\s+)?(?:open\s+(?:a\s+)?)?new\s+tab(?:\s+please)?[.!?]?$/i, :new_tab},
    {~r/^(?:please\s+)?close\s+(?:this\s+|the\s+|current\s+)?tab(?:\s+please)?[.!?]?$/i,
     :close_tab}
  ]

  @universal_hotkey_rules [
    {~r/^(?:please\s+)?copy(?:\s+(?:that|this|it|selection))?(?:\s+please)?[.!?]?$/i, {:mod, "c"},
     0.96},
    {~r/^(?:please\s+)?paste(?:\s+(?:that|this|it|here))?(?:\s+please)?[.!?]?$/i, {:mod, "v"},
     0.96},
    {~r/^(?:please\s+)?undo(?:\s+(?:that|this|it))?(?:\s+please)?[.!?]?$/i, {:mod, "z"}, 0.96},
    {~r/^(?:please\s+)?redo(?:\s+(?:that|this|it))?(?:\s+please)?[.!?]?$/i, :redo, 0.96},
    {~r/^(?:please\s+)?select\s+all(?:\s+please)?[.!?]?$/i, {:mod, "a"}, 0.96},
    {~r/^(?:please\s+)?(?:press|hit)\s+(?:the\s+)?(?:enter|return)(?:\s+key)?(?:\s+please)?[.!?]?$/i,
     {:literal, ["Return"]}, 0.97},
    {~r/^(?:please\s+)?(?:press|hit)\s+(?:the\s+)?(?:escape|esc)(?:\s+key)?(?:\s+please)?[.!?]?$/i,
     {:literal, ["Escape"]}, 0.97},
    {~r/^(?:please\s+)?zoom\s+in(?:\s+(?:a\s+(?:little\s+)?bit|more|please))*[.!?]?$/i,
     {:mod, "="}, 0.96},
    {~r/^(?:please\s+)?zoom\s+out(?:\s+(?:a\s+(?:little\s+)?bit|more|please))*[.!?]?$/i,
     {:mod, "-"}, 0.96}
  ]

  @browser_app_patterns [
    ~r/\b(?:google\s+)?chrome\b/i,
    ~r/\bchromium\b/i,
    ~r/\barc\b/i,
    ~r/\bsafari\b/i,
    ~r/\bfirefox\b/i,
    ~r/\bbrave(?:\s+browser)?\b/i,
    ~r/\b(?:microsoft\s+)?edge\b/i,
    ~r/\bdia\b/i,
    ~r/\borion\b/i,
    ~r/\bopera(?:\s+gx)?\b/i,
    ~r/\bvivaldi\b/i,
    ~r/\bzen(?:\s+browser)?\b/i,
    ~r/\bcomet\b/i,
    ~r/company\.thebrowser\.(?:browser|dia)/i,
    ~r/com\.kagi\.kagimacos/i
  ]

  @click_utterance_re Regex.compile!(
                        "^(?:please\\s+)?(?:click|press|tap|hit|select)\\s+(?:on\\s+)?(.+?)(?:\\s+please)?[.!?]?$",
                        "i"
                      )

  @click_leading_non_literal_re ~r/^(?:this|that|these|those|my|your|his|her|its|our|their|some|any|a|an|another|other)\b/i

  @click_spatial_prep_re ~r/\b(?:next\s+to|on\s+the|in\s+the|at\s+the|to\s+the|of\s+the|by\s+the|near|beside|above|below|under|underneath|behind|between|around|over\s+here|over\s+there)\b/i

  @click_deictic_words MapSet.new(~w(
    it this that them those these here there one ones something anything
    everything nothing thing things stuff cursor pointer spot place area region part
  ))

  @click_visual_descriptors MapSet.new(~w(
    red blue green yellow orange purple violet pink magenta black white gray
    grey dark light bright teal cyan gold silver brown maroon navy indigo beige
    colored coloured big small tiny little large huge round circular square
    rectangular triangular pill shaded highlighted glowing blinking spinning
    dotted striped outlined filled solid transparent translucent blurred
  ))

  @click_spatial_ordinal_words MapSet.new(~w(
    top bottom left right upper lower middle center centre corner top-left
    top-right bottom-left bottom-right side edge far nearest closest first
    second third fourth fifth sixth seventh eighth ninth tenth last 1st 2nd 3rd
    4th 5th other another same different two three four five
  ))

  @click_visual_glyph_nouns MapSet.new(~w(
    icon icons avatar photo picture image img thumbnail logo badge symbol glyph
    dot dots circle arrow arrows chevron caret gear cog hamburger bell heart star
    trash bin pencil checkmark tick cross x plus minus bar slider checkbox radio
    input textbox field box row column cell card tile panel window modal dialog
    popup dropdown banner header footer sidebar toolbar
  ))

  @click_trailing_role_words MapSet.new(~w(
    button btn tab link item option element control toggle switch menu
  ))

  @leading_filler_re Regex.compile!(
                       "^(?:(?:um+|uh+|hmm+|er+|ok(?:ay)?|alright|all\\s+right|cool|well|now|hey|hi|yo|so|please)(?:[,.!?\\s]+|$))+(?:(?:skye?|optimal)(?:[,.!?\\s]+|$))?",
                       "i"
                     )

  @generic_repeat_re Regex.compile!(
                       "^(?:please\\s+)?(?:(?:do\\s+(?:that|it)\\s+)?again|one\\s+more\\s+time|a\\s+(?:little|bit)\\s+more|repeat(?:\\s+(?:that|it))?)(?:\\s+please)?[.!?]?$",
                       "i"
                     )

  @scroll_repeat_re Regex.compile!(
                      "^(?:please\\s+)?(?:keep\\s+scrolling|scroll\\s+(?:a\\s+(?:little|bit)\\s+)?more)(?:\\s+please)?[.!?]?$",
                      "i"
                    )

  @urgent_stop_re Regex.compile!(
                    "^(?:(?:wait|hold\\s+on)[,\\s]+)*(?:please\\s+)?(?:stop|cancel|halt|abort|pause|quiet|never\\s*mind)(?:[,\\s]+(?:stop|cancel|halt|abort|now|please|that|it))*[.!?]?$",
                    "i"
                  )

  @fly_out_phrase_re Regex.compile!(
                       "^fly\\s+out(?:\\s+(?:and\\s+)?(?:check|to|open))?\\s+[^,;.!?]{1,40}$",
                       "i"
                     )

  @fly_out_re Regex.compile!(
                "^(?:fly\\s+out(?:\\s+(?:and\\s+)?(?:check|to|open))?|leave\\s+space(?:\\s+for)?)\\s*(.*)$",
                "i"
              )

  @fly_in_re Regex.compile!(
               "^(?:please\\s+)?(?:fly\\s+in|come\\s+back(?:\\s+(?:home|inside|in|here))?|return\\s+(?:home|inside|to\\s+miosa))(?:\s+please)?[.!?]?$",
               "i"
             )

  @tab_num_re Regex.compile!(
                "^(?:please\\s+)?(?:(?:switch|go)\\s+to\\s+)?tab\\s+(1|2|3|4|5|6|7|8|9|one|two|three|four|five|six|seven|eight|nine)(?:\\s+please)?[.!?]?$",
                "i"
              )

  @system_settings_re Regex.compile!(
                        "^(?:please\\s+)?(?:(?:open|launch|show|click(?:\\s+on)?)\\s+)?(?:the\\s+)?system\\s+(?:settings|preferences)(?:\\s+please)?[.!?]?$",
                        "i"
                      )

  @open_settings_re Regex.compile!(
                      "^(?:please\\s+)?open\\s+(?:the\\s+)?settings(?:\\s+please)?[.!?]?$",
                      "i"
                    )

  @snap_re Regex.compile!(
             "^(?:please\\s+)?(?:snap|tile|dock)(?:\\s+(?:the\\s+|this\\s+)?(?:window|app|[a-z0-9._-]{1,24}))?\\s+(?:to\\s+(?:the\\s+)?)?(top-left|top-right|bottom-left|bottom-right|top\\s+left|top\\s+right|bottom\\s+left|bottom\\s+right|left|right|full|center|top|bottom)(?:\\s+please)?[.!?]?$",
             "i"
           )

  @resize_big_re Regex.compile!(
                   "^(?:please\\s+)?(?:make\\s+(?:it|this|that|the\\s+card|the\\s+window)\\s+|resize\\s+(?:it\\s+)?(?:to\\s+)?)?(bigger|larger|expand|grow|huge)(?:\\s+please)?[.!?]?$",
                   "i"
                 )

  @resize_small_re Regex.compile!(
                     "^(?:please\\s+)?(?:make\\s+(?:it|this|that|the\\s+card|the\\s+window)\\s+|resize\\s+(?:it\\s+)?(?:to\\s+)?)?(smaller|shrink|compact|tiny)(?:\\s+please)?[.!?]?$",
                     "i"
                   )

  @scroll_re Regex.compile!(
               "^(?:please\\s+)?scroll\\s+(?:(up|down|left|right)(?:\\s+(?:a\\s+bit|a\\s+little|more))?|(?:all\\s+the\\s+way\\s+)?(?:to\\s+)?(?:the\\s+)?(top|bottom))(?:\s+please)?[.!?]?$",
               "i"
             )

  @switch_app_re Regex.compile!(
                   "^(?:please\\s+)?(?:switch\\s+to|focus|bring\\s+up|go\\s+to)\\s+([a-z0-9][a-z0-9 ._-]{0,40})[.!?]?$",
                   "i"
                 )

  @looks_like_url_re ~r/\.(?:com|org|net|io|ai|dev|app|co|gov|edu|gg|tv)\b/i

  @close_re Regex.compile!(
              "^(?:please\\s+)?(?:close|dismiss|hide|shut|quit)\\s+(?:the\\s+)?([a-z0-9][a-z0-9 ._-]{0,40})[.!?]?$",
              "i"
            )

  @open_re Regex.compile!(
             "^(?:please\\s+)?(?<verb>open|launch|create|show(?!\\s+me\\b))\\s+(?:(?<article>a|an|the|new)\\s+)?(?<phrase>[a-z0-9][a-z0-9 ._-]{0,40})[.!?]?$",
             "i"
           )

  # ── Public API ───────────────────────────────────────────────────────────

  @doc "Default confidence threshold below which a rule result is not accepted."
  def confidence_threshold, do: @default_confidence_threshold

  @doc "Repeat-memory window in milliseconds (15 s, from Sky)."
  def repeat_window_ms, do: @repeat_window_ms

  @doc """
  Route one utterance through Tier-0.

  Options:
    * `:memory` — previous repeat-memory map (see `remember/3`)
    * `:now` — monotonic/wall ms (default `System.monotonic_time(:millisecond)`)
    * `:started` — start timestamp for latency (optional)
    * `:platform` — `"darwin" | "linux" | "win32"` (default derived from `:os.type/0`)
    * `:confidence_threshold` — default `0.7`

  Returns `{decision, updated_memory}`. `decision.action == "escalate"` means the
  caller must fall through to the LLM path.
  """
  @spec route(map(), keyword()) :: {decision(), map() | nil}
  def route(input, opts \\ []) when is_map(input) do
    now = Keyword.get(opts, :now, System.monotonic_time(:millisecond))
    started = Keyword.get(opts, :started, now)
    threshold = Keyword.get(opts, :confidence_threshold, @default_confidence_threshold)
    platform = Keyword.get(opts, :platform) || default_platform()
    memory = Keyword.get(opts, :memory)

    case match_repeat(input, memory, now, started) do
      {:match, decision, updated} ->
        {decision, updated}

      {:expired, nil, true} ->
        route_rules(input, platform, threshold, started, now, nil)

      {:no_match, _mem, _expired} ->
        route_rules(input, platform, threshold, started, now, memory)
    end
  end

  defp route_rules(input, platform, threshold, started, now, memory) do
    rule = route_deterministic_rule(input, platform)
    latency_ms = max(0, round(now - started))

    decision =
      cond do
        rule.action == "escalate" and rule.confidence >= 0.95 ->
          %{
            action: "escalate",
            confidence: rule.confidence,
            latency_ms: latency_ms,
            provider: "local",
            model: "deterministic-rules",
            engine_used: "deterministic-rules",
            reason: "tier0-escalate"
          }

        rule.action == "escalate" ->
          %{action: "escalate", confidence: rule.confidence, reason: "tier0-escalate"}

        rule.confidence < threshold ->
          %{action: "escalate", confidence: rule.confidence, reason: "tier0-below-threshold"}

        true ->
          Map.merge(rule, %{
            latency_ms: latency_ms,
            provider: "local",
            model: "deterministic-rules",
            engine_used: "deterministic-rules",
            reason: "tier0-deterministic"
          })
      end

    next_memory =
      if rememberable?(decision), do: remember(decision, input, now), else: memory

    {decision, next_memory}
  end

  @doc """
  Deterministic regex rules only (no repeat memory). Pure; exposed for tests.
  """
  @spec route_deterministic_rule(map(), String.t()) :: decision()
  def route_deterministic_rule(input, platform \\ nil) do
    platform = platform || default_platform()
    raw_input = clean_text(to_string(Map.get(input, :utterance, "")), 320)
    raw = strip_leading_fillers(raw_input)
    low = String.downcase(raw)

    if low == "" do
      %{action: "escalate", confidence: 0.5}
    else
      do_route(raw, low, input, platform)
    end
  end

  @doc "Clean/normalize text the way Sky's `cleanText` does."
  @spec clean_text(String.t(), non_neg_integer()) :: String.t()
  def clean_text(raw, max) when is_binary(raw) do
    # Bound and UTF-8-scrub the input before any regex runs: an utterance is
    # short, but the same function is called on the latest user message, which
    # can be a huge oversized turn or a context-collapse notice. Running PCRE
    # over megabytes is slow and raises on invalid UTF-8 with the /u flag.
    bound = max(max * 8, 4_096)
    bounded = OptimalSystemAgent.Utils.Text.utf8_head(raw, min(byte_size(raw), bound))

    bounded
    |> String.replace(~r/[\x00-\x1f\x7f-\x9f]/u, " ")
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
    |> String.slice(0, max)
  end

  @doc "Strip trailing sentence punctuation."
  @spec strip_trailing_punct(String.t()) :: String.t()
  def strip_trailing_punct(value) when is_binary(value) do
    value |> String.replace(~r/[.!?,;:]+$/, "") |> String.trim()
  end

  @doc "Strip leading fillers (`um, hey, okay, please, sky, optimal`)."
  @spec strip_leading_fillers(String.t()) :: String.t()
  def strip_leading_fillers(raw_input) when is_binary(raw_input) do
    stripped = Regex.replace(@leading_filler_re, raw_input, "", global: false) |> String.trim()
    if stripped == "", do: raw_input, else: stripped
  end

  @doc "True when `active_app` is a known desktop web browser."
  @spec browser_app?(String.t() | nil) :: boolean()
  def browser_app?(active_app) when is_binary(active_app) do
    trimmed = String.trim(active_app)
    trimmed != "" and Enum.any?(@browser_app_patterns, &Regex.match?(&1, trimmed))
  end

  def browser_app?(_), do: false

  @doc "Whether a decision is eligible for 15-second repeat memory."
  @spec rememberable?(decision()) :: boolean()
  def rememberable?(%{action: action}) do
    action not in ["escalate", "stop", "fly-out", "fly-in", "minimize_miosa"]
  end

  def rememberable?(_), do: false

  @doc "Build a repeat-memory entry for a decision."
  @spec remember(decision(), map(), integer()) :: map()
  def remember(decision, input, now \\ System.monotonic_time(:millisecond)) do
    %{
      at: now,
      active_app: Map.get(input, :active_app) || Map.get(input, "active_app"),
      decision: decision
    }
  end

  @doc """
  Match a generic repeat ("again", "one more time") or scroll repeat ("keep
  scrolling") against the last action within 15 s on the same app.

  Returns `{:match, decision, updated_memory}`,
  `{:expired, nil, true}` when the window elapsed, or
  `{:no_match, memory, false}`.
  """
  @spec match_repeat(map(), map() | nil, integer(), integer()) ::
          {:match, decision(), map()} | {:expired, nil, true} | {:no_match, map() | nil, false}
  def match_repeat(input, memory, now, started \\ nil) do
    started = started || now
    low = input |> Map.get(:utterance, "") |> to_string() |> clean_text(320) |> String.downcase()

    cond do
      low == "" ->
        {:no_match, memory, false}

      true ->
        is_generic = Regex.match?(@generic_repeat_re, low)
        is_scroll = not is_generic and Regex.match?(@scroll_repeat_re, low)

        cond do
          not is_generic and not is_scroll ->
            {:no_match, memory, false}

          memory == nil ->
            {:no_match, nil, false}

          now - Map.get(memory, :at, 0) > @repeat_window_ms ->
            {:expired, nil, true}

          active_app_mismatch?(input, memory) ->
            {:no_match, memory, false}

          is_scroll and get_in(memory, [:decision, :action]) != "scroll" ->
            {:no_match, memory, false}

          true ->
            updated = Map.put(memory, :at, now)
            decision = memory.decision

            replay = %{
              action: decision.action,
              confidence: 0.95,
              latency_ms: max(0, round(now - started)),
              provider: "local",
              model: "repeat-memory",
              engine_used: "repeat-memory",
              reason: "tier0-repeat"
            }

            replay =
              if Map.has_key?(decision, :target),
                do: Map.put(replay, :target, decision.target),
                else: replay

            replay =
              if Map.has_key?(decision, :args),
                do: Map.put(replay, :args, decision.args),
                else: replay

            {:match, replay, updated}
        end
    end
  end

  @doc "Extract a concrete click target label, or nil for vague/deictic/visual clicks."
  @spec match_deterministic_click_target(String.t()) :: String.t() | nil
  def match_deterministic_click_target(utterance) when is_binary(utterance) do
    raw = clean_text(utterance, 320)

    with [phrase_raw] <- Regex.run(@click_utterance_re, raw, capture: :all_but_first),
         phrase when phrase != "" <- phrase_raw |> strip_trailing_punct() |> String.trim(),
         true <- String.length(phrase) <= 48,
         false <- Regex.match?(@click_leading_non_literal_re, phrase),
         without_the when without_the != "" <-
           Regex.replace(~r/^the\s+/i, phrase, "", global: false) |> String.trim(),
         false <- Regex.match?(@click_spatial_prep_re, without_the) do
      raw_tokens = String.split(without_the, ~r/\s+/, trim: true)
      lower_tokens = Enum.map(raw_tokens, &String.downcase/1)

      cond do
        lower_tokens == [] ->
          nil

        Enum.any?(lower_tokens, &click_rejected_token?/1) ->
          nil

        true ->
          final_tokens = strip_trailing_role(raw_tokens, lower_tokens)

          with true <- is_list(final_tokens) and final_tokens != [] and length(final_tokens) <= 3,
               target = final_tokens |> Enum.join(" ") |> String.trim(),
               true <- String.length(target) >= 2,
               false <- Regex.match?(~r/^\d+$/, target),
               true <- Regex.match?(~r/^[a-z0-9][a-z0-9 ._+&-]{0,39}$/i, target) do
            target
          else
            _ -> nil
          end
      end
    else
      _ -> nil
    end
  end

  def match_deterministic_click_target(_), do: nil

  @doc """
  Extract a visual grounding hint for click utterances (Sky's
  `extractVisualGroundingHint`): `%{target_phrase, kind, prefer_foveated}` where
  `kind` is `"ax_fallback"` for concrete targets and `"deixis_refusal"` for
  vague/visual ones. Returns nil when the utterance is not a click command.
  """
  @spec extract_visual_grounding_hint(String.t(), String.t() | nil) :: map() | nil
  def extract_visual_grounding_hint(utterance, preferred_engine \\ nil)
      when is_binary(utterance) do
    raw = clean_text(utterance, 320)

    case Regex.run(@click_utterance_re, raw, capture: :all_but_first) do
      [phrase_raw] ->
        phrase = phrase_raw |> strip_trailing_punct() |> String.trim()

        if phrase == "" or String.length(phrase) > 64 do
          nil
        else
          deterministic = match_deterministic_click_target(raw)

          base =
            if deterministic do
              %{
                target_phrase: deterministic,
                kind: "ax_fallback",
                prefer_foveated: true
              }
            else
              %{
                target_phrase: phrase,
                kind: "deixis_refusal",
                prefer_foveated: true
              }
            end

          if is_binary(preferred_engine) and String.trim(preferred_engine) != "" do
            Map.put(base, :preferred_engine, String.trim(preferred_engine))
          else
            base
          end
        end

      _ ->
        nil
    end
  end

  @doc "Spoken hotkey parser (\"press command t\" -> \"Cmd+T\"). Exposed for tests."
  @spec match_spoken_hotkey(String.t()) :: String.t() | nil
  def match_spoken_hotkey(low) when is_binary(low) do
    case Regex.run(@spoken_hotkey_utterance_re, low, capture: :all_but_first) do
      [body_raw] ->
        body = body_raw |> strip_trailing_punct() |> String.trim()

        cond do
          body == "" ->
            nil

          Regex.match?(~r/\bbutton$/i, body) ->
            nil

          true ->
            body = Regex.replace(~r/\s+key$/i, body, "", global: false) |> String.trim()

            if body == "" do
              nil
            else
              normalized =
                body
                |> then(&Regex.replace(~r/\+\+$/, &1, " plus", global: false))
                |> normalize_trailing_plus()
                |> then(&Regex.replace(~r/\s*\+\s*/u, &1, " ", global: true))
                |> String.trim()

              tokens = String.split(normalized, ~r/\s+/, trim: true)

              if tokens == [] do
                nil
              else
                {mods, rest} = consume_modifiers(tokens, [])
                key_phrase = Enum.join(rest, " ")

                if key_phrase == "" do
                  nil
                else
                  if mods == [] do
                    Map.get(@spoken_special_key_aliases, key_phrase) ||
                      function_key(key_phrase)
                  else
                    key =
                      Map.get(@spoken_modified_key_aliases, key_phrase) ||
                        single_char_key(key_phrase) ||
                        function_key(key_phrase)

                    if key do
                      ordered =
                        @canonical_modifier_order
                        |> Enum.filter(&(&1 in mods))
                        |> Kernel.++([key])

                      Enum.join(ordered, "+")
                    end
                  end
                end
              end
            end
        end

      _ ->
        nil
    end
  end

  # ── Rule implementation ─────────────────────────────────────────────────

  defp do_route(raw, low, input, platform) do
    cond do
      Regex.match?(@minimize_miosa_re, low) ->
        %{action: "minimize_miosa", confidence: 0.98}

      true ->
        case Regex.run(@close_app_re, low, capture: :all_but_first) do
          [candidate | _] ->
            resolved = Map.get(@close_app_aliases, String.downcase(String.trim(candidate)))

            if resolved do
              %{
                action: "close_app",
                target: resolved,
                args: %{app: resolved},
                confidence: 0.97
              }
            else
              route_after_close_app(raw, low, input, platform)
            end

          _ ->
            route_after_close_app(raw, low, input, platform)
        end
    end
  end

  defp route_after_close_app(raw, low, input, platform) do
    media = Enum.find(@media_volume_rules, fn {re, _keys, _conf} -> Regex.match?(re, low) end)

    cond do
      media != nil ->
        {_re, keys, conf} = media
        %{action: "hotkey", args: %{keys: keys}, confidence: conf}

      Regex.match?(@urgent_stop_re, low) ->
        %{action: "stop", confidence: 0.98}

      true ->
        is_fly_out_phrase = Regex.match?(@fly_out_phrase_re, low)

        if explicit_escalation?(low, is_fly_out_phrase) do
          %{action: "escalate", confidence: 0.98}
        else
          is_mac = platform == "darwin"
          mod = if is_mac, do: "Meta", else: "Control"
          hotkey_mod = if is_mac, do: "Cmd", else: "Ctrl"
          in_browser = browser_app?(Map.get(input, :active_app) || Map.get(input, "active_app"))

          route_after_escalation(raw, low, input, platform, is_mac, mod, hotkey_mod, in_browser)
        end
    end
  end

  defp route_after_escalation(raw, low, input, platform, is_mac, mod, hotkey_mod, in_browser) do
    cond do
      match = Regex.run(@fly_out_re, raw, capture: :all_but_first) ->
        target = (List.first(match) || "") |> strip_trailing_punct()

        base = %{action: "fly-out", confidence: 0.96}
        if target != "", do: Map.put(base, :target, target), else: base

      Regex.match?(@fly_in_re, low) ->
        %{action: "fly-in", confidence: 0.96}

      true ->
        route_browser_string_hotkeys(
          raw,
          low,
          input,
          platform,
          is_mac,
          mod,
          hotkey_mod,
          in_browser
        )
    end
  end

  defp route_browser_string_hotkeys(
         raw,
         low,
         input,
         platform,
         is_mac,
         mod,
         hotkey_mod,
         in_browser
       ) do
    browser_string =
      Enum.find(@browser_string_hotkey_rules, fn {re, _kind} -> Regex.match?(re, low) end)

    tab_num = Regex.run(@tab_num_re, low, capture: :all_but_first)

    cond do
      browser_string != nil ->
        {_re, kind} = browser_string

        if in_browser do
          %{
            action: "hotkey",
            args: %{keys: browser_string_keys(kind, is_mac, hotkey_mod)},
            confidence: 0.97
          }
        else
          %{action: "escalate", confidence: 0.5}
        end

      tab_num != nil ->
        if in_browser do
          token = String.downcase(List.first(tab_num))
          digit = Map.get(@word_to_tab_digit, token, token)

          %{
            action: "hotkey",
            args: %{keys: "#{hotkey_mod_join(hotkey_mod, digit)}"},
            confidence: 0.97
          }
        else
          %{action: "escalate", confidence: 0.5}
        end

      true ->
        route_settings(raw, low, input, platform, is_mac, mod, hotkey_mod, in_browser)
    end
  end

  defp hotkey_mod_join(hotkey_mod, digit), do: hotkey_mod <> "+" <> digit

  defp browser_string_keys(:history, true, _hotkey_mod), do: "Cmd+Y"
  defp browser_string_keys(:history, false, _hotkey_mod), do: "Ctrl+H"
  defp browser_string_keys(:bookmarks, _is_mac, hotkey_mod), do: hotkey_mod <> "+Shift+B"
  defp browser_string_keys(:downloads, _is_mac, hotkey_mod), do: hotkey_mod <> "+J"
  defp browser_string_keys(:find, _is_mac, hotkey_mod), do: hotkey_mod <> "+F"
  defp browser_string_keys(:next_tab, _is_mac, _hotkey_mod), do: "Ctrl+Tab"
  defp browser_string_keys(:prev_tab, _is_mac, _hotkey_mod), do: "Ctrl+Shift+Tab"
  defp browser_string_keys(:reopen_tab, _is_mac, hotkey_mod), do: hotkey_mod <> "+Shift+T"

  defp browser_nav_keys(:back, "darwin", _mod), do: ["Meta", "["]
  defp browser_nav_keys(:back, _platform, _mod), do: ["Alt", "ArrowLeft"]
  defp browser_nav_keys(:forward, "darwin", _mod), do: ["Meta", "]"]
  defp browser_nav_keys(:forward, _platform, _mod), do: ["Alt", "ArrowRight"]
  defp browser_nav_keys(:refresh, _platform, mod), do: [mod, "r"]
  defp browser_nav_keys(:new_tab, _platform, mod), do: [mod, "t"]
  defp browser_nav_keys(:close_tab, _platform, mod), do: [mod, "w"]

  defp universal_keys({:mod, key}, _platform, mod), do: [mod, key]
  defp universal_keys({:literal, keys}, _platform, _mod), do: keys
  defp universal_keys(:redo, "darwin", _mod), do: ["Meta", "Shift", "z"]
  defp universal_keys(:redo, _platform, _mod), do: ["Control", "y"]

  defp route_settings(raw, low, input, platform, is_mac, mod, hotkey_mod, in_browser) do
    cond do
      Regex.match?(@system_settings_re, low) ->
        %{action: "open_app", target: "System Settings", confidence: 0.97}

      Regex.match?(@open_settings_re, low) ->
        open_settings_decision(input)

      true ->
        route_browser_nav(raw, low, input, platform, is_mac, mod, hotkey_mod, in_browser)
    end
  end

  defp open_settings_decision(input) do
    active_app = Map.get(input, :active_app) || Map.get(input, "active_app")
    is_away = Map.get(input, :is_away) || Map.get(input, "is_away")

    in_miosa =
      is_binary(active_app) and String.downcase(active_app) == "miosa" and is_away != true

    settings_card =
      if in_miosa do
        find_card(input, "settings")
      end

    settings_control =
      if in_miosa and settings_card == nil do
        find_control(input, "settings")
      end

    cond do
      settings_card != nil ->
        %{action: "open", target: card_id(settings_card), confidence: 0.95}

      settings_control != nil ->
        %{action: "click", target: control_id(settings_control), confidence: 0.94}

      true ->
        %{action: "open_app", target: "System Settings", confidence: 0.96}
    end
  end

  defp route_browser_nav(raw, low, input, platform, is_mac, mod, hotkey_mod, in_browser) do
    browser_nav =
      Enum.find(@browser_nav_hotkey_rules, fn {re, _kind} -> Regex.match?(re, low) end)

    universal =
      Enum.find(@universal_hotkey_rules, fn {re, _spec, _conf} -> Regex.match?(re, low) end)

    spoken = match_spoken_hotkey(low)

    cond do
      browser_nav != nil ->
        {_re, kind} = browser_nav

        if in_browser do
          %{
            action: "hotkey",
            args: %{keys: browser_nav_keys(kind, platform, mod)},
            confidence: 0.96
          }
        else
          %{action: "escalate", confidence: 0.5}
        end

      universal != nil ->
        {_re, spec, conf} = universal
        %{action: "hotkey", args: %{keys: universal_keys(spec, platform, mod)}, confidence: conf}

      spoken != nil ->
        %{action: "hotkey", args: %{keys: spoken}, confidence: 0.97}

      true ->
        route_snap_resize_scroll(raw, low, input, platform, is_mac, mod, hotkey_mod, in_browser)
    end
  end

  defp route_snap_resize_scroll(raw, low, input, platform, is_mac, mod, hotkey_mod, in_browser) do
    snap = Regex.run(@snap_re, low, capture: :all_but_first)

    cond do
      snap != nil ->
        preset = List.first(snap) |> String.replace(~r/\s+/u, "-")
        %{action: "snap", args: %{preset: preset}, confidence: 0.97}

      Regex.match?(@resize_big_re, low) ->
        resize_decision(input, "large")

      Regex.match?(@resize_small_re, low) ->
        resize_decision(input, "compact")

      true ->
        scroll = Regex.run(@scroll_re, low, capture: :all_but_first)

        if scroll != nil do
          direction =
            scroll |> Enum.reject(&(&1 in [nil, ""])) |> List.first() |> String.downcase()

          %{action: "scroll", args: %{direction: direction}, confidence: 0.96}
        else
          route_url_switch_close_open(
            raw,
            low,
            input,
            platform,
            is_mac,
            mod,
            hotkey_mod,
            in_browser
          )
        end
    end
  end

  defp resize_decision(input, preset) do
    base = %{action: "resize", args: %{preset: preset}, confidence: 0.95}
    card_id = Map.get(input, :active_card_id) || Map.get(input, "active_card_id")
    if is_binary(card_id) and card_id != "", do: Map.put(base, :target, card_id), else: base
  end

  defp route_url_switch_close_open(
         raw,
         _low,
         input,
         _platform,
         _is_mac,
         _mod,
         _hotkey_mod,
         _in_browser
       ) do
    url_target = extract_open_url_target(raw)
    switch = Regex.run(@switch_app_re, raw, capture: :all_but_first)

    cond do
      url_target != nil ->
        %{
          action: "open_url",
          target: url_target,
          args: %{url: url_target},
          confidence: 0.97
        }

      switch != nil ->
        target = switch |> List.first() |> strip_trailing_punct()
        target_words = target |> String.downcase() |> String.split(~r/\s+/, trim: true)
        looks_like_url = Regex.match?(@looks_like_url_re, target)

        if not looks_like_url and length(target_words) >= 1 and length(target_words) <= 4 and
             not MapSet.member?(@non_app_open_targets, List.first(target_words)) do
          %{action: "open_app", target: target, confidence: 0.96}
        else
          route_close_open(raw, input)
        end

      true ->
        route_close_open(raw, input)
    end
  end

  defp route_close_open(raw, input) do
    close = Regex.run(@close_re, raw, capture: :all_but_first)
    open = Regex.named_captures(@open_re, raw)

    cond do
      close != nil ->
        phrase = close |> List.first() |> strip_trailing_punct()
        matched_card = find_card(input, phrase)
        target = if matched_card, do: card_id(matched_card), else: phrase
        %{action: "close", target: target, confidence: 0.95}

      open != nil ->
        open_decision(open, input)

      true ->
        route_click(raw, input)
    end
  end

  defp open_decision(%{"verb" => verb, "article" => article, "phrase" => phrase_raw}, input) do
    verb = String.downcase(verb)
    article = if article in [nil, ""], do: nil, else: String.downcase(article)
    phrase = strip_trailing_punct(phrase_raw)
    matched_card = find_card(input, phrase)
    phrase_words = phrase |> String.downcase() |> String.split(~r/\s+/, trim: true)

    cond do
      matched_card != nil ->
        %{action: "open", target: card_id(matched_card), confidence: 0.95}

      (verb == "open" or verb == "launch") and article == nil and length(phrase_words) >= 1 and
        length(phrase_words) <= 4 and
          not MapSet.member?(@non_app_open_targets, List.first(phrase_words)) ->
        clean_app = Regex.replace(~r/\.app$/i, phrase, "", global: false) |> String.trim()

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
  end

  defp route_click(raw, input) do
    if Regex.match?(@click_utterance_re, raw) do
      case match_deterministic_click_target(raw) do
        nil ->
          %{action: "escalate", confidence: 0.98}

        target ->
          active_app = Map.get(input, :active_app) || Map.get(input, "active_app")
          is_away = Map.get(input, :is_away) || Map.get(input, "is_away")

          in_miosa =
            is_binary(active_app) and String.downcase(active_app) == "miosa" and is_away != true

          matched_control = if in_miosa, do: find_control(input, target), else: nil

          if matched_control do
            %{action: "click", target: control_id(matched_control), confidence: 0.94}
          else
            %{action: "click_target", target: target, args: %{target: target}, confidence: 0.92}
          end
      end
    else
      %{action: "escalate", confidence: 0.5}
    end
  end

  # ── Escalation / helpers ────────────────────────────────────────────────

  defp explicit_escalation?(low, is_fly_out_phrase) do
    words = String.split(low, ~r/\s+/u, trim: true)

    Regex.match?(
      ~r/\b(?:show\s+me|point\s+(?:at|to|out)|draw|circle|underline|highlight|annotate|sketch)\b/i,
      low
    ) or
      Regex.match?(
        ~r/\b(refactor|implement|debug|write|explain|summarize|analyze|analyse|compare|translate|draft|compose|fix\s+(?:the\s+)?bug|middleware|function|class|test|review|deploy|architecture|pull\s+request|commit|error|exception|stack\s+trace)\b/i,
        low
      ) or
      Regex.match?(
        ~r/^(?:what|why|how|when|where|who|which|can\s+you|could\s+you|would\s+you|is\s+there|are\s+there|do\s+you|does|should|tell\s+me)\b/i,
        low
      ) or
      String.ends_with?(low, "?") or
      Regex.match?(~r/[,;]/, low) or
      Regex.match?(
        ~r/\b(?:and\s+then|then|after\s+that|after|before|while|once|until|because|so\s+that|if|unless|only\s+if)\b/i,
        low
      ) or
      (not is_fly_out_phrase and Regex.match?(~r/\band\b/i, low)) or
      length(words) > 8
  end

  defp extract_open_url_target(raw) do
    with [candidate_raw] <- Regex.run(@open_url_utterance_re, raw, capture: :all_but_first),
         candidate when candidate != "" <- candidate_raw |> strip_trailing_punct(),
         normalized <- normalize_url_candidate(candidate),
         true <- is_binary(normalized),
         %URI{scheme: scheme, host: host}
         when scheme in ["http", "https"] and is_binary(host) and host != "" <-
           URI.parse(normalized) do
      normalized
    else
      _ -> nil
    end
  end

  defp normalize_url_candidate(candidate) do
    cond do
      Regex.match?(@explicit_http_url_re, candidate) ->
        Regex.replace(~r/^https?:\/\/[^\/?#]+/i, candidate, &String.downcase/1, global: false)

      Regex.match?(@localhost_url_re, candidate) ->
        "http://" <> candidate

      true ->
        case Regex.run(@bare_domain_url_re, candidate, capture: :all_but_first) do
          [host_raw | _] ->
            host = String.downcase(host_raw)

            rest =
              binary_part(
                candidate,
                byte_size(host_raw),
                byte_size(candidate) - byte_size(host_raw)
              )

            if Regex.match?(~r/^[^.]+\.app$/, host) and rest == "" and
                 not MapSet.member?(@web_first_app_domains, host) do
              nil
            else
              "https://" <> host <> rest
            end

          _ ->
            nil
        end
    end
  end

  defp click_rejected_token?(tok) do
    MapSet.member?(@click_deictic_words, tok) or
      MapSet.member?(@click_visual_descriptors, tok) or
      MapSet.member?(@click_spatial_ordinal_words, tok) or
      MapSet.member?(@click_visual_glyph_nouns, tok)
  end

  defp strip_trailing_role(raw_tokens, lower_tokens) do
    last = List.last(lower_tokens)

    if MapSet.member?(@click_trailing_role_words, last) do
      if length(raw_tokens) == 1 do
        nil
      else
        final = Enum.drop(raw_tokens, -1)
        remaining_last = final |> List.last() |> String.downcase()

        if remaining_last == "" or MapSet.member?(@click_trailing_role_words, remaining_last) do
          nil
        else
          final
        end
      end
    else
      raw_tokens
    end
  end

  defp normalize_trailing_plus(str) do
    if Regex.match?(~r/(?:^|[\s+])\+$/, str) do
      Regex.replace(~r/\+$/, str, " plus", global: false)
    else
      str
    end
  end

  defp consume_modifiers([tok | rest], acc) do
    case Map.get(@spoken_modifier_aliases, tok) do
      nil -> {Enum.reverse(acc), [tok | rest]}
      mod -> consume_modifiers(rest, [mod | acc])
    end
  end

  defp consume_modifiers([], acc), do: {Enum.reverse(acc), []}

  defp single_char_key(kp) do
    if Regex.match?(~r/^[a-z0-9]$/, kp), do: String.upcase(kp), else: nil
  end

  defp function_key(kp) do
    if Regex.match?(~r/^f(?:[1-9]|1[0-2])$/, kp), do: String.upcase(kp), else: nil
  end

  defp active_app_mismatch?(input, memory) do
    input_app = Map.get(input, :active_app) || Map.get(input, "active_app")
    memory_app = Map.get(memory, :active_app)

    is_binary(input_app) and input_app != "" and is_binary(memory_app) and memory_app != "" and
      String.downcase(String.trim(input_app)) != String.downcase(String.trim(memory_app))
  end

  defp find_card(input, phrase) do
    cards = Map.get(input, :cards) || Map.get(input, "cards") || []
    down = String.downcase(phrase)

    Enum.find(cards, fn c ->
      String.downcase(to_string(card_field(c, :id))) == down or
        String.downcase(to_string(card_field(c, :title))) == down
    end)
  end

  defp find_control(input, phrase) do
    controls = Map.get(input, :controls) || Map.get(input, "controls") || []
    down = String.downcase(phrase)

    Enum.find(controls, fn c ->
      if is_binary(c) do
        String.downcase(c) == down
      else
        String.downcase(to_string(control_field(c, :id))) == down or
          String.downcase(to_string(control_field(c, :label))) == down
      end
    end)
  end

  defp card_field(card, key) when is_map(card),
    do: Map.get(card, key) || Map.get(card, Atom.to_string(key)) || ""

  defp card_field(_, _), do: ""

  defp card_id(card) when is_map(card), do: card_field(card, :id)

  defp control_field(control, key) when is_map(control),
    do: Map.get(control, key) || Map.get(control, Atom.to_string(key)) || ""

  defp control_field(_, _), do: ""

  defp control_id(control) when is_binary(control), do: control
  defp control_id(control) when is_map(control), do: control_field(control, :id)

  defp default_platform do
    case :os.type() do
      {:unix, :darwin} -> "darwin"
      {:win32, _} -> "win32"
      _ -> "linux"
    end
  end
end
