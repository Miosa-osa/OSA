import Config

# Guarantee SHELL for the erlexec (:exec) port program.
# erlexec's native port hard-exits (status 4) at startup when SHELL is unset
# or empty (erlexec c_src/exec.cpp: "SHELL environment variable not set!").
# Non-login environments such as CI, systemd units, minimal containers, and test
# runners often don't export SHELL, which crashes the whole OpenComputers
# subsystem on boot. runtime.exs runs before the app tree (and :exec) start,
# so default it here to a real shell.
if System.get_env("SHELL") in [nil, ""] do
  System.put_env("SHELL", Enum.find(["/bin/bash", "/bin/sh"], &File.exists?/1) || "/bin/sh")
end

# ── User config dir resolved at RUNTIME, not compile time ────────────────
# config/config.exs sets config_dir with Path.expand("~/.osa"), which is
# evaluated during `mix release` on the build host (HOME=/home/runner on CI)
# and would otherwise bake that path into the release. Resolve it here at boot
# so it tracks the running user's home (or OSA_HOME override).
#
# EXCEPT under :test. config/test.exs goes to great lengths to keep the suite
# out of the operator's real ~/.osa (bootstrap_dir, permissions_file,
# durable_log_dir, ...), but `config_dir` wins over `bootstrap_dir` in
# `ConfigFile.config_dir/0` and runtime.exs is loaded AFTER test.exs — so this
# very line silently defeated all of it. The suite was writing real session
# ledgers, briefs and plans into ~/.osa/sessions on every run (2000+ files
# accumulated on a developer box), and because those files are keyed by
# `System.unique_integer/1` — unique only WITHIN a VM — a later run's session id
# could collide with a leftover ledger from an earlier run and read back a goal
# it never set. That is a genuine cross-run flake source, not a theoretical one:
# `GoalVerifier.skip_reason/1` returned `nil` instead of `:no_goal` because a
# stale `## Goal` section from a previous suite run was still on disk.
#
# So give :test a per-RUN home under tmp, wiped at config-load time, exactly
# like the per-run test database above it in config/test.exs — same tag
# (`OSA_HTTP_PORT`, falling back to the OS pid) so two concurrent suites never
# clobber each other, and the same age-based sweep so per-run naming does not
# leak directories forever.
config_dir =
  if config_env() == :test do
    test_home_tag = System.get_env("OSA_HTTP_PORT") || System.pid()
    test_home = Path.join(System.tmp_dir!(), "osa-test-home-#{test_home_tag}")

    _ = File.rm_rf(test_home)
    _ = File.mkdir_p(test_home)

    stale_home_before = System.os_time(:second) - 86_400

    for stale <- Path.wildcard(Path.join(System.tmp_dir!(), "osa-test-home-*")),
        match?(
          {:ok, %{mtime: mtime}} when mtime < stale_home_before,
          File.stat(stale, time: :posix)
        ) do
      _ = File.rm_rf(stale)
    end

    test_home
  else
    System.get_env("OSA_HOME") || Path.expand("~/.osa")
  end

# config/config.exs derives skills_dir, episodic_dir, mcp_config_path,
# bootstrap_dir, data_dir, sessions_dir and Store.Repo's database path from
# the SAME Path.expand("~/.osa/...") pattern as config_dir above — but only
# config_dir gets re-resolved here at boot. The other six are still whatever
# HOME was on the machine that ran `mix release` (e.g. /Users/runner on CI),
# so every fresh install boots pointed at a directory that only exists on the
# build host: Exqlite.Connection fails with `enoent` opening the sqlite file,
# the backend crash-loops before it can ever save onboarding state, and
# `osa doctor` reports missing workspace files it's looking for in the wrong
# place. Re-derive all of them from the same runtime-resolved config_dir so
# they track the operator's actual home like config_dir already does.
config :optimal_system_agent,
  config_dir: config_dir,
  skills_dir: Path.join(config_dir, "skills"),
  episodic_dir: Path.join(config_dir, "memory/episodic"),
  mcp_config_path: Path.join(config_dir, "mcp.json"),
  data_dir: Path.join(config_dir, "data"),
  sessions_dir: Path.join(config_dir, "sessions")

# `bootstrap_dir` and Store.Repo's `database` are the two keys config/test.exs
# deliberately owns, and runtime.exs is loaded AFTER it. Setting them here
# unconditionally would silently overwrite that isolation with a value test.exs
# never chose — the same class of bug this file is fixing, just pointed at the
# suite instead of the operator. Under :test they are already isolated under
# tmp (with their own fresh-per-run and stale-sweep handling), so leave them
# alone and only re-resolve them where the frozen compile-time path is the
# actual problem.
if config_env() != :test do
  config :optimal_system_agent, bootstrap_dir: config_dir

  config :optimal_system_agent, OptimalSystemAgent.Store.Repo,
    database: Path.join(config_dir, "osa.db")
end

# ── Logger level override via env var ────────────────────────────────────
case System.get_env("LOGGER_LEVEL") do
  "warning" -> config :logger, level: :warning
  "error" -> config :logger, level: :error
  "info" -> config :logger, level: :info
  "debug" -> config :logger, level: :debug
  _ -> :ok
end

# ── Helper functions for env var parsing ─────────────────────────────────
parse_float = fn
  nil, default ->
    default

  str, default ->
    case Float.parse(str) do
      {val, _} -> val
      :error -> default
    end
end

parse_int = fn
  nil, default ->
    default

  str, default ->
    case Integer.parse(str) do
      {val, _} -> val
      :error -> default
    end
end

# ── .env file loading ──────────────────────────────────────────────────
# Load .env from project root OR ~/.osa/.env (project root takes priority).
# Only sets vars that aren't already in the environment (explicit env wins).
# Skipped in test env so OSA_HTTP_PORT / DATABASE_URL from .env don't
# override test.exs config (port 0, platform_enabled: false).
if config_env() != :test do
  for env_path <- [Path.expand(".env"), Path.expand("~/.osa/.env")] do
    if File.exists?(env_path) do
      env_path
      |> File.read!()
      |> String.split("\n")
      |> Enum.each(fn line ->
        line = String.trim(line)

        case line do
          "#" <> _ ->
            :skip

          "" ->
            :skip

          _ ->
            case String.split(line, "=", parts: 2) do
              [key, value] ->
                key = String.trim(key)
                value = value |> String.trim() |> String.trim("\"") |> String.trim("'")

                if key != "" and value != "" and is_nil(System.get_env(key)) do
                  System.put_env(key, value)
                end

              _ ->
                :skip
            end
        end
      end)
    end
  end
end

# ── Platform environment file (lowest precedence) ─────────────────────
# MIOSA's envd writes the provider it provisions for this machine to
# /opt/osagent/env.sh (`export KEY='value'` lines) on `/osa/configure`. The
# `osagent serve` service sources it, but an `osa` started by hand from a
# desktop terminal does not, and that user would land in onboarding for a
# provider the platform already set up. Read it here as DEFAULTS: anything in
# the environment or in the .env files above wins. OSA_HOME is never taken from
# it (the config dir was resolved above from the real environment). An
# unreadable file (it is 0600, owned by the desktop user) is simply skipped.
# `OSA_PLATFORM_ENV_FILE` points elsewhere; empty disables. Same parse as
# `Onboarding.Provisioned.parse_env/1`.
if config_env() != :test do
  platform_env_file =
    case System.get_env("OSA_PLATFORM_ENV_FILE") do
      nil -> "/opt/osagent/env.sh"
      path -> path
    end

  with true <- platform_env_file != "",
       {:ok, content} <- File.read(platform_env_file) do
    content
    |> String.split(~r/\r?\n/)
    |> Enum.each(fn line ->
      line = line |> String.trim() |> String.replace_prefix("export ", "") |> String.trim()

      with false <- line == "" or String.starts_with?(line, "#"),
           [key, value] <- String.split(line, "=", parts: 2),
           key = String.trim(key),
           true <- Regex.match?(~r/^[A-Za-z_][A-Za-z0-9_]*$/, key) and key != "OSA_HOME" do
        value =
          case String.trim(value) do
            "'" <> rest -> rest |> String.trim_trailing("'") |> String.replace("'\\''", "'")
            "\"" <> rest -> String.trim_trailing(rest, "\"")
            other -> other
          end

        if value != "" and is_nil(System.get_env(key)), do: System.put_env(key, value)
      end
    end)
  end
end

# ── MIOSA AI Gateway (platform mode) ──────────────────────────────────
# A MIOSA sandbox run hands OSA a run-scoped, OpenAI-compatible gateway
# endpoint instead of a vendor key:
#
#   MIOSA_AI_GATEWAY_URL  base URL; requests go to <url>/chat/completions
#   MIOSA_AI_GATEWAY_KEY  run-scoped bearer key the gateway accepts
#
# The gateway holds the vendor credentials and routes by model name, so every
# gateway model (Ollama Cloud models included) works with no key of OSA's own.
# Both variables must be present; one without the other is ignored and OSA
# keeps its existing behavior. Mirrors `Providers.MiosaGateway.from_env/1`,
# inlined because runtime.exs must not depend on application modules.
miosa_ai_gateway =
  case {System.get_env("MIOSA_AI_GATEWAY_URL"), System.get_env("MIOSA_AI_GATEWAY_KEY")} do
    {url, key} when is_binary(url) and is_binary(key) ->
      url = url |> String.trim() |> String.trim_trailing("/")
      key = String.trim(key)
      if url != "" and key != "", do: %{url: url, key: key}

    _ ->
      nil
  end

# The OpenAI-compatible endpoint and its key are resolved as ONE pair, so a key
# is never sent to a host it was not issued for:
#
#   1. OPENAI_BASE_URL set: that URL with OPENAI_API_KEY (existing behavior).
#      When it names the gateway itself and OPENAI_API_KEY is absent, the
#      gateway key is the key for that URL.
#   2. Otherwise, with the gateway configured: the gateway URL and its key. A
#      stray OPENAI_API_KEY (issued for api.openai.com) is not paired with it.
#   3. Otherwise: no URL override, OPENAI_API_KEY as before.
openai_base_url =
  case System.get_env("OPENAI_BASE_URL") do
    url when is_binary(url) -> if String.trim(url) != "", do: String.trim(url)
    _ -> nil
  end

openai_env_key =
  case System.get_env("OPENAI_API_KEY") do
    key when is_binary(key) and key != "" -> key
    _ -> nil
  end

{openai_url_override, openai_api_key} =
  cond do
    openai_base_url ->
      gateway_key =
        if miosa_ai_gateway && String.trim_trailing(openai_base_url, "/") == miosa_ai_gateway.url,
          do: miosa_ai_gateway.key

      {openai_base_url, openai_env_key || gateway_key}

    miosa_ai_gateway ->
      {miosa_ai_gateway.url, miosa_ai_gateway.key}

    true ->
      {nil, openai_env_key}
  end

# Smart provider auto-detection: explicit override > API key presence > ollama fallback
provider_map = %{
  "ollama" => :ollama,
  "anthropic" => :anthropic,
  "openai" => :openai,
  "groq" => :groq,
  "openrouter" => :openrouter,
  "surplus" => :surplus,
  "together" => :together,
  "fireworks" => :fireworks,
  "deepseek" => :deepseek,
  "mistral" => :mistral,
  "silk" => :silk,
  "cerebras" => :cerebras,
  "google" => :google,
  "cohere" => :cohere,
  "perplexity" => :perplexity,
  "xai" => :xai,
  "sambanova" => :sambanova,
  "hyperbolic" => :hyperbolic,
  "lmstudio" => :lmstudio,
  "llamacpp" => :llamacpp,
  "uncensored" => :uncensored,
  "miosa" => :miosa,
  "replicate" => :replicate,
  "qwen" => :qwen,
  "moonshot" => :moonshot,
  "zhipu" => :zhipu,
  "glm" => :zhipu,
  "volcengine" => :volcengine,
  "baichuan" => :baichuan,
  "ollama_cloud" => :ollama_cloud,
  # The account/subscription providers. Their absence here was silent and
  # total: `Map.get(provider_map, env, :ollama)` turned a `.env` saying
  # `OSA_DEFAULT_PROVIDER=openai_codex` into `:ollama` on the next boot, so a
  # user who connected their ChatGPT plan and picked `gpt-5.2-codex` had OSA
  # ask the local Ollama daemon for a model it has never heard of. The
  # sign-in worked, the config was written correctly, and the routing threw
  # it away — the "I connected it and it still fails" shape.
  #
  # All four are registered providers (`Providers.Registry.list_providers/0`
  # returns them); only this lookup table had not been updated when they
  # shipped. They hold no key here on purpose: their credential lives in
  # `~/.osa/subscriptions.json` or in the vendor's own CLI, never in `.env`.
  "openai_codex" => :openai_codex,
  "claude_cli" => :claude_cli,
  "copilot_cli" => :copilot_cli,
  "bedrock" => :bedrock
}

default_provider =
  cond do
    env = System.get_env("OSA_DEFAULT_PROVIDER") -> Map.get(provider_map, env, :ollama)
    # Platform mode outranks every key-presence guess below. In particular a
    # sandbox also carries MIOSA_API_KEY, but that is its platform identity
    # token, not an inference key, so it must not select :miosa here.
    miosa_ai_gateway -> :openai
    System.get_env("MIOSA_API_KEY") -> :miosa
    # Ollama Cloud is the MAIN recommended path (no local GPU needed). An
    # OLLAMA_API_KEY (or an ollama.com OLLAMA_URL) routes through the native
    # Ollama provider pinned to the cloud endpoint.
    System.get_env("OLLAMA_API_KEY") -> :ollama
    (u = System.get_env("OLLAMA_URL")) && String.contains?(u, "ollama.com") -> :ollama
    System.get_env("ANTHROPIC_API_KEY") -> :anthropic
    System.get_env("OPENAI_API_KEY") -> :openai
    System.get_env("GROQ_API_KEY") -> :groq
    System.get_env("OPENROUTER_API_KEY") -> :openrouter
    System.get_env("SURPLUS_API_KEY") -> :surplus
    true -> :ollama
  end

config :optimal_system_agent,
  # LLM Providers — API keys
  anthropic_api_key: System.get_env("ANTHROPIC_API_KEY"),
  openai_api_key: openai_api_key,
  groq_api_key: System.get_env("GROQ_API_KEY"),
  openrouter_api_key: System.get_env("OPENROUTER_API_KEY"),
  surplus_api_key: System.get_env("SURPLUS_API_KEY"),
  google_api_key: System.get_env("GOOGLE_API_KEY"),
  deepseek_api_key: System.get_env("DEEPSEEK_API_KEY"),
  mistral_api_key: System.get_env("MISTRAL_API_KEY"),
  silk_api_key: System.get_env("SILK_API_KEY"),
  together_api_key: System.get_env("TOGETHER_API_KEY"),
  fireworks_api_key: System.get_env("FIREWORKS_API_KEY"),
  replicate_api_key: System.get_env("REPLICATE_API_KEY"),
  perplexity_api_key: System.get_env("PERPLEXITY_API_KEY"),
  cohere_api_key: System.get_env("COHERE_API_KEY"),
  qwen_api_key: System.get_env("QWEN_API_KEY"),
  zhipu_api_key: System.get_env("ZHIPU_API_KEY"),
  moonshot_api_key: System.get_env("MOONSHOT_API_KEY"),
  volcengine_api_key: System.get_env("VOLCENGINE_API_KEY"),
  baichuan_api_key: System.get_env("BAICHUAN_API_KEY"),
  xai_api_key: System.get_env("XAI_API_KEY"),
  cerebras_api_key: System.get_env("CEREBRAS_API_KEY"),
  sambanova_api_key: System.get_env("SAMBANOVA_API_KEY"),
  hyperbolic_api_key: System.get_env("HYPERBOLIC_API_KEY"),
  lmstudio_api_key: System.get_env("LMSTUDIO_API_KEY"),
  llamacpp_api_key: System.get_env("LLAMACPP_API_KEY"),
  uncensored_api_key: System.get_env("UNCENSORED_API_KEY"),
  # Bedrock's key mode uses AWS's own variable name rather than a
  # `BEDROCK_API_KEY` of OSA's invention, so a user who already exported it
  # for the AWS CLI or an SDK does not have to export it twice under a second
  # name. Its account mode needs nothing here: the AWS credential chain is
  # read live per request, never snapshotted at boot.
  bedrock_api_key: System.get_env("AWS_BEARER_TOKEN_BEDROCK"),

  # LLM Providers — model overrides (per-provider, takes precedence over OSA_MODEL)
  google_model: System.get_env("GOOGLE_MODEL"),
  deepseek_model: System.get_env("DEEPSEEK_MODEL"),
  mistral_model: System.get_env("MISTRAL_MODEL"),
  together_model: System.get_env("TOGETHER_MODEL"),
  fireworks_model: System.get_env("FIREWORKS_MODEL"),
  replicate_model: System.get_env("REPLICATE_MODEL"),
  perplexity_model: System.get_env("PERPLEXITY_MODEL"),
  cohere_model: System.get_env("COHERE_MODEL"),
  qwen_model: System.get_env("QWEN_MODEL"),
  zhipu_model: System.get_env("ZHIPU_MODEL"),
  moonshot_model: System.get_env("MOONSHOT_MODEL"),
  volcengine_model: System.get_env("VOLCENGINE_MODEL"),
  baichuan_model: System.get_env("BAICHUAN_MODEL"),
  xai_model: System.get_env("XAI_MODEL"),
  bedrock_model: System.get_env("BEDROCK_MODEL"),
  cerebras_model: System.get_env("CEREBRAS_MODEL"),
  sambanova_model: System.get_env("SAMBANOVA_MODEL"),
  hyperbolic_model: System.get_env("HYPERBOLIC_MODEL"),
  lmstudio_model: System.get_env("LMSTUDIO_MODEL"),
  llamacpp_model: System.get_env("LLAMACPP_MODEL"),
  uncensored_model: System.get_env("UNCENSORED_MODEL"),

  # ── Channel Adapters ────────────────────────────────────────────────
  # WhatsApp (Baileys bridge sidecar)
  whatsapp_enabled: System.get_env("WHATSAPP_ENABLED") == "true",
  whatsapp_bridge_url: System.get_env("WHATSAPP_BRIDGE_URL") || "http://127.0.0.1:3001",

  # Matrix
  matrix_homeserver: System.get_env("MATRIX_HOMESERVER"),
  matrix_access_token: System.get_env("MATRIX_ACCESS_TOKEN"),
  matrix_allowed_users: System.get_env("MATRIX_ALLOWED_USERS"),

  # Email (IMAP + SMTP)
  email_imap_host: System.get_env("EMAIL_IMAP_HOST"),
  email_imap_port: parse_int.(System.get_env("EMAIL_IMAP_PORT"), 993),
  email_smtp_host: System.get_env("EMAIL_SMTP_HOST"),
  email_smtp_port: parse_int.(System.get_env("EMAIL_SMTP_PORT"), 587),
  email_address: System.get_env("EMAIL_ADDRESS"),
  email_password: System.get_env("EMAIL_PASSWORD"),
  email_poll_interval: parse_int.(System.get_env("EMAIL_POLL_INTERVAL"), 15),
  email_allowed_senders: System.get_env("EMAIL_ALLOWED_SENDERS"),

  # LINE Messaging API
  line_channel_token: System.get_env("LINE_CHANNEL_TOKEN"),
  line_channel_secret: System.get_env("LINE_CHANNEL_SECRET"),

  # Signal (signal-cli REST API)
  signal_api_url: System.get_env("SIGNAL_API_URL"),
  signal_phone_number: System.get_env("SIGNAL_PHONE_NUMBER"),

  # DingTalk
  dingtalk_client_id: System.get_env("DINGTALK_CLIENT_ID"),
  dingtalk_client_secret: System.get_env("DINGTALK_CLIENT_SECRET"),

  # Feishu/Lark
  feishu_app_id: System.get_env("FEISHU_APP_ID"),
  feishu_app_secret: System.get_env("FEISHU_APP_SECRET"),
  feishu_verification_token: System.get_env("FEISHU_VERIFICATION_TOKEN"),

  # WeCom (Enterprise WeChat)
  wecom_bot_key: System.get_env("WECOM_BOT_KEY"),
  wecom_webhook_token: System.get_env("WECOM_WEBHOOK_TOKEN"),

  # Computer Use is part of the standard agent harness on supported desktops.
  # Keep an explicit opt-out for managed/headless deployments; absence means
  # enabled so every provider sees the same machine-action capability.
  computer_use_enabled:
    (case System.get_env("OSA_COMPUTER_USE") do
       value when value in ["false", "0", "no", "off"] -> false
       _ -> true
     end),
  computer_use_platform:
    (case System.get_env("OSA_COMPUTER_USE_PLATFORM") do
       nil -> nil
       "" -> nil
       "miosa" -> :miosa
       "macos" -> :macos
       "linux_x11" -> :linux_x11
       "linux_wayland" -> :linux_wayland
       _ -> nil
     end),
  computer_use_miosa: [
    computer_id: System.get_env("MIOSA_COMPUTER_ID") || System.get_env("OSA_COMPUTER_ID"),
    api_key: System.get_env("MIOSA_API_KEY"),
    base_url: System.get_env("MIOSA_API_BASE_URL") || "https://api.miosa.ai/api/v1"
  ],

  # Ollama overrides (OLLAMA_API_KEY required for cloud instances)
  # Falls back to config.exs values (Ollama Cloud + deepseek-v4.1-flash:cloud)
  # when no env var set.
  # When an Ollama Cloud key is present but no explicit URL, pin to the
  # cloud endpoint (no GPU needed). Otherwise use the local default.
  ollama_url:
    System.get_env("OLLAMA_URL") ||
      if(System.get_env("OLLAMA_API_KEY"),
        do: "https://ollama.com",
        else:
          Application.compile_env(:optimal_system_agent, :ollama_url, "http://localhost:11434")
      ),
  # Context window ceiling for LOCAL models. `auto` (default) picks the largest
  # window whose KV cache still fits in VRAM beside the weights — never below
  # 32k, never above the model's trained window. A number pins it.
  ollama_num_ctx:
    (case System.get_env("OLLAMA_NUM_CTX") do
       # Baked default: this build runs a 128k-capable local MoE with a q4_0 KV
       # cache, and the backend is spawned by launchers that do not propagate
       # ~/.osa/.env — so the env-driven :auto path never saw the real values.
       # Pin 128k here so the window is deterministic regardless of spawn path.
       nil ->
         215_040

       "auto" ->
         :auto

       s ->
         case Integer.parse(s) do
           {n, _} when n >= 2048 -> n
           _ -> :auto
         end
     end),
  # The daemon's KV cache quantisation (OLLAMA_KV_CACHE_TYPE on the Ollama
  # service: f16 | q8_0 | q4_0). OSA cannot read the daemon's env, so mirror
  # the value here; it scales the KV-cache term of every fit / auto-window
  # calculation (q8_0 halves it, q4_0 quarters it).
  ollama_kv_cache_type:
    (case System.get_env("OLLAMA_KV_CACHE_TYPE") do
       # Baked default: the daemon runs q4_0 (systemd drop-in); mirror it so the
       # fit / auto-window math matches reality without depending on env.
       nil -> "q4_0"
       s -> String.downcase(String.trim(s))
     end),
  # The literal fallback here used to read "glm-5.2:cloud" - a value that could
  # never actually be returned. `config/config.exs` ALWAYS sets `:ollama_model`
  # at compile time (currently "qwen3-next:80b"), so `compile_env/3`'s third
  # argument only fires if that line is ever deleted; a stale, unrelated
  # literal there just misled anyone reading this as "the real default".
  # Mirror config.exs's actual value instead of inventing a second one that
  # can drift out of sync with it.
  ollama_model:
    System.get_env("OLLAMA_MODEL") ||
      Application.compile_env(:optimal_system_agent, :ollama_model, "qwen3-next:80b"),
  ollama_api_key: System.get_env("OLLAMA_API_KEY"),
  # OLLAMA_THINK: force extended reasoning on ("true") or off ("false") for ALL
  # Ollama models, overriding the serving-mode default in both directions.
  # Default nil → Ollama.reasoning_decision/2 decides by SERVING MODE: reasoning
  # ON for cloud-served tags (the provider manages stall risk and the user is
  # paying for the capability), OFF for locally served reasoning models, where an
  # unbounded thinking phase can stall a turn for 10+ minutes.
  ollama_think:
    (case System.get_env("OLLAMA_THINK") do
       "true" -> true
       "false" -> false
       # Default nil (NOT false): let Ollama.reasoning_decision/2 decide by
       # serving mode + effort, exactly as the comment above promises. A baked
       # `false` short-circuits that whole decision (it matches the `:config`
       # branch before serving-mode/effort are ever consulted), silently
       # disabling cloud reasoning AND per-turn effort steering. Local reasoning
       # models are still protected from unbounded thinking by the dedicated
       # `:local_stall_guard` branch, so nil does not re-arm the "thinks on every
       # turn" problem. Explicit OLLAMA_THINK=true/false still overrides both ways.
       _ -> nil
     end),
  # OLLAMA_TOOLS: force tool schemas to be sent ("true") or withheld ("false")
  # for ALL Ollama models, overriding `Ollama.tools_decision/2` in both
  # directions. Default nil → the daemon's /api/show capabilities and the model
  # catalog decide; a model too small to hold the schemas is still withheld, and
  # a model of an unrecognised family now gets them (an unknown name is not
  # evidence that a model lacks tool calling).
  ollama_tools:
    (case System.get_env("OLLAMA_TOOLS") do
       "true" -> true
       "false" -> false
       _ -> nil
     end),

  # MIOSA / Optimal — routes through openai_compat with optimal.miosa.ai base URL
  miosa_api_key: System.get_env("MIOSA_API_KEY"),
  miosa_url: System.get_env("MIOSA_URL") || "https://optimal.miosa.ai/v1",
  miosa_model: System.get_env("MIOSA_MODEL") || System.get_env("OSA_MODEL") || "nemotron-3-miosa",

  # Channel tokens
  telegram_bot_token: System.get_env("TELEGRAM_BOT_TOKEN"),
  discord_bot_token: System.get_env("DISCORD_BOT_TOKEN"),
  slack_bot_token: System.get_env("SLACK_BOT_TOKEN"),
  # Channel webhook signing secrets — used to HMAC-verify inbound webhooks.
  # When a bot token is set but the signing secret is missing, verification
  # FAILS CLOSED (see slack.ex / channel_routes.ex) so an unauthenticated
  # party cannot drive agent turns.
  slack_signing_secret: System.get_env("SLACK_SIGNING_SECRET"),
  signal_webhook_secret: System.get_env("SIGNAL_WEBHOOK_SECRET"),
  # Per-channel allowlists (comma-separated ids). Empty = current open behavior
  # unless the deployment sets these to restrict who can drive agent turns.
  telegram_allowed_chats: System.get_env("TELEGRAM_ALLOWED_CHATS"),
  discord_allowed_users: System.get_env("DISCORD_ALLOWED_USERS"),
  slack_allowed_users: System.get_env("SLACK_ALLOWED_USERS"),

  # Provider selection
  default_provider: default_provider,
  # Default model — resolved from OSA_MODEL env, or provider-specific env var.
  # Falls back to OLLAMA_MODEL only when the active provider is actually ollama.
  default_model:
    System.get_env("OSA_MODEL") ||
      (case default_provider do
         :miosa ->
           System.get_env("MIOSA_MODEL") || "nemotron-3-miosa"

         :ollama ->
           # Same dead-literal fix as `ollama_model` above: mirror config.exs's
           # actual compiled default instead of a stale, unrelated string.
           System.get_env("OLLAMA_MODEL") ||
             Application.compile_env(
               :optimal_system_agent,
               :ollama_model,
               "qwen3-next:80b"
             )

         :groq ->
           System.get_env("GROQ_MODEL")

         :anthropic ->
           System.get_env("ANTHROPIC_MODEL")

         :openai ->
           System.get_env("OPENAI_MODEL")

         :openrouter ->
           System.get_env("OPENROUTER_MODEL")

         :surplus ->
           System.get_env("SURPLUS_MODEL") || "claude-fable-5.1"

         :deepseek ->
           System.get_env("DEEPSEEK_MODEL")

         :together ->
           System.get_env("TOGETHER_MODEL")

         :fireworks ->
           System.get_env("FIREWORKS_MODEL")

         :silk ->
           System.get_env("SILK_MODEL")

         :mistral ->
           System.get_env("MISTRAL_MODEL")

         :google ->
           System.get_env("GOOGLE_MODEL")

         :cohere ->
           System.get_env("COHERE_MODEL")

         :xai ->
           System.get_env("XAI_MODEL")

         :cerebras ->
           System.get_env("CEREBRAS_MODEL")

         :lmstudio ->
           System.get_env("LMSTUDIO_MODEL")

         :llamacpp ->
           System.get_env("LLAMACPP_MODEL")

         :uncensored ->
           System.get_env("UNCENSORED_MODEL")

         _ ->
           nil
       end),

  # HTTP channel
  shared_secret:
    System.get_env("OSA_SHARED_SECRET") ||
      (if System.get_env("OSA_REQUIRE_AUTH") == "true" do
         raise "OSA_SHARED_SECRET must be set when OSA_REQUIRE_AUTH=true"
       else
         # Don't override test.exs or config.exs secrets; nil means dev mode (open access)
         Application.get_env(:optimal_system_agent, :shared_secret)
       end),
  require_auth: System.get_env("OSA_REQUIRE_AUTH", "false") == "true",

  # Bind address for the HTTP channel.
  # Defaults to 127.0.0.1 (loopback) — safe with open-access dev mode.
  # Set OSA_HTTP_IP=0.0.0.0 to expose on all interfaces (requires auth).
  http_ip:
    (case System.get_env("OSA_HTTP_IP", "127.0.0.1") do
       "0.0.0.0" ->
         {0, 0, 0, 0}

       "::1" ->
         {0, 0, 0, 0, 0, 0, 0, 1}

       "::" ->
         {0, 0, 0, 0, 0, 0, 0, 0}

       ip_str ->
         parts = String.split(ip_str, ".")

         if length(parts) == 4 do
           octets =
             Enum.map(parts, fn part ->
               case Integer.parse(part) do
                 {n, ""} when n in 0..255 -> n
                 _ -> :invalid
               end
             end)

           if Enum.any?(octets, &(&1 == :invalid)) do
             require Logger

             Logger.warning(
               "[runtime] Invalid OSA_HTTP_IP #{inspect(ip_str)}; falling back to 127.0.0.1"
             )

             {127, 0, 0, 1}
           else
             List.to_tuple(octets)
           end
         else
           {127, 0, 0, 1}
         end
     end),

  # Budget limits (USD) are opt-in. No env var/config set means no limit
  # at all: the Budget GenServer tracks spend but never reports over-limit,
  # and the status-bar budget chip stays hidden.
  daily_budget_usd: parse_float.(System.get_env("OSA_DAILY_BUDGET_USD"), nil),
  monthly_budget_usd: parse_float.(System.get_env("OSA_MONTHLY_BUDGET_USD"), nil),
  per_call_limit_usd: parse_float.(System.get_env("OSA_PER_CALL_LIMIT_USD"), nil),

  # Treasury. Only the enable flag is live — `Budget.Treasury` makes no
  # `Application.get_env` calls, so the auto-debit/daily/max-single keys
  # configured nothing and were removed.
  treasury_enabled: System.get_env("OSA_TREASURY_ENABLED") == "true",

  # Fleet management
  fleet_enabled: System.get_env("OSA_FLEET_ENABLED") == "true",

  # Wallet integration. Only `:wallet_enabled` is read
  # (tools/builtins/wallet_ops.ex:10).
  wallet_enabled: System.get_env("OSA_WALLET_ENABLED") == "true",

  # OTA updates
  update_enabled: System.get_env("OSA_UPDATE_ENABLED") == "true",
  update_url: System.get_env("OSA_UPDATE_URL"),
  update_interval: parse_int.(System.get_env("OSA_UPDATE_INTERVAL"), 86_400_000),

  # OpenComputers host daemon mode. The installer sets the env var in the
  # launchd/systemd service; the marker is kept for interactive CLI enablement.
  # Test fixtures own these registered processes. A developer's marker must not
  # override config/test.exs and start permanent children behind those fixtures.
  open_computers_enabled:
    config_env() != :test and
      (System.get_env("OSA_OPEN_COMPUTERS_ENABLED") == "true" or
         File.exists?(Path.expand("~/.osa/.open_computers_enabled"))),

  # Operator policy for delegated inference only. Persist in the service env;
  # a main/manual session remains free to select local models.
  subagent_cloud_only:
    (case System.get_env("OSA_SUBAGENT_CLOUD_ONLY") do
       nil -> Application.compile_env(:optimal_system_agent, :subagent_cloud_only, false)
       "false" -> false
       "true" -> true
       other -> raise "OSA_SUBAGENT_CLOUD_ONLY must be true or false, got: #{inspect(other)}"
     end),

  # Provider failover chain — auto-detected from configured API keys.
  # Override with comma-separated list: OSA_FALLBACK_CHAIN=anthropic,openai,ollama
  fallback_chain:
    (case System.get_env("OSA_FALLBACK_CHAIN") do
       nil ->
         candidates = [
           {:anthropic, System.get_env("ANTHROPIC_API_KEY")},
           {:openai, openai_api_key},
           {:groq, System.get_env("GROQ_API_KEY")},
           {:openrouter, System.get_env("OPENROUTER_API_KEY")},
           {:surplus, System.get_env("SURPLUS_API_KEY")},
           {:deepseek, System.get_env("DEEPSEEK_API_KEY")},
           {:together, System.get_env("TOGETHER_API_KEY")},
           {:fireworks, System.get_env("FIREWORKS_API_KEY")},
           {:mistral, System.get_env("MISTRAL_API_KEY")},
           {:google, System.get_env("GOOGLE_API_KEY")},
           {:cohere, System.get_env("COHERE_API_KEY")}
         ]

         configured = for {name, key} <- candidates, key != nil and key != "", do: name

         # Only add Ollama if it's actually reachable (TCP check, 1s timeout).
         # Prevents Req.TransportError{reason: :econnrefused} on every provider failure.
         ollama_url = System.get_env("OLLAMA_URL") || "http://localhost:11434"
         ollama_uri = URI.parse(ollama_url)
         ollama_host = String.to_charlist(ollama_uri.host || "localhost")
         ollama_port = ollama_uri.port || 11434

         # If OLLAMA_API_KEY is set, assume Ollama Cloud is reachable (skip TCP check).
         # Otherwise, TCP-check local Ollama.
         ollama_reachable =
           if System.get_env("OLLAMA_API_KEY") do
             true
           else
             case :gen_tcp.connect(ollama_host, ollama_port, [], 1_000) do
               {:ok, sock} ->
                 :gen_tcp.close(sock)
                 true

               {:error, _} ->
                 false
             end
           end

         chain =
           if ollama_reachable do
             (configured ++ [:ollama]) |> Enum.uniq()
           else
             configured
           end

         Enum.reject(chain, &(&1 == default_provider))

       csv ->
         csv
         |> String.split(",", trim: true)
         |> Enum.map(&String.trim/1)
         |> Enum.map(fn name ->
           try do
             String.to_existing_atom(name)
           rescue
             ArgumentError -> nil
           end
         end)
         |> Enum.reject(&is_nil/1)
     end),

  # Plan mode (opt-in via OSA_PLAN_MODE=true)
  plan_mode_enabled: System.get_env("OSA_PLAN_MODE") == "true",

  # Extended thinking (Anthropic). Default ON.
  #
  # This used to default OFF, which meant every OSA user on Claude ran with
  # extended thinking disabled unless they knew to set an env var — on the
  # provider whose models are built around it. Reasoning is worth more than any
  # harness change we make (cline measured 68.5% vs 57.3% on Terminal-Bench 2.0
  # for glm-5.2 with and without it).
  #
  # The usual reason to default a capability off is that it can hurt. Checked,
  # and it does not here: enabling thinking RAISES the HTTP timeout (120s -> 600s,
  # anthropic.ex:101/271) rather than lowering it, and the Anthropic body carries
  # no `temperature` field, so the "temperature must be 1 with extended thinking"
  # 400 cannot fire. `Effort.fast_mode?/0` still suppresses it per turn.
  #
  # Set OSA_THINKING_ENABLED=false to restore the old behaviour.
  thinking_enabled: System.get_env("OSA_THINKING_ENABLED") != "false",

  # Escape hatch for the automatic (threshold-triggered) fold. The flag itself
  # already existed and defaulted on, readable only from app config -- so an
  # operator hitting a compaction loop had no way to stop it without editing a
  # config file inside an installed release. `ProactiveCompaction` reads this
  # key; `/compact` is unaffected and stays available.
  proactive_compaction_enabled: System.get_env("OSA_PROACTIVE_COMPACTION") != "false",

  # Ceiling on the window every compaction threshold is derived from. It exists
  # as a cost brake -- a 1M-context model that never compacts grows the prompt
  # quadratically -- but it applies to EVERY model above it, so a 500k model
  # compacts at ~167k instead of ~467k and loses two thirds of the window it is
  # being billed for. That is a cost/recalltradeoff only the operator can make,
  # and until now it was reachable only from application config, i.e. not at all
  # inside an installed release. Unset keeps the 200,000 default.

  # Default working directory for the agent (e.g. a project you want OSA to work on).
  # Set OSA_WORKING_DIR=~/Desktop/BOS to point OSA at the BOS codebase by default.
  working_dir:
    (case System.get_env("OSA_WORKING_DIR") do
       nil -> nil
       path -> Path.expand(path)
     end)

# ── Platform (multi-tenant PostgreSQL + AMQP) ────────────────────────
# These are optional — OSA works standalone without them.
# Set DATABASE_URL to enable Platform.Repo (PostgreSQL for users, tenants, OS instances).
# Set AMQP_URL to enable event publishing to Go workers.
# Set JWT_SECRET to share JWT signing key with the Go backend.

database_url = System.get_env("DATABASE_URL")

if database_url do
  config :optimal_system_agent, OptimalSystemAgent.Platform.Repo,
    url: database_url,
    pool_size: max(parse_int.(System.get_env("POOL_SIZE"), 10), 1)

  config :optimal_system_agent,
    ecto_repos: [OptimalSystemAgent.Store.Repo, OptimalSystemAgent.Platform.Repo]
end

config :optimal_system_agent,
  jwt_secret: System.get_env("JWT_SECRET"),
  platform_enabled: database_url != nil

# ── Custom / proxied provider base URLs ─────────────────────────────────────
# The onboarding "Custom Endpoint" flow stores the user's URL in
# OPENAI_BASE_URL, but nothing ever read it back: `:openai_url` stayed pinned to
# the config.exs default, so OSA sent the user's custom-endpoint API key to
# api.openai.com. That is a silent wrong-destination credential transmission,
# and it also meant the custom endpoint never actually worked. Applied last so
# it wins over the defaults set above.
# `openai_url_override` is OPENAI_BASE_URL, or the MIOSA AI Gateway URL when
# only the gateway is configured (see the platform-mode block above).
if openai_url_override do
  config :optimal_system_agent, openai_url: openai_url_override
end

# Recorded so request-time code can tell the gateway apart from api.openai.com
# (`Providers.MiosaGateway.routes_openai?/0`). The key is never stored here.
config :optimal_system_agent, miosa_ai_gateway_url: miosa_ai_gateway && miosa_ai_gateway.url

# ── Model env for providers with a compiled-in default model ─────────────
# config.exs gives these providers a `:<provider>_model`, and that key outranks
# `:default_model` everywhere a model is resolved (`Application` boot,
# `ConfiguredModel`, `Registry.resolved_default_model/1`). Nothing above set it
# from the environment, so OPENAI_MODEL and OSA_MODEL were silently ignored for
# them: a gateway run asking for an Ollama Cloud model still sent
# `gpt-5.6-terra`. The provider's own <PROVIDER>_MODEL wins; OSA_MODEL applies
# to the provider OSA actually selected; with neither, the compiled default
# stays.
nonblank_env = fn name ->
  case System.get_env(name) do
    value when is_binary(value) -> if String.trim(value) != "", do: String.trim(value)
    _ -> nil
  end
end

for {provider, env_var} <- [
      openai: "OPENAI_MODEL",
      anthropic: "ANTHROPIC_MODEL",
      openrouter: "OPENROUTER_MODEL",
      surplus: "SURPLUS_MODEL"
    ] do
  model =
    nonblank_env.(env_var) ||
      if(provider == default_provider, do: nonblank_env.("OSA_MODEL"))

  if model do
    config :optimal_system_agent, [{:"#{provider}_model", model}]
  end
end

# Symmetric support for an Anthropic-compatible gateway/proxy.
anthropic_base_url = System.get_env("ANTHROPIC_BASE_URL")

if is_binary(anthropic_base_url) and anthropic_base_url != "" do
  config :optimal_system_agent, anthropic_url: anthropic_base_url
end

# Same, for OpenRouter. `OpenAICompatProvider.resolve_credential/2` already
# reads `:openrouter_url`; nothing set it, so the only way to aim OSA at a
# logging proxy or a self-hosted gateway was to edit the compiled default.
# Needed to measure what we actually put on the wire.
openrouter_base_url = System.get_env("OPENROUTER_BASE_URL")

if is_binary(openrouter_base_url) and openrouter_base_url != "" do
  config :optimal_system_agent, openrouter_url: openrouter_base_url
end

surplus_base_url = System.get_env("SURPLUS_BASE_URL")

if is_binary(surplus_base_url) and surplus_base_url != "" do
  config :optimal_system_agent, surplus_url: surplus_base_url
end

# ── Compaction window ceiling ────────────────────────────────────────────
# `CompactionThresholds` derives every threshold from a ceiling that scales
# WITH the model (a share of its real window, floored at 200k), because a flat
# constant gave a 500k model and a 1M model the same live window — which is a
# property of neither. Setting this pins an absolute value for every model and
# disables the per-model share; at or above a model's real window it disables
# the clamp for that model entirely. Only set when the operator asks for it.
case System.get_env("OSA_CONTEXT_CEILING") do
  nil ->
    :ok

  raw ->
    case Integer.parse(raw) do
      {n, _} when n > 0 -> config :optimal_system_agent, compaction_context_ceiling: n
      _ -> :ok
    end
end

# The share of a model's window kept live before auto-compact fires. Bounds the
# quadratic input cost the same way a constant does, because it is < 1.
case System.get_env("OSA_CONTEXT_CEILING_SHARE") do
  nil ->
    :ok

  raw ->
    case Float.parse(raw) do
      {f, _} when f > 0.0 and f <= 1.0 ->
        config :optimal_system_agent, compaction_context_ceiling_share: f

      _ ->
        :ok
    end
end

# ── Subagent tuning knobs (Claude-Code-like defaults; all optional) ──────────
# Dial subagent budgets per-session without a code change. Unset = built-in
# defaults (turn caps 120/60/25, concurrency 24, no default USD cap).
if v = System.get_env("OSA_MAX_FLEET_AGENTS") do
  case Integer.parse(v) do
    {n, _} when n > 0 -> config :optimal_system_agent, max_fleet_agents: n
    _ -> :ok
  end
end

# Flat single-number global default USD cap for EVERY subagent tier. Acts as a
# global override of the per-tier defaults in `Tier.max_budget_usd/1`.
if v = System.get_env("OSA_SUBAGENT_MAX_BUDGET_USD") do
  case Float.parse(v) do
    {f, _} when f > 0.0 -> config :optimal_system_agent, subagent_default_budget_usd: f
    _ -> :ok
  end
end

# Per-tier default USD cap overrides (more specific than the flat knob above).
# Unset tiers keep their built-in default (elite $8 / specialist $4 / utility $1.50).
subagent_budget_overrides =
  [
    elite: "OSA_SUBAGENT_MAX_BUDGET_USD_ELITE",
    specialist: "OSA_SUBAGENT_MAX_BUDGET_USD_SPECIALIST",
    utility: "OSA_SUBAGENT_MAX_BUDGET_USD_UTILITY"
  ]
  |> Enum.reduce(%{}, fn {tier, var}, acc ->
    case System.get_env(var) do
      nil ->
        acc

      s ->
        case Float.parse(s) do
          {f, _} when f > 0.0 -> Map.put(acc, tier, f)
          _ -> acc
        end
    end
  end)

if map_size(subagent_budget_overrides) > 0 do
  config :optimal_system_agent, subagent_max_budget_usd: subagent_budget_overrides
end

# Per-turn tool-call ceiling for subagents (complements the USD budget: bounds
# tool round-trips WITHIN a single turn). Default 50; only affects subagents.
if v = System.get_env("OSA_SUBAGENT_MAX_TOOL_CALLS_PER_TURN") do
  case Integer.parse(v) do
    {n, _} when n > 0 -> config :optimal_system_agent, subagent_max_tool_calls_per_turn: n
    _ -> :ok
  end
end

# Upper bound on a single synchronous `task_wait` join — a bounded "converge
# window" (default 5 min) so one call never freezes the parent turn for an
# agent's whole lifetime. Re-arm burn (a model that re-waits on the same
# still-running agent) is closed separately by TaskWait.RewaitGuard.
if v = System.get_env("OSA_TASK_WAIT_MAX_MS") do
  case Integer.parse(v) do
    {n, _} when n > 0 -> config :optimal_system_agent, task_wait_max_ms: n
    _ -> :ok
  end
end

# Per-tool-result output cap (bytes) before a result enters the loop transcript.
# The single biggest lever on subagent context runaway: a fat pytest / file_read
# / bash dump injected whole is re-sent on EVERY later turn. Over the cap, the
# result keeps head+tail with the middle spilled to a temp file and referenced.
# Governs both the last cut (ToolExecutor) and the earlier offload
# (ToolResultStorage). Shipped default is the deliberate 16_384 (config.exs);
# raise it here per deployment. chars ≈ bytes for the mostly-ASCII output this
# bounds.
if v = System.get_env("OSA_TOOL_OUTPUT_MAX_CHARS") do
  case Integer.parse(v) do
    {n, _} when n > 0 -> config :optimal_system_agent, max_tool_output_bytes: n
    _ -> :ok
  end
end

# Opt-in switches, both off by default: tools that do not yet follow every
# permission rule (`script`, `exec_command`, `harness_delegate`), and desktop
# shortcuts that act without asking the model.
for {var, key} <- [
      {"OSA_EXPERIMENTAL_TOOLS", :experimental_tools_enabled},
      {"OSA_REFLEX", :reflex_fast_path_enabled}
    ],
    System.get_env(var) in ["1", "true", "yes", "on"] do
  config :optimal_system_agent, [{key, true}]
end

# Tool-output cap profile (SP-10): :compact (16 KB default), :balanced (24 KB),
# :generous (32 KB). Only takes effect when explicitly set; an explicit
# OSA_TOOL_OUTPUT_MAX_CHARS still wins when no profile is set.
if v = System.get_env("OSA_TOOL_OUTPUT_PROFILE") do
  case v |> String.trim() |> String.downcase() do
    p when p in ~w(compact balanced generous) ->
      config :optimal_system_agent, tool_output_profile: String.to_atom(p)

    _ ->
      :ok
  end
end

# Formerly-hardcoded output caps, now env-overridable (gap #1). Defaults live in
# config.exs (values unchanged); these only override when set.
for {var, key} <- [
      {"OSA_BASH_OUTPUT_MAX_BYTES", :bash_output_max_bytes},
      {"OSA_TERMINAL_OUTPUT_MAX_CHARS", :terminal_output_max_chars},
      {"OSA_SUMMARY_TOOL_OUTPUT_MAX_CHARS", :summary_tool_output_max_chars}
    ] do
  if v = System.get_env(var) do
    case Integer.parse(v) do
      {n, _} when n > 0 -> config :optimal_system_agent, [{key, n}]
      _ -> :ok
    end
  end
end

subagent_iter_overrides =
  [
    elite: "OSA_SUBAGENT_MAX_ITERS_ELITE",
    specialist: "OSA_SUBAGENT_MAX_ITERS_SPECIALIST",
    utility: "OSA_SUBAGENT_MAX_ITERS_UTILITY"
  ]
  |> Enum.reduce(%{}, fn {tier, var}, acc ->
    case System.get_env(var) do
      nil ->
        acc

      s ->
        case Integer.parse(s) do
          {n, _} when n > 0 -> Map.put(acc, tier, n)
          _ -> acc
        end
    end
  end)

if map_size(subagent_iter_overrides) > 0 do
  config :optimal_system_agent, subagent_max_iterations: subagent_iter_overrides
end
