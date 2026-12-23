defmodule OptimalSystemAgent.Providers.FastMotorTest do
  use ExUnit.Case, async: true

  alias OptimalSystemAgent.Providers.FastMotor

  describe "NO_REPLY sentinel" do
    test "detects the exact sentinel" do
      assert FastMotor.no_reply?("NO_REPLY")
      assert FastMotor.no_reply?("  NO_REPLY\n")
      refute FastMotor.no_reply?("NO_REPLY please")
      refute FastMotor.no_reply?("")
      refute FastMotor.no_reply?(nil)
      assert FastMotor.no_reply_sentinel() == "NO_REPLY"
    end
  end

  describe "zero_thinking_params/1" do
    test "gemini disables thinking with thinkingBudget 0" do
      assert FastMotor.zero_thinking_params(:gemini) == %{
               generationConfig: %{thinkingConfig: %{thinkingBudget: 0}}
             }
    end

    test "deepseek disables thinking" do
      assert FastMotor.zero_thinking_params(:deepseek) == %{thinking: %{type: "disabled"}}
    end

    test "openai defaults to gpt-4.1-mini" do
      assert FastMotor.zero_thinking_params(:openai) == %{model: "gpt-4.1-mini"}
      assert FastMotor.zero_thinking_params("openai") == %{model: "gpt-4.1-mini"}
    end

    test "local providers are loopback-only" do
      assert FastMotor.zero_thinking_params(:local_openai) == %{loopback_only: true}
      assert FastMotor.zero_thinking_params("local-openai") == %{loopback_only: true}
    end

    test "unknown provider returns empty map" do
      assert FastMotor.zero_thinking_params(:bogus) == %{}
    end
  end

  describe "build_request/2" do
    test "gemini request carries thinkingBudget 0 and SSE URL" do
      config = %{provider: :gemini, model: "gemini-2.5-flash", api_key: "AIza-test-key"}

      req =
        FastMotor.build_request(config, %{
          system_prompt: "Be quick.",
          prompt: "click Save",
          max_output_tokens: 128,
          temperature: 0.1
        })

      assert req.provider == :gemini
      assert req.method == "POST"

      assert req.url ==
               "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse"

      assert req.headers["x-goog-api-key"] == "AIza-test-key"
      assert req.headers["accept"] == "text/event-stream"

      assert req.body.generationConfig == %{
               thinkingConfig: %{thinkingBudget: 0},
               maxOutputTokens: 128,
               temperature: 0.1
             }

      assert req.body.systemInstruction == %{parts: [%{text: "Be quick."}]}
      assert req.body.contents == [%{role: "user", parts: [%{text: "click Save"}]}]
    end

    test "gemini maps assistant to model and encodes images inline" do
      config = %{provider: :gemini, model: "gemini-2.5-flash", api_key: "k"}

      req =
        FastMotor.build_request(config, %{
          messages: [
            %{
              role: "user",
              content: "look",
              images: [%{data: "data:image/png;base64,AAAA", mime_type: "image/png"}]
            },
            %{role: "assistant", content: "ok"}
          ]
        })

      [user_msg, assistant_msg] = req.body.contents
      assert user_msg.role == "user"

      assert Enum.any?(
               user_msg.parts,
               &match?(%{inlineData: %{mimeType: "image/png", data: "AAAA"}}, &1)
             )

      assert assistant_msg == %{role: "model", parts: [%{text: "ok"}]}
    end

    test "deepseek request disables thinking and sends bearer auth" do
      config = %{provider: :deepseek, model: "deepseek-chat", api_key: "ds-key"}

      req =
        FastMotor.build_request(config, %{
          prompt: "scroll down",
          prompt_cache_key: "session-1",
          max_output_tokens: 64
        })

      assert req.url == "https://api.deepseek.com/v1/chat/completions"
      assert req.headers["authorization"] == "Bearer ds-key"
      assert req.body.thinking == %{type: "disabled"}
      assert req.body.prompt_cache_key == "session-1"
      assert req.body.stream == true
      assert req.body.max_tokens == 64
      assert req.body.model == "deepseek-chat"
      assert req.body.messages == [%{role: "user", content: "scroll down"}]
    end

    test "openai defaults to gpt-4.1-mini" do
      config = %{provider: :openai, api_key: "sk-test-12345678"}
      req = FastMotor.build_request(config, %{prompt: "hi"})
      assert req.body.model == "gpt-4.1-mini"
      assert req.url == "https://api.openai.com/v1/chat/completions"
      assert req.headers["authorization"] == "Bearer sk-test-12345678"
    end

    test "openai-compatible messages with images use image_url data URIs" do
      config = %{provider: :openai, api_key: "k"}

      req =
        FastMotor.build_request(config, %{
          messages: [
            %{role: "user", content: "see", images: [%{data: "data:image/jpeg;base64,BBBB"}]}
          ]
        })

      [msg] = req.body.messages
      assert msg.role == "user"

      assert msg.content == [
               %{type: "text", text: "see"},
               %{type: "image_url", image_url: %{url: "data:image/jpeg;base64,BBBB"}}
             ]
    end

    test "openrouter adds attribution headers" do
      config = %{provider: :openrouter, api_key: "or-key"}
      req = FastMotor.build_request(config, %{prompt: "hi"})
      assert req.headers["HTTP-Referer"] == "https://miosa.ai"
      assert req.headers["X-Title"] == "MIOSA"
      assert req.body.model == "google/gemini-2.5-flash"
    end

    test "local-openai needs no api key and omits authorization" do
      config = %{provider: :local_openai, endpoint: "http://127.0.0.1:11434/v1", model: "qwen"}
      req = FastMotor.build_request(config, %{prompt: "hi"})
      assert req.url == "http://127.0.0.1:11434/v1/chat/completions"
      refute Map.has_key?(req.headers, "authorization")
      refute Map.has_key?(req.body, :thinking)
    end

    test "cloud providers require an api key" do
      assert_raise ArgumentError, ~r/requires an api_key/, fn ->
        FastMotor.build_request(%{provider: :gemini}, %{prompt: "hi"})
      end

      assert_raise ArgumentError, ~r/requires an api_key/, fn ->
        FastMotor.build_request(%{provider: :openai}, %{prompt: "hi"})
      end
    end

    test "empty turn input raises" do
      assert_raise ArgumentError, ~r/requires a prompt/, fn ->
        FastMotor.build_request(%{provider: :local_openai}, %{})
      end
    end

    test "system prompt is prepended for openai-compatible providers" do
      config = %{provider: :openai, api_key: "k"}
      req = FastMotor.build_request(config, %{system_prompt: "sys", prompt: "user"})

      assert req.body.messages == [
               %{role: "system", content: "sys"},
               %{role: "user", content: "user"}
             ]
    end
  end

  describe "without_old_images/2" do
    test "leaves messages untouched when under budget" do
      messages = [
        %{role: "user", content: "a", images: [%{data: "AAAA"}]},
        %{role: "user", content: "b", images: [%{data: "BBBB"}]}
      ]

      assert FastMotor.without_old_images(messages, 100) == messages
    end

    test "replaces images on older turns and keeps the latest" do
      messages = [
        %{role: "user", content: "first", images: [%{data: String.duplicate("A", 100)}]},
        %{role: "assistant", content: "ok"},
        %{role: "user", content: "latest", images: [%{data: String.duplicate("B", 100)}]}
      ]

      result = FastMotor.without_old_images(messages, 150)
      [first, assistant, latest] = result

      assert first.images == nil
      assert first.content == "first\n" <> FastMotor.removed_image_placeholder()
      assert assistant.content == "ok"
      assert length(latest.images) == 1
    end

    test "does not mutate the input list" do
      messages = [
        %{role: "user", content: "first", images: [%{data: String.duplicate("A", 100)}]},
        %{role: "user", content: "latest", images: [%{data: String.duplicate("B", 100)}]}
      ]

      _ = FastMotor.without_old_images(messages, 10)
      assert length(hd(messages).images) == 1
    end
  end

  describe "extract_sse_delta/2" do
    test "gemini filters thought parts" do
      raw =
        Jason.encode!(%{
          candidates: [
            %{
              content: %{parts: [%{text: "thinking", thought: true}, %{text: "hello"}]},
              finishReason: "STOP"
            }
          ]
        })

      assert FastMotor.extract_sse_delta(:gemini, raw) == {"hello", "STOP"}
    end

    test "openai-compatible extracts delta content and finish_reason" do
      raw = Jason.encode!(%{choices: [%{delta: %{content: "hi"}, finish_reason: nil}]})
      assert FastMotor.extract_sse_delta(:openai, raw) == {"hi", nil}

      raw2 = Jason.encode!(%{choices: [%{delta: %{content: "!"}, finish_reason: "length"}]})
      assert FastMotor.extract_sse_delta(:openai, raw2) == {"!", "length"}
    end

    test "malformed payload yields empty delta" do
      assert FastMotor.extract_sse_delta(:openai, "not json") == {"", nil}
      assert FastMotor.extract_sse_delta(:gemini, "{}") == {"", nil}
    end
  end

  describe "redact_secrets/2" do
    test "redacts bearer tokens, api keys and key query params" do
      text =
        "Bearer abc.def-123 sk-1234567890abcdef AIzaSyABCDEFGHIJKLMNOPQ https://x?key=secret&a=1 mysecret"

      redacted = FastMotor.redact_secrets(text, "mysecret")
      refute redacted =~ "abc.def-123"
      refute redacted =~ "sk-1234567890abcdef"
      refute redacted =~ "AIzaSyABCDEFGHIJKLMNOPQ"
      refute redacted =~ "key=secret"
      refute redacted =~ "mysecret"
      assert redacted =~ "[REDACTED]"
    end
  end

  describe "loopback_url?/1" do
    test "accepts only loopback hosts over http(s)" do
      assert FastMotor.loopback_url?("http://127.0.0.1:11434/v1")
      assert FastMotor.loopback_url?("http://localhost:8080/v1")
      assert FastMotor.loopback_url?("http://[::1]:8080/v1")
      refute FastMotor.loopback_url?("https://api.openai.com/v1")
      refute FastMotor.loopback_url?("ftp://127.0.0.1")
      refute FastMotor.loopback_url?("not a url")
    end
  end

  describe "parse_model_hint/1 and parse_provider_alias/1" do
    test "model hints" do
      assert FastMotor.parse_model_hint("gemini-2.5-flash") == %{
               provider: :gemini,
               model: "gemini-2.5-flash"
             }

      assert FastMotor.parse_model_hint("gemini:pro") == %{provider: :gemini, model: "pro"}

      assert FastMotor.parse_model_hint("deepseek-chat") == %{
               provider: :deepseek,
               model: "deepseek-chat"
             }

      assert FastMotor.parse_model_hint("openai:gpt-4.1-mini") == %{
               provider: :openai,
               model: "gpt-4.1-mini"
             }

      assert FastMotor.parse_model_hint("grok-4") == %{provider: :xai, model: "grok-4"}

      assert FastMotor.parse_model_hint("openrouter/google/gemini") == %{
               provider: :openrouter,
               model: "google/gemini"
             }

      assert FastMotor.parse_model_hint("mlx:qwen") == %{
               provider: :local_openai,
               local_kind: :mlx,
               model: "qwen"
             }

      assert FastMotor.parse_model_hint("ollama:qwen3:1.7b") == %{
               provider: :local_openai,
               local_kind: :ollama,
               model: "qwen3:1.7b"
             }

      assert FastMotor.parse_model_hint("local:qwen") == %{
               provider: :local_openai,
               local_kind: :local,
               model: "qwen"
             }

      assert FastMotor.parse_model_hint("gpt-4.1") == nil
      assert FastMotor.parse_model_hint(nil) == nil
    end

    test "provider aliases" do
      assert FastMotor.parse_provider_alias("google") == {:gemini, nil}
      assert FastMotor.parse_provider_alias("mlx") == {:local_openai, :mlx}
      assert FastMotor.parse_provider_alias("ollama") == {:local_openai, :ollama}
      assert FastMotor.parse_provider_alias("bogus") == nil
    end
  end

  describe "resolve_config/1" do
    test "returns nil when disabled" do
      env = %{"MIOSA_SKY_DIRECT_MOTOR" => "0", "OPENAI_API_KEY" => "sk-x"}
      assert FastMotor.resolve_config(env: env) == nil
    end

    test "resolves from a model hint with a provider key" do
      env = %{"GEMINI_API_KEY" => "g-key"}
      cfg = FastMotor.resolve_config(env: env, model: "gemini-2.5-flash")
      assert cfg.provider == :gemini
      assert cfg.model == "gemini-2.5-flash"
      assert cfg.api_key == "g-key"
    end

    test "uses provider default model" do
      cfg = FastMotor.resolve_config(env: %{"OPENAI_API_KEY" => "o-key"}, model: "openai:")
      assert cfg.provider == :openai
      assert cfg.model == "gpt-4.1-mini"
      assert cfg.api_key == "o-key"
    end

    test "shared API key overrides provider key" do
      env = %{"OPENAI_API_KEY" => "o-key", "MIOSA_SKY_DIRECT_MOTOR_API_KEY" => "shared"}
      cfg = FastMotor.resolve_config(env: env, model: "openai:gpt-4.1-mini")
      assert cfg.api_key == "shared"
    end

    test "missing provider key returns nil" do
      assert FastMotor.resolve_config(env: %{}, model: "openai:gpt-4.1-mini") == nil
    end

    test "explicit provider with default endpoint and timeout" do
      env = %{
        "MIOSA_SKY_DIRECT_MOTOR_PROVIDER" => "deepseek",
        "DEEPSEEK_API_KEY" => "d-key",
        "MIOSA_SKY_DIRECT_MOTOR_TIMEOUT_MS" => "2500"
      }

      cfg = FastMotor.resolve_config(env: env)
      assert cfg.provider == :deepseek
      assert cfg.model == "deepseek-chat"
      assert cfg.timeout_ms == 2500
    end

    test "local loopback env resolves without a key" do
      env = %{
        "MIOSA_SKY_DIRECT_MOTOR" => "1",
        "SKY_LOCAL_MOTOR_URL" => "http://127.0.0.1:11434/v1",
        "OLLAMA_MODEL" => "qwen2.5-vl"
      }

      cfg = FastMotor.resolve_config(env: env)
      assert cfg.provider == :local_openai
      assert cfg.endpoint == "http://127.0.0.1:11434/v1"
      assert cfg.model == "qwen2.5-vl"
      assert Map.get(cfg, :api_key) == nil
    end

    test "non-loopback local env URL is ignored" do
      env = %{"SKY_LOCAL_MOTOR_URL" => "https://evil.example.com/v1"}
      assert FastMotor.resolve_config(env: env) == nil
    end

    test "mlx hint defaults to 127.0.0.1:8080" do
      cfg = FastMotor.resolve_config(env: %{}, model: "mlx:qwen2.5-vl")
      assert cfg.provider == :local_openai
      assert cfg.endpoint == "http://127.0.0.1:8080/v1"
      assert cfg.model == "qwen2.5-vl"
    end

    test "enabled flag detects available motors, local first" do
      env = %{
        "MIOSA_SKY_DIRECT_MOTOR" => "1",
        "OPENAI_API_KEY" => "o-key",
        "SKY_LOCAL_MOTOR_URL" => "http://localhost:11434/v1"
      }

      cfg = FastMotor.resolve_config(env: env)
      assert cfg.provider == :local_openai
    end

    test "explicit url googleapis is treated as gemini" do
      env = %{"GEMINI_API_KEY" => "g-key"}

      cfg =
        FastMotor.resolve_config(
          env: env,
          model: "gemini-2.5-flash"
        )

      assert cfg.provider == :gemini
    end
  end
end
