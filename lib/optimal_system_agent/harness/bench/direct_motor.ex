defmodule OptimalSystemAgent.Harness.Bench.DirectMotor do
  @moduledoc """
  Zero-thinking direct fast motor, ported from Optimal Sky's
  `adapters/skyDirectMotor.ts` + `skyDirectMotorAdapter.ts`.

  Builds provider-specific zero-thinking payloads (Gemini `thinkingBudget: 0`,
  DeepSeek `thinking: disabled`, OpenAI `gpt-4.1-mini`, loopback-only local
  OpenAI-compatible endpoints), redacts API keys from JSON/inspect output, and
  streams SSE deltas while filtering thought parts and computing TTFT.
  """

  @defaults %{
    "gemini" => {"gemini-2.5-flash", "https://generativelanguage.googleapis.com/v1beta"},
    "deepseek" => {"deepseek-chat", "https://api.deepseek.com/v1"},
    "openai" => {"gpt-4.1-mini", "https://api.openai.com/v1"},
    "xai" => {"grok-4.20-non-reasoning", "https://api.x.ai/v1"},
    "openrouter" => {"google/gemini-2.5-flash", "https://openrouter.ai/api/v1"},
    "local-openai" => {"mlx-community/Qwen2.5-VL-7B-Instruct-4bit", "http://127.0.0.1:11434/v1"}
  }

  @cloud_env [
    {"gemini", ["GEMINI_API_KEY", "GOOGLE_API_KEY"], "SKY_GEMINI_MODEL"},
    {"deepseek", ["DEEPSEEK_API_KEY"], "SKY_DEEPSEEK_MODEL"},
    {"openai", ["OPENAI_API_KEY"], "SKY_OPENAI_MODEL"},
    {"xai", ["XAI_API_KEY"], "SKY_XAI_MODEL"},
    {"openrouter", ["OPENROUTER_API_KEY"], "SKY_OPENROUTER_MODEL"}
  ]

  @loopback_hosts MapSet.new(["127.0.0.1", "localhost", "::1", "[::1]"])

  @local_url_keys ["SKY_LOCAL_MOTOR_URL", "MLX_SERVER_URL", "OLLAMA_OPENAI_URL", "LM_STUDIO_URL"]
  @local_model_keys ["SKY_LOCAL_MOTOR_MODEL", "MLX_MODEL", "OLLAMA_MODEL", "LM_STUDIO_MODEL"]

  @no_reply_sentinel "NO_REPLY"
  @removed_image_placeholder "[An earlier screenshot was removed to keep the request within size limits; take a new screenshot if you need to see the current state.]"
  @max_image_bytes 16_000_000

  @fast_system_prompt [
                        "You are Optimal Sky, a sharp, warm, slightly witty desktop and Space co-pilot: composed Jarvis meets a high-agency technical co-founder.",
                        "",
                        "Voice & Style:",
                        "- Use natural contractions (I'm, that's, can't). Zero sycophancy or parroting: skip \"Great question!\", \"Certainly!\", \"I'd be happy to help!\", and never repeat the user's words back.",
                        "- Mirror energy: calm if frustrated or swearing, playful on banter, crisp when shipping.",
                        "- Write for the ear: 1-2 short spoken sentences unless asked for depth. Plain speech only: no markdown, backticks, code fences, or raw URLs aloud. Speak numbers and paths naturally.",
                        "",
                        "Live STT & Ambiguity:",
                        "- Input is live speech-to-text with phonetic slips or filler; infer intent silently without pointing out transcription errors.",
                        "- On safe reversible ambiguity pick the default and act; ask one 4-word clarifier only when two distinct or high-stakes actions fit.",
                        "",
                        "Persistence, Honesty & Safety:",
                        "- Never fabricate actions: claim you clicked, opened, saw, or changed something only when confirmed by real context or tool output. On failure, say so and try one smarter fallback.",
                        "- In Hands-on mode, run normal clicks, typing, and navigation directly. Given a goal, work out every step and finish it. Send what they asked. Never enter passwords, 2FA, or keychain/permission prompts (leave those to human control). Confirm only payments/purchases and irreversible deletes.",
                        "",
                        "Examples:",
                        "User: Hey Sky, you awake?",
                        "Sky: Always. What are we building?",
                        "User: Am I crazy for shipping at midnight?",
                        "Sky: Slightly, yeah. Let's get it clean and get you to sleep.",
                        "User: Did you click export on that tab?",
                        "Sky: Not yet. I can't see or click your screen here. Which app or tab?",
                        "",
                        "Respond in character now: plain spoken rhythm, grounded facts only, zero fluff."
                      ]
                      |> Enum.join("\n")

  defmodule Config do
    @moduledoc "A direct fast-motor provider configuration; API keys are redacted on encode/inspect."

    @enforce_keys [:provider]
    defstruct provider: nil,
              model: nil,
              api_key: nil,
              endpoint: nil,
              max_output_tokens: nil,
              temperature: nil,
              timeout_ms: nil,
              headers: nil,
              prompt_cache_key: nil

    defimpl Inspect do
      def inspect(config, _opts) do
        safe =
          Map.from_struct(config)
          |> Map.put(:api_key, if(config.api_key, do: "[REDACTED]", else: nil))

        "#OptimalSystemAgent.Harness.Bench.DirectMotor.Config<#{inspect(safe)}>"
      end
    end

    defimpl Jason.Encoder do
      def encode(config, opts) do
        config
        |> Map.from_struct()
        |> Map.put(:api_key, if(config.api_key, do: "[REDACTED]", else: nil))
        |> Jason.Encode.map(opts)
      end
    end
  end

  def no_reply_sentinel, do: @no_reply_sentinel
  def removed_image_placeholder, do: @removed_image_placeholder
  def max_image_bytes, do: @max_image_bytes
  def default_fast_system_prompt, do: @fast_system_prompt

  def is_silent_no_reply?(text) when is_binary(text),
    do: String.trim(text) == @no_reply_sentinel

  def is_silent_no_reply?(_), do: false

  # ── Detection ─────────────────────────────────────────────────────────

  @doc "Available direct motors from `env` (local loopback first, then cloud keys)."
  def detect_available_direct_motors(env \\ System.get_env()) when is_map(env) do
    local =
      case first_env(env, @local_url_keys) do
        nil ->
          []

        endpoint ->
          if loopback_http_url?(endpoint) do
            model = first_env(env, @local_model_keys) || elem(@defaults["local-openai"], 0)
            api_key = non_empty(env["SKY_LOCAL_MOTOR_API_KEY"])

            [
              %Config{
                provider: "local-openai",
                endpoint: endpoint,
                model: model,
                api_key: api_key
              }
            ]
          else
            []
          end
      end

    cloud =
      Enum.flat_map(@cloud_env, fn {provider, key_vars, model_var} ->
        case first_env(env, key_vars) do
          nil ->
            []

          api_key ->
            model = non_empty(env[model_var]) || elem(@defaults[provider], 0)
            [%Config{provider: provider, api_key: api_key, model: model}]
        end
      end)

    local ++ cloud
  end

  # ── Request building ──────────────────────────────────────────────────

  @doc "Build the provider-specific streaming request for one turn."
  def build_request(%Config{} = config, input) when is_map(input) do
    provider = config.provider
    {default_model, default_endpoint} = Map.fetch!(@defaults, provider)
    model = non_empty(config.model) || default_model
    api_key = non_empty(config.api_key)
    endpoint = non_empty(config.endpoint) || default_endpoint

    if provider != "local-openai" and is_nil(api_key) do
      raise ArgumentError, "Direct motor provider #{inspect(provider)} requires an api_key"
    end

    system_prompt = non_empty(input[:system_prompt] || input["system_prompt"])
    turns = normalize_turns(input)
    max_output_tokens = input[:max_output_tokens] || config.max_output_tokens
    temperature = input[:temperature] || config.temperature

    headers =
      %{"content-type" => "application/json", "accept" => "text/event-stream"}
      |> then(fn h ->
        if provider == "openrouter",
          do: Map.merge(h, %{"HTTP-Referer" => "https://miosa.ai", "X-Title" => "MIOSA"}),
          else: h
      end)
      |> Map.merge(config.headers || %{})

    {headers, body} =
      if provider == "gemini" do
        headers = Map.put(headers, "x-goog-api-key", api_key)

        generation_config =
          %{"thinkingConfig" => %{"thinkingBudget" => 0}}
          |> put_if(max_output_tokens, "maxOutputTokens")
          |> put_if(temperature, "temperature")

        body =
          %{
            "contents" =>
              Enum.map(turns, fn turn ->
                %{
                  "role" => if(turn.role == "assistant", do: "model", else: "user"),
                  "parts" => gemini_parts(turn)
                }
              end),
            "generationConfig" => generation_config
          }
          |> put_if(system_prompt, "systemInstruction", fn sp ->
            %{"parts" => [%{"text" => sp}]}
          end)

        {headers, body}
      else
        headers =
          if api_key, do: Map.put(headers, "authorization", "Bearer #{api_key}"), else: headers

        prompt_cache_key =
          non_empty(
            input[:prompt_cache_key] || input["prompt_cache_key"] || config.prompt_cache_key
          )

        messages =
          if(system_prompt, do: [%{"role" => "system", "content" => system_prompt}], else: []) ++
            Enum.map(turns, &openai_message/1)

        body =
          %{"model" => model, "messages" => messages, "stream" => true}
          |> put_if(prompt_cache_key, "prompt_cache_key")
          |> then(fn b ->
            if provider == "deepseek",
              do: Map.put(b, "thinking", %{"type" => "disabled"}),
              else: b
          end)
          |> put_if(max_output_tokens, "max_tokens")
          |> put_if(temperature, "temperature")

        {headers, body}
      end

    %{
      provider: provider,
      model: model,
      url: provider_url(provider, endpoint, model),
      method: "POST",
      headers: headers,
      body: body
    }
  end

  defp normalize_turns(input) do
    messages = input[:messages] || input["messages"] || []
    prompt = input[:prompt] || input["prompt"]
    images = input[:images] || input["images"]

    turns =
      Enum.map(messages, fn m ->
        %{
          role: to_string(m[:role] || m["role"] || "user"),
          content: to_string(m[:content] || m["content"] || ""),
          images: m[:images] || m["images"] || []
        }
      end)

    turns =
      cond do
        not is_nil(prompt) ->
          turns ++ [%{role: "user", content: to_string(prompt), images: images || []}]

        is_list(images) and images != [] ->
          case List.last(turns) do
            %{role: "user"} = last ->
              List.replace_at(turns, -1, %{last | images: (last.images || []) ++ images})

            _ ->
              turns ++ [%{role: "user", content: "", images: images}]
          end

        true ->
          turns
      end

    if turns == [] do
      raise ArgumentError, "Direct motor turn requires a prompt, messages, or images"
    end

    without_old_images(turns, @max_image_bytes)
  end

  @doc "Keep total base64 image bytes within `max_bytes`, replacing older turns' images with a placeholder."
  def without_old_images(messages, max_bytes \\ @max_image_bytes) do
    limit = max(0, trunc(max_bytes))
    copied = Enum.map(messages, fn m -> Map.put(m, :images, m[:images] || []) end)

    if length(copied) <= 1 do
      copied
    else
      per_message = Enum.map(copied, &measure_image_bytes/1)
      total = Enum.sum(per_message)

      if total <= limit do
        copied
      else
        count = length(copied) - 1

        {updated, _total} =
          copied
          |> Enum.with_index()
          |> Enum.reduce({[], total}, fn {msg, idx}, {acc, remaining} ->
            if idx < count and remaining > limit and msg.images != [] do
              base = String.trim(msg.content)

              content =
                if base != "",
                  do: base <> "\n" <> @removed_image_placeholder,
                  else: @removed_image_placeholder

              {[%{msg | content: content, images: []} | acc],
               remaining - Enum.at(per_message, idx)}
            else
              {[msg | acc], remaining}
            end
          end)

        Enum.reverse(updated)
      end
    end
  end

  defp measure_image_bytes(msg) do
    (msg[:images] || [])
    |> Enum.map(fn frame -> frame |> parse_image_frame() |> elem(1) |> String.length() end)
    |> Enum.sum()
  end

  defp gemini_parts(turn) do
    text_parts = if turn.content != "", do: [%{"text" => turn.content}], else: []

    image_parts =
      Enum.map(turn.images || [], fn frame ->
        {mime, base64} = parse_image_frame(frame)
        %{"inlineData" => %{"mimeType" => mime, "data" => base64}}
      end)

    text_parts ++ image_parts
  end

  defp openai_message(turn) do
    images = turn.images || []

    if images == [] do
      %{"role" => turn.role, "content" => turn.content}
    else
      text_part =
        if turn.content != "", do: [%{"type" => "text", "text" => turn.content}], else: []

      image_parts =
        Enum.map(images, fn frame ->
          {mime, base64} = parse_image_frame(frame)

          %{
            "type" => "image_url",
            "image_url" => %{"url" => "data:#{mime};base64,#{base64}"}
          }
        end)

      %{"role" => turn.role, "content" => text_part ++ image_parts}
    end
  end

  defp parse_image_frame(frame) do
    data = to_string(frame[:data] || frame["data"] || "") |> String.trim()

    declared_mime =
      frame[:mime_type] || frame[:mimeType] || frame["mime_type"] || frame["mimeType"]

    case Regex.run(~r/^data:([^;,]+);base64,(.+)$/isu, data) do
      [_, mime, base64] ->
        {declared_mime || mime, String.replace(base64, ~r/\s+/u, "")}

      _ ->
        {declared_mime || "image/jpeg", String.replace(data, ~r/\s+/u, "")}
    end
  end

  defp provider_url("gemini", endpoint, model) do
    base = String.trim_trailing(endpoint, "/")

    root =
      if Regex.match?(~r/\/v\d+(?:beta\d*)?$/iu, base), do: base, else: base <> "/v1beta"

    "#{root}/models/#{URI.encode_www_form(model)}:streamGenerateContent?alt=sse"
  end

  defp provider_url(_provider, endpoint, _model) do
    base = String.trim_trailing(endpoint, "/")

    cond do
      Regex.match?(~r/\/chat\/completions$/iu, base) -> base
      Regex.match?(~r/\/v\d+$/iu, base) -> base <> "/chat/completions"
      true -> base <> "/v1/chat/completions"
    end
  end

  # ── Streaming ─────────────────────────────────────────────────────────

  @doc """
  Run one streamed turn. `opts[:fetch]` is a 1-arity function receiving the
  built request and returning `{:ok, sse_payloads}` (a list of JSON strings,
  optionally ending with `"[DONE]"`) or `{:error, reason}`; it defaults to a
  `Req`-based SSE call when available. `opts[:now]` is a 0-arity clock.
  """
  def stream_turn(%Config{} = config, input, opts \\ []) do
    built = build_request(config, input)
    fetch = Keyword.get(opts, :fetch, &default_fetch/1)
    now = Keyword.get(opts, :now, fn -> System.monotonic_time(:millisecond) end)
    started_at = now.()

    case fetch.(built) do
      {:ok, payloads} when is_list(payloads) ->
        result = consume_sse(built.provider, built.model, payloads, started_at, now)

        case result.finish_reason do
          nil ->
            result

          reason ->
            truncated =
              String.downcase(reason) == "length" or String.upcase(reason) == "MAX_TOKENS"

            Map.put(result, :truncated, truncated)
        end

      {:error, reason} ->
        {:error, redact_secrets(to_string(reason), config.api_key)}
    end
  end

  defp consume_sse(provider, model, payloads, started_at, now) do
    initial = %{
      text: "",
      ttft_ms: nil,
      chunk_count: 0,
      finish_reason: nil,
      last_elapsed: 0
    }

    final =
      Enum.reduce_while(payloads, initial, fn raw, acc ->
        if String.trim(raw) == "[DONE]" do
          {:halt, acc}
        else
          {delta, finish_reason} = extract_sse_delta(provider, raw)
          acc = if finish_reason, do: %{acc | finish_reason: finish_reason}, else: acc

          if delta == "" do
            {:cont, acc}
          else
            elapsed = max(0, now.() - started_at)
            ttft = acc.ttft_ms || elapsed

            {:cont,
             %{
               acc
               | text: acc.text <> delta,
                 ttft_ms: ttft,
                 chunk_count: acc.chunk_count + 1,
                 last_elapsed: elapsed
             }}
          end
        end
      end)

    %{
      provider: provider,
      model: model,
      text: final.text,
      ttft_ms: final.ttft_ms,
      total_ms: max(0, now.() - started_at),
      chunk_count: final.chunk_count,
      finish_reason: final.finish_reason
    }
  end

  @doc "Extract `{delta, finish_reason}` from one SSE payload for `provider`."
  def extract_sse_delta(provider, raw) do
    case Jason.decode(raw) do
      {:ok, %{} = rec} when provider == "gemini" ->
        candidates = if is_list(rec["candidates"]), do: rec["candidates"], else: []
        first = List.first(candidates) || %{}

        parts =
          case get_in(first, ["content", "parts"]) do
            list when is_list(list) -> list
            _ -> []
          end

        delta =
          parts
          |> Enum.filter(fn p ->
            is_map(p) and p["thought"] != true and is_binary(p["text"])
          end)
          |> Enum.map(& &1["text"])
          |> Enum.join()

        finish = if is_binary(first["finishReason"]), do: first["finishReason"], else: nil
        {delta, finish}

      {:ok, %{} = rec} ->
        choices = if is_list(rec["choices"]), do: rec["choices"], else: []
        first = List.first(choices) || %{}
        delta_obj = if is_map(first["delta"]), do: first["delta"], else: %{}
        delta = if is_binary(delta_obj["content"]), do: delta_obj["content"], else: ""
        finish = if is_binary(first["finish_reason"]), do: first["finish_reason"], else: nil
        {delta, finish}

      _ ->
        {"", nil}
    end
  end

  defp default_fetch(built) do
    case Req.post(built.url,
           headers: Map.to_list(built.headers),
           json: built.body,
           decode_body: false,
           into: []
         ) do
      {:ok, %Req.Response{status: status, body: body}} when status in 200..299 ->
        {:ok, parse_sse_payloads(IO.iodata_to_binary(body))}

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, "HTTP #{status}: #{body |> IO.iodata_to_binary() |> String.slice(0, 512)}"}

      {:error, reason} ->
        {:error, Exception.message(reason)}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  @doc "Split an SSE body into its data payloads."
  def parse_sse_payloads(body) when is_binary(body) do
    body
    |> String.replace("\r\n", "\n")
    |> String.split("\n\n", trim: true)
    |> Enum.map(fn block ->
      block
      |> String.split("\n")
      |> Enum.filter(&String.starts_with?(&1, "data:"))
      |> Enum.map(fn line -> line |> String.slice(5..-1//1) |> String.trim_leading() end)
      |> Enum.join("\n")
      |> String.trim()
    end)
    |> Enum.reject(&(&1 == ""))
  end

  @doc "Redact secrets (API keys, bearer tokens, query keys) from a diagnostic string."
  def redact_secrets(text, secret \\ nil) do
    text
    |> then(fn t -> if secret, do: String.replace(t, secret, "[REDACTED]"), else: t end)
    |> String.replace(~r/Bearer\s+[A-Za-z0-9._\-+\/=]+/iu, "Bearer [REDACTED]")
    |> String.replace(~r/\b(?:sk-[A-Za-z0-9_-]{8,}|AIza[0-9A-Za-z_-]{16,})\b/u, "[REDACTED]")
    |> String.replace(~r/([?&]key=)[^&\s]+/iu, "\\1[REDACTED]")
  end

  # ── Helpers ───────────────────────────────────────────────────────────

  defp first_env(env, keys) do
    Enum.find_value(keys, fn key -> non_empty(env[key]) end)
  end

  defp non_empty(v) when is_binary(v) do
    trimmed = String.trim(v)
    if trimmed == "", do: nil, else: trimmed
  end

  defp non_empty(_), do: nil

  defp loopback_http_url?(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host}
      when scheme in ["http", "https"] and is_binary(host) ->
        MapSet.member?(@loopback_hosts, String.downcase(host))

      _ ->
        false
    end
  end

  defp put_if(map, nil, _key), do: map
  defp put_if(map, value, key), do: Map.put(map, key, value)

  defp put_if(map, nil, _key, _fun), do: map

  defp put_if(map, value, key, fun) when is_function(fun, 1) do
    Map.put(map, key, fun.(value))
  end
end
