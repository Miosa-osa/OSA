defmodule OptimalSystemAgent.Providers.FastMotor do
  @moduledoc """
  Zero-thinking fast motor request builder — a port of Optimal Sky's
  `packages/runner/src/adapters/skyDirectMotor.ts`.

  Produces provider-native request parameters for low-latency computer-use /
  quick turns:

    * Gemini — `generationConfig.thinkingConfig.thinkingBudget = 0`
    * DeepSeek — `thinking: %{type: "disabled"}`
    * OpenAI — default model `gpt-4.1-mini`
    * xAI — `grok-4.20-non-reasoning`
    * OpenRouter — `google/gemini-2.5-flash` with MIOSA attribution headers
    * local MLX / Ollama / LM Studio — loopback only, no auth header when no key

  Also provides the `NO_REPLY` silent-suppression sentinel, `prompt_cache_key`
  pass-through, the 16 MB image budget (older screenshots replaced with a
  placeholder), SSE delta extraction (filtering Gemini thought parts), secret
  redaction and `resolve_config/1` from environment variables.

  This module is additive: existing provider modules are untouched. Callers
  can call `build_request/2` for the direct fast path or read
  `zero_thinking_params/1` to overlay the thinking switch on an existing
  request body.
  """

  @type provider :: :gemini | :deepseek | :openai | :xai | :openrouter | :local_openai

  @max_image_bytes 16_000_000
  @removed_image_placeholder "[An earlier screenshot was removed to keep the request within size limits; take a new screenshot if you need to see the current state.]"
  @no_reply_sentinel "NO_REPLY"

  @defaults %{
    gemini: %{
      model: "gemini-2.5-flash",
      endpoint: "https://generativelanguage.googleapis.com/v1beta"
    },
    deepseek: %{model: "deepseek-chat", endpoint: "https://api.deepseek.com/v1"},
    openai: %{model: "gpt-4.1-mini", endpoint: "https://api.openai.com/v1"},
    xai: %{model: "grok-4.20-non-reasoning", endpoint: "https://api.x.ai/v1"},
    openrouter: %{model: "google/gemini-2.5-flash", endpoint: "https://openrouter.ai/api/v1"},
    local_openai: %{
      model: "mlx-community/Qwen2.5-VL-7B-Instruct-4bit",
      endpoint: "http://127.0.0.1:11434/v1"
    }
  }

  @cloud_env [
    {:gemini, ["GEMINI_API_KEY", "GOOGLE_API_KEY"], "SKY_GEMINI_MODEL"},
    {:deepseek, ["DEEPSEEK_API_KEY"], "SKY_DEEPSEEK_MODEL"},
    {:openai, ["OPENAI_API_KEY"], "SKY_OPENAI_MODEL"},
    {:xai, ["XAI_API_KEY"], "SKY_XAI_MODEL"},
    {:openrouter, ["OPENROUTER_API_KEY"], "SKY_OPENROUTER_MODEL"}
  ]

  @local_url_keys ["SKY_LOCAL_MOTOR_URL", "MLX_SERVER_URL", "OLLAMA_OPENAI_URL", "LM_STUDIO_URL"]
  @local_model_keys ["SKY_LOCAL_MOTOR_MODEL", "MLX_MODEL", "OLLAMA_MODEL", "LM_STUDIO_MODEL"]
  @loopback_hosts ["127.0.0.1", "localhost", "::1", "[::1]"]

  # ── Constants / sentinel ─────────────────────────────────────────────────

  def max_image_bytes, do: @max_image_bytes
  def removed_image_placeholder, do: @removed_image_placeholder
  def no_reply_sentinel, do: @no_reply_sentinel
  def defaults, do: @defaults

  @doc "True when `text` is the exact `NO_REPLY` silent-suppression sentinel."
  @spec no_reply?(String.t() | nil) :: boolean()
  def no_reply?(text) when is_binary(text), do: String.trim(text) == @no_reply_sentinel
  def no_reply?(_), do: false

  @doc """
  Wire-ready thinking switches for a provider, used to overlay onto a normal
  provider request body for quick turns.

    * `:gemini` -> `%{generationConfig: %{thinkingConfig: %{thinkingBudget: 0}}}`
    * `:deepseek` -> `%{thinking: %{type: "disabled"}}`
    * `:openai` -> `%{model: "gpt-4.1-mini"}` (default fast model)
    * `:local_openai` -> `%{loopback_only: true}`
  """
  @spec zero_thinking_params(atom() | String.t()) :: map()
  def zero_thinking_params(provider) do
    case normalize_provider(provider) do
      :gemini ->
        %{generationConfig: %{thinkingConfig: %{thinkingBudget: 0}}}

      :deepseek ->
        %{thinking: %{type: "disabled"}}

      :openai ->
        %{model: @defaults.openai.model}

      :xai ->
        %{model: @defaults.xai.model}

      :openrouter ->
        %{model: @defaults.openrouter.model}

      :local_openai ->
        %{loopback_only: true}

      _ ->
        %{}
    end
  end

  # ── Config resolution ────────────────────────────────────────────────────

  @doc """
  Resolve the direct fast-motor config from environment variables / a model
  hint, mirroring Sky's `resolveSkyDirectMotorConfig`.

  Options:
    * `:env` — env map (default `System.get_env/0`)
    * `:model` — model hint (e.g. `"gemini:gemini-2.5-flash"`, `"ollama:qwen3:1.7b"`)

  Returns a config map or `nil` when disabled/unconfigured.
  """
  @spec resolve_config(keyword()) :: map() | nil
  def resolve_config(opts \\ []) do
    env = Keyword.get(opts, :env) || System.get_env()
    flag = non_empty(env["MIOSA_SKY_DIRECT_MOTOR"])
    flag_down = if flag, do: String.downcase(flag), else: nil

    if flag_down in ["0", "false", "off", "no"] do
      nil
    else
      enabled_flag = flag_down in ["1", "true", "on", "yes"]
      timeout_ms = parse_timeout(env["MIOSA_SKY_DIRECT_MOTOR_TIMEOUT_MS"])
      explicit_url = non_empty(env["MIOSA_SKY_DIRECT_MOTOR_URL"])
      model_hint = parse_model_hint(non_empty(Keyword.get(opts, :model)))
      explicit_provider = non_empty(env["MIOSA_SKY_DIRECT_MOTOR_PROVIDER"])

      cond do
        explicit_provider != nil ->
          resolve_explicit_provider(env, explicit_provider, model_hint, explicit_url, timeout_ms)

        explicit_url != nil ->
          resolve_explicit_url(env, explicit_url, model_hint, timeout_ms)

        model_hint != nil ->
          resolve_model_hint(env, model_hint, timeout_ms)

        enabled_flag ->
          resolve_detected(env, timeout_ms)

        true ->
          nil
      end
    end
  end

  defp resolve_explicit_provider(env, raw_provider, model_hint, explicit_url, timeout_ms) do
    case parse_provider_alias(raw_provider) do
      nil ->
        nil

      {provider, local_kind} ->
        api_key = resolve_api_key(provider, env)

        if provider != :local_openai and api_key == nil do
          nil
        else
          hint_model = if model_hint && model_hint.provider == provider, do: model_hint.model

          model = resolve_model(provider, env, hint_model, local_kind)

          endpoint =
            if provider == :local_openai do
              resolve_local_endpoint(env, explicit_url, local_kind)
            else
              if explicit_url && http_url?(explicit_url), do: explicit_url
            end

          build_config(provider, model, api_key, endpoint, timeout_ms)
        end
    end
  end

  defp resolve_explicit_url(env, explicit_url, model_hint, timeout_ms) do
    if http_url?(explicit_url) do
      is_gemini_host =
        case URI.parse(explicit_url) do
          %URI{host: host} when is_binary(host) ->
            String.contains?(String.downcase(host), "googleapis.com")

          _ ->
            false
        end

      provider = if is_gemini_host, do: :gemini, else: :local_openai
      api_key = resolve_api_key(provider, env)

      if provider != :local_openai and api_key == nil do
        nil
      else
        hint_model = if model_hint && model_hint.provider == provider, do: model_hint.model
        model = resolve_model(provider, env, hint_model)

        %{provider: provider, model: model, api_key: api_key, endpoint: explicit_url}
        |> maybe_put_timeout(timeout_ms)
      end
    else
      nil
    end
  end

  defp resolve_model_hint(env, %{provider: provider} = hint, timeout_ms) do
    api_key = resolve_api_key(provider, env)

    if provider != :local_openai and api_key == nil do
      nil
    else
      model = resolve_model(provider, env, hint.model, Map.get(hint, :local_kind))

      endpoint =
        if provider == :local_openai,
          do: resolve_local_endpoint(env, nil, Map.get(hint, :local_kind))

      build_config(provider, model, api_key, endpoint, timeout_ms)
    end
  end

  defp resolve_detected(env, timeout_ms) do
    case detect_available(env) do
      [first | _] ->
        explicit_model = non_empty(env["MIOSA_SKY_DIRECT_MOTOR_MODEL"])

        first
        |> maybe_put_model(explicit_model)
        |> maybe_put_timeout(timeout_ms)

      [] ->
        nil
    end
  end

  @doc "Detect available direct motors in preference order (local loopback, then cloud keys)."
  @spec detect_available(map()) :: [map()]
  def detect_available(env \\ nil) do
    env = env || System.get_env()

    local =
      case first_env(env, @local_url_keys) do
        url when is_binary(url) ->
          if loopback_url?(url) do
            model = first_env(env, @local_model_keys) || @defaults.local_openai.model
            api_key = non_empty(env["SKY_LOCAL_MOTOR_API_KEY"])

            [
              %{provider: :local_openai, endpoint: url, model: model}
              |> maybe_put_api_key(api_key)
            ]
          else
            []
          end

        _ ->
          []
      end

    cloud =
      Enum.flat_map(@cloud_env, fn {provider, key_vars, model_var} ->
        case first_env(env, key_vars) do
          key when is_binary(key) ->
            model = non_empty(env[model_var]) || @defaults[provider].model
            [%{provider: provider, api_key: key, model: model}]

          _ ->
            []
        end
      end)

    local ++ cloud
  end

  @doc "Parse a model hint (`gemini:`, `gemini-*`, `mlx:`, `ollama:`, `openrouter/`, …)."
  @spec parse_model_hint(String.t() | nil) :: map() | nil
  def parse_model_hint(raw) when is_binary(raw) do
    lower = String.downcase(raw)

    cond do
      String.starts_with?(lower, "mlx:") ->
        %{
          provider: :local_openai,
          local_kind: :mlx,
          model: non_empty(String.slice(raw, 4..-1//1))
        }

      String.starts_with?(lower, "ollama:") ->
        %{
          provider: :local_openai,
          local_kind: :ollama,
          model: non_empty(String.slice(raw, 7..-1//1))
        }

      String.starts_with?(lower, "local-openai:") ->
        %{
          provider: :local_openai,
          local_kind: :local,
          model: non_empty(String.slice(raw, 13..-1//1))
        }

      String.starts_with?(lower, "local:") ->
        %{
          provider: :local_openai,
          local_kind: :local,
          model: non_empty(String.slice(raw, 6..-1//1))
        }

      String.starts_with?(lower, "gemini:") ->
        %{provider: :gemini, model: non_empty(String.slice(raw, 7..-1//1))}

      String.starts_with?(lower, "gemini-") ->
        %{provider: :gemini, model: raw}

      String.starts_with?(lower, "deepseek:") ->
        %{provider: :deepseek, model: non_empty(String.slice(raw, 9..-1//1))}

      String.starts_with?(lower, "deepseek-") ->
        %{provider: :deepseek, model: raw}

      String.starts_with?(lower, "openai:") ->
        %{provider: :openai, model: non_empty(String.slice(raw, 7..-1//1))}

      String.starts_with?(lower, "xai:") ->
        %{provider: :xai, model: non_empty(String.slice(raw, 4..-1//1))}

      String.starts_with?(lower, "xai/") ->
        %{provider: :xai, model: non_empty(String.slice(raw, 4..-1//1))}

      String.starts_with?(lower, "grok-") ->
        %{provider: :xai, model: raw}

      String.starts_with?(lower, "openrouter:") ->
        %{provider: :openrouter, model: non_empty(String.slice(raw, 11..-1//1))}

      String.starts_with?(lower, "openrouter/") ->
        %{provider: :openrouter, model: non_empty(String.slice(raw, 11..-1//1))}

      true ->
        nil
    end
  end

  def parse_model_hint(_), do: nil

  @doc "Parse a provider alias (`gemini`, `google`, `openai`, `mlx`, `ollama`, …)."
  @spec parse_provider_alias(String.t() | nil) :: {provider(), atom() | nil} | nil
  def parse_provider_alias(raw) when is_binary(raw) do
    case String.downcase(String.trim(raw)) do
      "gemini" -> {:gemini, nil}
      "google" -> {:gemini, nil}
      "deepseek" -> {:deepseek, nil}
      "openai" -> {:openai, nil}
      "xai" -> {:xai, nil}
      "grok" -> {:xai, nil}
      "openrouter" -> {:openrouter, nil}
      "local-openai" -> {:local_openai, :local}
      "local" -> {:local_openai, :local}
      "mlx" -> {:local_openai, :mlx}
      "ollama" -> {:local_openai, :ollama}
      _ -> nil
    end
  end

  def parse_provider_alias(_), do: nil

  defp resolve_api_key(provider, env) do
    non_empty(env["MIOSA_SKY_DIRECT_MOTOR_API_KEY"]) || provider_api_key(provider, env)
  end

  defp provider_api_key(:gemini, env), do: first_env(env, ["GEMINI_API_KEY", "GOOGLE_API_KEY"])
  defp provider_api_key(:deepseek, env), do: non_empty(env["DEEPSEEK_API_KEY"])
  defp provider_api_key(:openai, env), do: non_empty(env["OPENAI_API_KEY"])
  defp provider_api_key(:xai, env), do: non_empty(env["XAI_API_KEY"])
  defp provider_api_key(:openrouter, env), do: non_empty(env["OPENROUTER_API_KEY"])
  defp provider_api_key(:local_openai, env), do: non_empty(env["SKY_LOCAL_MOTOR_API_KEY"])

  defp resolve_model(provider, env, hint_model, local_kind \\ nil) do
    non_empty(env["MIOSA_SKY_DIRECT_MOTOR_MODEL"]) ||
      hint_model ||
      case provider do
        :gemini ->
          non_empty(env["SKY_GEMINI_MODEL"]) || @defaults.gemini.model

        :deepseek ->
          non_empty(env["SKY_DEEPSEEK_MODEL"]) || @defaults.deepseek.model

        :openai ->
          non_empty(env["SKY_OPENAI_MODEL"]) || @defaults.openai.model

        :xai ->
          non_empty(env["SKY_XAI_MODEL"]) || @defaults.xai.model

        :openrouter ->
          non_empty(env["SKY_OPENROUTER_MODEL"]) || @defaults.openrouter.model

        :local_openai ->
          keys =
            case local_kind do
              :mlx -> ["SKY_LOCAL_MOTOR_MODEL", "MLX_MODEL", "OLLAMA_MODEL", "LM_STUDIO_MODEL"]
              :ollama -> ["SKY_LOCAL_MOTOR_MODEL", "OLLAMA_MODEL", "MLX_MODEL", "LM_STUDIO_MODEL"]
              _ -> @local_model_keys
            end

          first_env(env, keys) || @defaults.local_openai.model
      end
  end

  defp resolve_local_endpoint(env, explicit_url, local_kind) do
    cond do
      is_binary(explicit_url) and http_url?(explicit_url) ->
        explicit_url

      true ->
        keys =
          case local_kind do
            :mlx ->
              ["MLX_SERVER_URL", "SKY_LOCAL_MOTOR_URL", "OLLAMA_OPENAI_URL", "LM_STUDIO_URL"]

            :ollama ->
              ["OLLAMA_OPENAI_URL", "SKY_LOCAL_MOTOR_URL", "MLX_SERVER_URL", "LM_STUDIO_URL"]

            _ ->
              @local_url_keys
          end

        case first_env(env, keys) do
          url when is_binary(url) ->
            if loopback_url?(url), do: url, else: default_local_endpoint(local_kind)

          _ ->
            default_local_endpoint(local_kind)
        end
    end
  end

  defp default_local_endpoint(:mlx), do: "http://127.0.0.1:8080/v1"
  defp default_local_endpoint(_), do: @defaults.local_openai.endpoint

  defp build_config(provider, model, api_key, endpoint, timeout_ms) do
    %{provider: provider, model: model}
    |> maybe_put_api_key(api_key)
    |> maybe_put_endpoint(endpoint)
    |> maybe_put_timeout(timeout_ms)
  end

  # ── Request building ─────────────────────────────────────────────────────

  @doc """
  Build a provider-native direct request from a config and turn input.

  Input keys: `:system_prompt`, `:prompt`, `:messages`, `:images`,
  `:max_output_tokens`, `:temperature`, `:prompt_cache_key`.

  Raises `ArgumentError` when a cloud provider has no API key.
  """
  @spec build_request(map(), map()) :: map()
  def build_request(config, input \\ %{}) when is_map(config) and is_map(input) do
    provider = normalize_provider(Map.fetch!(config, :provider))
    model = non_empty(Map.get(config, :model)) || @defaults[provider].model
    api_key = non_empty(Map.get(config, :api_key))
    endpoint = non_empty(Map.get(config, :endpoint)) || @defaults[provider].endpoint

    if provider != :local_openai and api_key == nil do
      raise ArgumentError, "Direct motor provider #{inspect(provider)} requires an api_key"
    end

    max_output_tokens = Map.get(input, :max_output_tokens) || Map.get(config, :max_output_tokens)
    temperature = Map.get(input, :temperature) || Map.get(config, :temperature)
    system_prompt = non_empty(Map.get(input, :system_prompt))
    turns = normalize_turns(input)

    headers =
      %{"content-type" => "application/json", "accept" => "text/event-stream"}
      |> then(fn h ->
        if provider == :openrouter do
          Map.merge(h, %{"HTTP-Referer" => "https://miosa.ai", "X-Title" => "MIOSA"})
        else
          h
        end
      end)
      |> Map.merge(stringify_keys(Map.get(config, :headers) || %{}))

    {headers, body} =
      if provider == :gemini do
        headers = Map.put(headers, "x-goog-api-key", api_key)

        generation_config =
          %{thinkingConfig: %{thinkingBudget: 0}}
          |> maybe_put(:maxOutputTokens, max_output_tokens)
          |> maybe_put(:temperature, temperature)

        body = %{
          contents:
            Enum.map(turns, fn turn ->
              %{
                role: if(turn.role == "assistant", do: "model", else: "user"),
                parts: gemini_parts(turn)
              }
            end),
          generationConfig: generation_config
        }

        body =
          if system_prompt do
            Map.put(body, :systemInstruction, %{parts: [%{text: system_prompt}]})
          else
            body
          end

        {headers, body}
      else
        headers =
          if api_key, do: Map.put(headers, "authorization", "Bearer " <> api_key), else: headers

        prompt_cache_key =
          non_empty(Map.get(input, :prompt_cache_key)) ||
            non_empty(Map.get(config, :prompt_cache_key))

        messages =
          if(system_prompt, do: [%{role: "system", content: system_prompt}], else: []) ++
            Enum.map(turns, &openai_message/1)

        body =
          %{model: model, messages: messages, stream: true}
          |> maybe_put(:prompt_cache_key, prompt_cache_key)
          |> then(fn b ->
            if provider == :deepseek, do: Map.put(b, :thinking, %{type: "disabled"}), else: b
          end)
          |> maybe_put(:max_tokens, max_output_tokens)
          |> maybe_put(:temperature, temperature)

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

  @doc "Strip base64 images from older turns when total image bytes exceed the budget."
  @spec without_old_images([map()], non_neg_integer()) :: [map()]
  def without_old_images(messages, max_bytes \\ @max_image_bytes) when is_list(messages) do
    limit = max(0, trunc(max_bytes))
    copied = Enum.map(messages, &copy_message/1)

    if length(copied) <= 1 do
      copied
    else
      per_message = Enum.map(copied, &message_image_bytes/1)
      total = Enum.sum(per_message)

      if total <= limit do
        copied
      else
        strip_old_images(copied, per_message, total, limit)
      end
    end
  end

  defp strip_old_images(messages, per_message, total, limit) do
    count = length(messages)
    last_index = count - 2

    {result, _total} =
      Enum.reduce(0..max(last_index, -1)//1, {messages, total}, fn i, {acc, bytes} ->
        if i > last_index or bytes <= limit do
          {acc, bytes}
        else
          msg = Enum.at(acc, i)

          if images_present?(msg) do
            removed = %{msg | images: nil}

            base_content = String.trim(to_string(removed.content))

            content =
              if base_content != "" do
                base_content <> "\n" <> @removed_image_placeholder
              else
                @removed_image_placeholder
              end

            updated = Map.put(removed, :content, content)
            {List.replace_at(acc, i, updated), bytes - Enum.at(per_message, i)}
          else
            {acc, bytes}
          end
        end
      end)

    result
  end

  defp copy_message(%{images: images} = msg) when is_list(images),
    do: %{msg | images: Enum.map(images, &Map.new/1)}

  defp copy_message(msg), do: msg

  defp images_present?(msg), do: is_list(Map.get(msg, :images)) and Map.get(msg, :images) != []

  defp message_image_bytes(%{images: images}) when is_list(images) do
    Enum.reduce(images, 0, fn frame, acc ->
      {_mime, b64} = parse_image_frame(frame)
      acc + String.length(b64)
    end)
  end

  defp message_image_bytes(_), do: 0

  defp normalize_turns(input) do
    turns =
      (Map.get(input, :messages) || [])
      |> Enum.map(fn m ->
        %{
          role: to_string(Map.get(m, :role) || "user"),
          content: to_string(Map.get(m, :content) || ""),
          images: Map.get(m, :images) || []
        }
      end)

    turns =
      cond do
        Map.has_key?(input, :prompt) and input.prompt != nil ->
          turns ++
            [
              %{
                role: "user",
                content: to_string(input.prompt),
                images: Map.get(input, :images) || []
              }
            ]

        (Map.get(input, :images) || []) != [] ->
          case List.last(turns) do
            %{role: "user"} = last ->
              List.replace_at(turns, -1, %{last | images: last.images ++ Map.get(input, :images)})

            _ ->
              turns ++ [%{role: "user", content: "", images: Map.get(input, :images)}]
          end

        true ->
          turns
      end

    if turns == [] do
      raise ArgumentError, "Direct motor turn requires a prompt, messages, or images"
    end

    without_old_images(turns)
  end

  defp parse_image_frame(frame) do
    data = frame |> Map.get(:data, "") |> to_string() |> String.trim()

    case Regex.run(~r/^data:([^;,]+);base64,(.+)$/is, data, capture: :all_but_first) do
      [mime, b64] ->
        {Map.get(frame, :mime_type) || mime, String.replace(b64, ~r/\s+/u, "")}

      _ ->
        {Map.get(frame, :mime_type) || "image/jpeg", String.replace(data, ~r/\s+/u, "")}
    end
  end

  defp gemini_parts(turn) do
    text_parts = if turn.content != "", do: [%{text: turn.content}], else: []

    image_parts =
      Enum.map(turn.images || [], fn frame ->
        {mime, b64} = parse_image_frame(frame)
        %{inlineData: %{mimeType: mime, data: b64}}
      end)

    text_parts ++ image_parts
  end

  defp openai_message(%{images: images} = turn) when is_list(images) and images != [] do
    text_parts = if turn.content != "", do: [%{type: "text", text: turn.content}], else: []

    image_parts =
      Enum.map(images, fn frame ->
        {mime, b64} = parse_image_frame(frame)
        %{type: "image_url", image_url: %{url: "data:#{mime};base64,#{b64}"}}
      end)

    %{role: turn.role, content: text_parts ++ image_parts}
  end

  defp openai_message(turn), do: %{role: turn.role, content: turn.content}

  @doc "Build the provider URL for a base endpoint + model."
  @spec provider_url(provider() | String.t(), String.t(), String.t()) :: String.t()
  def provider_url(provider, endpoint, model) do
    provider = normalize_provider(provider)
    base = String.trim_trailing(endpoint, "/")

    if provider == :gemini do
      root =
        if Regex.match?(~r/\/v\d+(?:beta\d*)?$/i, base),
          do: base,
          else: base <> "/v1beta"

      root <> "/models/" <> URI.encode(model) <> ":streamGenerateContent?alt=sse"
    else
      cond do
        Regex.match?(~r/\/chat\/completions$/i, base) -> base
        Regex.match?(~r/\/v\d+$/i, base) -> base <> "/chat/completions"
        true -> base <> "/v1/chat/completions"
      end
    end
  end

  # ── SSE / redaction helpers ──────────────────────────────────────────────

  @doc "Extract `{delta, finish_reason}` from one SSE JSON payload."
  @spec extract_sse_delta(provider() | String.t(), String.t()) ::
          {String.t(), String.t() | nil}
  def extract_sse_delta(provider, raw) do
    provider = normalize_provider(provider)

    case Jason.decode(raw) do
      {:ok, %{} = rec} ->
        if provider == :gemini do
          first = rec |> Map.get("candidates", []) |> List.first() || %{}
          parts = get_in(first, ["content", "parts"]) || []

          delta =
            parts
            |> Enum.filter(fn p ->
              Map.get(p, "thought") != true and is_binary(Map.get(p, "text"))
            end)
            |> Enum.map_join("", &Map.get(&1, "text"))

          {delta, Map.get(first, "finishReason")}
        else
          first = rec |> Map.get("choices", []) |> List.first() || %{}
          delta_obj = Map.get(first, "delta") || %{}

          delta =
            if is_binary(Map.get(delta_obj, "content")),
              do: Map.get(delta_obj, "content"),
              else: ""

          {delta, Map.get(first, "finish_reason")}
        end

      _ ->
        {"", nil}
    end
  end

  @doc "Redact bearer tokens, API keys and `?key=` query values from error text."
  @spec redact_secrets(String.t(), String.t() | nil) :: String.t()
  def redact_secrets(text, secret \\ nil) when is_binary(text) do
    text =
      if is_binary(secret) and secret != "" do
        String.replace(text, secret, "[REDACTED]")
      else
        text
      end

    text
    |> then(
      &Regex.replace(~r/Bearer\s+[A-Za-z0-9._\-+\/=]+/i, &1, "Bearer [REDACTED]", global: true)
    )
    |> then(
      &Regex.replace(~r/\b(?:sk-[A-Za-z0-9_-]{8,}|AIza[0-9A-Za-z_-]{16,})\b/, &1, "[REDACTED]",
        global: true
      )
    )
    |> then(&Regex.replace(~r/([?&]key=)[^&\s]+/i, &1, "\\1[REDACTED]", global: true))
  end

  @doc "True when a URL targets a loopback host."
  @spec loopback_url?(String.t()) :: boolean()
  def loopback_url?(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host} when scheme in ["http", "https"] and is_binary(host) ->
        String.downcase(host) in @loopback_hosts

      _ ->
        false
    end
  end

  def loopback_url?(_), do: false

  # ── Private helpers ──────────────────────────────────────────────────────

  defp normalize_provider(p) when is_atom(p), do: p
  defp normalize_provider("local-openai"), do: :local_openai

  defp normalize_provider(p) when is_binary(p) do
    case String.downcase(p) do
      "gemini" -> :gemini
      "google" -> :gemini
      "deepseek" -> :deepseek
      "openai" -> :openai
      "xai" -> :xai
      "openrouter" -> :openrouter
      "local-openai" -> :local_openai
      "local" -> :local_openai
      "ollama" -> :local_openai
      "mlx" -> :local_openai
      _ -> :unknown
    end
  end

  defp normalize_provider(_), do: :unknown

  defp non_empty(nil), do: nil

  defp non_empty(v) when is_binary(v) do
    trimmed = String.trim(v)
    if trimmed == "", do: nil, else: trimmed
  end

  defp non_empty(_), do: nil

  defp first_env(env, keys) do
    Enum.find_value(keys, fn key ->
      case non_empty(Map.get(env, key)) do
        nil -> nil
        value -> value
      end
    end)
  end

  defp http_url?(url) do
    case URI.parse(url) do
      %URI{scheme: scheme} when scheme in ["http", "https"] -> true
      _ -> false
    end
  end

  defp parse_timeout(nil), do: nil

  defp parse_timeout(raw) do
    case non_empty(raw) do
      nil ->
        nil

      trimmed ->
        case Float.parse(trimmed) do
          {value, _} when value > 0 -> trunc(value)
          _ -> nil
        end
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp maybe_put_api_key(map, nil), do: map
  defp maybe_put_api_key(map, key), do: Map.put(map, :api_key, key)

  defp maybe_put_endpoint(map, nil), do: map
  defp maybe_put_endpoint(map, endpoint), do: Map.put(map, :endpoint, endpoint)

  defp maybe_put_timeout(map, nil), do: map
  defp maybe_put_timeout(map, timeout), do: Map.put(map, :timeout_ms, timeout)

  defp maybe_put_model(map, nil), do: map
  defp maybe_put_model(map, model), do: Map.put(map, :model, model)

  defp stringify_keys(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {to_string(k), v} end)
  end
end
