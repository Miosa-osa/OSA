defmodule OptimalSystemAgent.Harness.Bench.ReflexRouter.ClickTargets do
  @moduledoc """
  Deterministic click-target extraction with strict DeixisBench refusal,
  ported from Optimal Sky's `sky/reflex/clickTargets.ts`.
  """

  alias OptimalSystemAgent.Harness.Bench.ReflexRouter

  @click_utterance_re Regex.compile!(
                         "^(?:please\\s+)?(?:click|press|tap|hit|select)\\s+(?:on\\s+)?(.+?)(?:\\s+please)?[.!?]?$",
                         "iu"
                       )

  @click_leading_non_literal_re Regex.compile!(
                                  "^(?:this|that|these|those|my|your|his|her|its|our|their|some|any|a|an|another|other)\\b",
                                  "iu"
                                )

  @click_spatial_prep_re Regex.compile!(
                            "\\b(?:next\\s+to|on\\s+the|in\\s+the|at\\s+the|to\\s+the|of\\s+the|by\\s+the|near|beside|above|below|under|underneath|behind|between|around|over\\s+here|over\\s+there)\\b",
                            "iu"
                          )

  @deictic_words MapSet.new(~w(
    it this that them those these here there one ones something anything
    everything nothing thing things stuff cursor pointer spot place area region part
  ))

  @visual_descriptors MapSet.new(~w(
    red blue green yellow orange purple violet pink magenta black white gray
    grey dark light bright teal cyan gold silver brown maroon navy indigo beige
    colored coloured big small tiny little large huge round circular square
    rectangular triangular pill shaded highlighted glowing blinking spinning
    dotted striped outlined filled solid transparent translucent blurred
  ))

  @spatial_ordinal_words MapSet.new(~w(
    top bottom left right upper lower middle center centre corner top-left
    top-right bottom-left bottom-right side edge far nearest closest first
    second third fourth fifth sixth seventh eighth ninth tenth last 1st 2nd 3rd
    4th 5th other another same different two three four five
  ))

  @visual_glyph_nouns MapSet.new(~w(
    icon icons avatar photo picture image img thumbnail logo badge symbol glyph
    dot dots circle arrow arrows chevron caret gear cog hamburger bell heart
    star trash bin pencil checkmark tick cross x plus minus bar slider checkbox
    radio input textbox field box row column cell card tile panel window modal
    dialog popup dropdown banner header footer sidebar toolbar
  ))

  @trailing_role_words MapSet.new(~w(
    button btn tab link item option element control toggle switch menu
  ))

  defp run_regex(regex, str), do: Regex.run(regex, str, capture: :all)

  @doc "True when the utterance starts with a click verb."
  def click_utterance?(utterance) when is_binary(utterance) do
    Regex.match?(@click_utterance_re, ReflexRouter.clean_text(utterance, 320))
  end

  def click_utterance?(_), do: false

  @doc """
  Extracts a concrete UI target label from a deterministic click command, or
  `nil` for deictic, visual, spatial, ordinal or unnamed generic targets.
  """
  def match_target(utterance) when is_binary(utterance) do
    raw = ReflexRouter.clean_text(utterance, 320)

    case run_regex(@click_utterance_re, raw) do
      [_, phrase] ->
        phrase = phrase |> ReflexRouter.strip_trailing_punct() |> String.trim()
        validate_phrase(phrase)

      _ ->
        nil
    end
  end

  def match_target(_), do: nil

  defp validate_phrase(phrase) do
    cond do
      phrase == "" or String.length(phrase) > 48 ->
        nil

      Regex.match?(@click_leading_non_literal_re, phrase) ->
        nil

      true ->
        without_the = phrase |> String.replace(~r/^the\s+/iu, "") |> String.trim()
        validate_tokens(without_the)
    end
  end

  defp validate_tokens(without_the) do
    cond do
      without_the == "" ->
        nil

      Regex.match?(@click_spatial_prep_re, without_the) ->
        nil

      true ->
        raw_tokens = String.split(without_the, ~r/\s+/, trim: true)
        lower_tokens = Enum.map(raw_tokens, &String.downcase/1)

        if Enum.any?(lower_tokens, fn tok ->
             MapSet.member?(@deictic_words, tok) or MapSet.member?(@visual_descriptors, tok) or
               MapSet.member?(@spatial_ordinal_words, tok) or
               MapSet.member?(@visual_glyph_nouns, tok)
           end) do
          nil
        else
          trim_role(raw_tokens, lower_tokens)
        end
    end
  end

  defp trim_role(raw_tokens, lower_tokens) do
    last_lower = List.last(lower_tokens)

    cond do
      MapSet.member?(@trailing_role_words, last_lower) and length(raw_tokens) == 1 ->
        nil

      MapSet.member?(@trailing_role_words, last_lower) ->
        final_tokens = Enum.drop(raw_tokens, -1)
        remaining_last = final_tokens |> List.last() |> to_string() |> String.downcase()

        if remaining_last == "" or MapSet.member?(@trailing_role_words, remaining_last) do
          nil
        else
          finalize_target(final_tokens)
        end

      true ->
        finalize_target(raw_tokens)
    end
  end

  defp finalize_target(tokens) do
    target = tokens |> Enum.join(" ") |> String.trim()

    cond do
      tokens == [] or length(tokens) > 3 -> nil
      String.length(target) < 2 -> nil
      Regex.match?(~r/^\d+$/u, target) -> nil
      not Regex.match?(~r/^[a-z0-9][a-z0-9 ._+&-]{0,39}$/iu, target) -> nil
      true -> target
    end
  end
end
