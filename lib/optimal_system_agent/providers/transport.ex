defmodule OptimalSystemAgent.Providers.Transport do
  @moduledoc """
  Provider transport abstraction — SSE default, WebSocket scaffolding (SP-8 /
  Codex parity).

  Every OSA provider streams over HTTP/SSE today. Codex's Responses transport
  additionally supports a WebSocket with **preconnect**, **connection reuse**
  across turns, and **incremental continuation** (sending only new input items
  on an open response chain via `previous_response_id`), falling back to SSE on
  HTTP 426.

  This module is the clean seam for that:

    * `plan/2` resolves the effective transport for a provider + request. SSE
      is ALWAYS the default; WebSocket is only selected when it is explicitly
      enabled (`config :optimal_system_agent, provider_websocket_enabled: true`
      or `provider_transport: %{openai_responses: :websocket}`) AND the provider
      is WebSocket-capable. `:fallback` is always `:sse`.
    * `preconnect/2` / `acquire/2` / `release/2` implement a small ETS-backed
      connection pool keyed by `{provider, endpoint, auth_revision}`. A
      preconnected entry lets the first request reuse it; entries expire after
      `@preconnected_ttl_ms` (preconnected) or `@open_ttl_ms` (open).
    * `build_websocket_request/3` builds the WS request descriptor (ws:// URL,
      auth headers, JSON payload). `incremental_payload/3` implements the
      incremental-continuation shape: with `previous_response_id` in opts only
      the new messages are sent; without it the full history is sent.
    * `should_fallback?/1` recognises 426 / unsupported-upgrade errors so a
      caller drops to SSE.

  ## Why this is scaffolding, not a live WebSocket client

  The Responses WebSocket wire (`response.create` events, incremental item
  encoding, `ResponseInterrupt` frames) is provider-specific and has not been
  verified against a live endpoint from this tree. Shipping an unverified
  WebSocket path as the default would trade a working SSE transport for a
  guess. Instead: SSE stays the default and the only path the providers call
  today; the pool and request builder are testable and ready for a connector
  to be plugged in via `:transport_connector_fun` (or a future
  `Mint.WebSocket` implementation), with SSE fallback guaranteed.

  ## Config

      config :optimal_system_agent,
        provider_websocket_enabled: false,           # global opt-in
        provider_transport: %{openai_responses: :websocket},
        provider_transport_ttl_ms: 300_000,
        transport_connector_fun: nil                # fn descriptor -> {:ok, ref} | {:error, reason}
  """

  require Logger

  @table :osa_provider_transport
  @preconnected_ttl_ms 60_000
  @open_ttl_ms 300_000

  @ws_capable [:openai_responses, :openai_codex, :codex]

  @type mode :: :sse | :websocket
  @type descriptor :: %{
          provider: atom(),
          url: String.t(),
          headers: [{String.t(), String.t()}],
          payload: map()
        }

  # ── Capabilities / configuration ───────────────────────────────────────

  @doc "Providers whose wire supports a WebSocket transport."
  @spec websocket_capable() :: [atom()]
  def websocket_capable, do: @ws_capable

  @doc "True when `provider` has a WebSocket wire."
  @spec websocket_capable?(atom() | String.t() | nil) :: boolean()
  def websocket_capable?(provider) when is_binary(provider),
    do: websocket_capable?(safe_atom(provider))

  def websocket_capable?(provider) when is_atom(provider), do: provider in @ws_capable
  def websocket_capable?(_), do: false

  @doc "True when WebSocket transport is globally enabled by config."
  @spec websocket_enabled?() :: boolean()
  def websocket_enabled? do
    Application.get_env(:optimal_system_agent, :provider_websocket_enabled, false) == true
  end

  @doc """
  The requested transport for `provider`: explicit per-provider config first,
  then the global flag (for capable providers), else `:sse`.
  """
  @spec requested_mode(atom() | String.t()) :: mode()
  def requested_mode(provider) do
    configured =
      case Application.get_env(:optimal_system_agent, :provider_transport, %{}) do
        map when is_map(map) -> Map.get(map, provider)
        _ -> nil
      end

    cond do
      configured in [:websocket, "websocket"] -> :websocket
      configured in [:sse, "sse"] -> :sse
      websocket_enabled?() and websocket_capable?(provider) -> :websocket
      true -> :sse
    end
  end

  @doc """
  Resolve the transport plan for one request.

  Returns a map with `:transport` (`:websocket` only when enabled AND capable,
  otherwise `:sse`), `:fallback` (always `:sse`), `:preconnect?`,
  `:incremental?`, `:reuse_key`, and `:base_url`.
  """
  @spec plan(atom() | String.t(), keyword()) :: map()
  def plan(provider, opts \\ []) do
    provider = normalize_provider(provider)
    requested = requested_mode(provider)
    ws? = requested == :websocket and websocket_capable?(provider)

    %{
      provider: provider,
      requested: requested,
      transport: if(ws?, do: :websocket, else: :sse),
      fallback: :sse,
      preconnect?: ws? or (websocket_enabled?() and websocket_capable?(provider)),
      incremental?: ws?,
      reuse_key: reuse_key(provider, opts),
      base_url: base_url(provider, opts)
    }
  end

  # ── Connection pool (preconnect / reuse) ───────────────────────────────

  @doc """
  Preconnect for `provider`. With the WebSocket transport disabled this is a
  no-op returning `:disabled`; enabled it inserts (or refreshes) a pool entry
  so the first request can reuse it.

  If `:transport_connector_fun` is configured it is called with the request
  descriptor; its result is stored on the entry. Without one the entry is
  marked `:preconnected` (scaffolding — no socket is opened).
  """
  @spec preconnect(atom() | String.t(), keyword()) ::
          {:ok, term()} | :disabled | {:error, term()}
  def preconnect(provider, opts \\ []) do
    plan = plan(provider, opts)

    if plan.preconnect? do
      key = plan.reuse_key
      now = System.monotonic_time(:millisecond)
      ensure_table()

      existing = lookup(key)

      if live?(existing, now) do
        {:ok, key}
      else
        case connect(plan, opts) do
          {:ok, ref} ->
            put(key, %{
              state: :preconnected,
              ref: ref,
              provider: plan.provider,
              created_at: now,
              last_used_at: now
            })

            {:ok, key}

          {:error, reason} ->
            Logger.debug(
              "[transport] preconnect failed for #{inspect(plan.provider)}: #{inspect(reason)}"
            )

            {:error, reason}
        end
      end
    else
      :disabled
    end
  end

  @doc """
  Acquire a connection slot for a request. Returns `{:reuse, key}` when a live
  preconnected/open entry exists, else `{:new, key}` after inserting one.
  """
  @spec acquire(atom() | String.t(), keyword()) :: {:reuse, term()} | {:new, term()}
  def acquire(provider, opts \\ []) do
    plan = plan(provider, opts)
    key = plan.reuse_key
    now = System.monotonic_time(:millisecond)
    ensure_table()
    existing = lookup(key)

    if live?(existing, now) do
      put(key, %{existing | state: :open, last_used_at: now})
      {:reuse, key}
    else
      put(key, %{
        state: :open,
        ref: nil,
        provider: plan.provider,
        created_at: now,
        last_used_at: now
      })

      {:new, key}
    end
  end

  @doc "Mark a connection slot as recently used after a successful request."
  @spec release(atom() | String.t(), keyword()) :: :ok
  def release(provider, opts \\ []) do
    plan = plan(provider, opts)
    now = System.monotonic_time(:millisecond)
    ensure_table()

    case lookup(plan.reuse_key) do
      nil ->
        :ok

      entry ->
        put(plan.reuse_key, %{entry | state: :open, last_used_at: now})
        :ok
    end
  end

  @doc "Drop the pooled connection for `provider` (e.g. after a 426 or error)."
  @spec drop(atom() | String.t(), keyword()) :: :ok
  def drop(provider, opts \\ []) do
    key = plan(provider, opts).reuse_key
    if :ets.whereis(@table) != :undefined, do: :ets.delete(@table, {:conn, key})
    :ok
  rescue
    _ -> :ok
  end

  @doc "True when a live pooled connection exists for `provider`."
  @spec pooled?(atom() | String.t(), keyword()) :: boolean()
  def pooled?(provider, opts \\ []) do
    key = plan(provider, opts).reuse_key
    live?(lookup(key), System.monotonic_time(:millisecond))
  end

  @doc "Clear the pool (test seam)."
  @spec reset() :: :ok
  def reset do
    if :ets.whereis(@table) != :undefined, do: :ets.delete_all_objects(@table)
    :ok
  rescue
    _ -> :ok
  end

  # ── Request builder ────────────────────────────────────────────────────

  @doc """
  Build the WebSocket request descriptor for `provider` + `opts`.

  `opts` may carry `:messages` (full conversation), `:api_key` / `:auth`,
  `:model`, `:tools`, `:max_tokens`, `:previous_response_id`, and
  `:incremental_items` (the new items when continuing). The URL is the ws(s)
  form of the provider's base URL with the provider's streaming path.
  """
  @spec build_websocket_request(atom() | String.t(), keyword()) :: descriptor()
  def build_websocket_request(provider, opts \\ []) do
    provider = normalize_provider(provider)
    base = base_url(provider, opts)
    payload = incremental_payload(provider, opts)

    %{
      provider: provider,
      url: websocket_url(base, provider),
      headers: request_headers(provider, opts),
      payload: payload
    }
  end

  @doc """
  Incremental continuation payload (Codex `prepare_websocket_request` shape).

  With `:previous_response_id` set, only the NEW items are sent
  (`"previous_response_id"` + `"input"` from `:incremental_items` or the last
  user message). Without it the full conversation (`:messages`) is sent.
  """
  @spec incremental_payload(atom() | String.t(), keyword()) :: map()
  def incremental_payload(provider, opts) do
    provider = normalize_provider(provider)
    model = Keyword.get(opts, :model, "unknown")

    base = %{
      "model" => model,
      "stream" => true
    }

    base =
      case Keyword.get(opts, :tools) do
        tools when is_list(tools) and tools != [] -> Map.put(base, "tools", tools)
        _ -> base
      end

    base =
      case Keyword.get(opts, :max_tokens) do
        n when is_integer(n) and n > 0 -> Map.put(base, "max_output_tokens", n)
        _ -> base
      end

    case Keyword.get(opts, :previous_response_id) do
      prev
      when is_binary(prev) and prev != "" and
             provider in [:openai_responses, :openai_codex, :codex] ->
        new_items =
          case Keyword.get(opts, :incremental_items) do
            items when is_list(items) ->
              items

            _ ->
              case List.last(Keyword.get(opts, :messages, [])) do
                nil -> []
                msg -> [msg]
              end
          end

        base
        |> Map.put("previous_response_id", prev)
        |> Map.put("input", encode_items(new_items))

      _ ->
        Map.put(base, "input", encode_items(Keyword.get(opts, :messages, [])))
    end
  end

  @doc "True when a response/error should fall back to SSE."
  @spec should_fallback?(term()) :: boolean()
  def should_fallback?(426), do: true
  def should_fallback?({:http_error, 426, _}), do: true
  def should_fallback?({:websocket_unsupported, _}), do: true
  def should_fallback?(:websocket_unsupported), do: true
  def should_fallback?(_), do: false

  # ── Private ────────────────────────────────────────────────────────────

  defp connect(plan, opts) do
    case Application.get_env(:optimal_system_agent, :transport_connector_fun) do
      fun when is_function(fun, 1) ->
        descriptor = build_websocket_request(plan.provider, opts)

        try do
          fun.(descriptor)
        rescue
          e -> {:error, {:connector_exception, Exception.message(e)}}
        end

      fun when is_function(fun, 2) ->
        descriptor = build_websocket_request(plan.provider, opts)

        try do
          fun.(descriptor, plan)
        rescue
          e -> {:error, {:connector_exception, Exception.message(e)}}
        end

      _ ->
        # Scaffolding default: no real socket is opened.
        {:ok, nil}
    end
  end

  defp lookup(key) do
    if :ets.whereis(@table) == :undefined do
      nil
    else
      case :ets.lookup(@table, {:conn, key}) do
        [{_, entry}] -> entry
        _ -> nil
      end
    end
  rescue
    _ -> nil
  end

  defp put(key, entry) do
    ensure_table()
    :ets.insert(@table, {{:conn, key}, entry})
    prune()
    :ok
  rescue
    _ -> :ok
  end

  defp live?(nil, _now), do: false

  defp live?(%{state: state, last_used_at: last}, now) when state in [:preconnected, :open] do
    ttl = if state == :preconnected, do: @preconnected_ttl_ms, else: @open_ttl_ms
    age = now - last
    age >= 0 and age <= ttl
  end

  defp live?(_, _), do: false

  defp prune do
    if :ets.info(@table, :size) > 256 do
      now = System.monotonic_time(:millisecond)

      :ets.foldl(
        fn {{:conn, key}, entry}, _acc ->
          unless live?(entry, now), do: :ets.delete(@table, {:conn, key})
          :ok
        end,
        :ok,
        @table
      )
    end

    :ok
  rescue
    _ -> :ok
  end

  defp ensure_table do
    case :ets.whereis(@table) do
      :undefined ->
        try do
          :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
        rescue
          ArgumentError -> :ok
        end

      _ ->
        :ok
    end
  end

  defp reuse_key(provider, opts) do
    endpoint = base_url(provider, opts)
    auth_rev = auth_revision(opts)
    {normalize_provider(provider), endpoint, auth_rev}
  end

  # Auth revision is a hash — the key never carries a raw credential.
  defp auth_revision(opts) do
    cred =
      Keyword.get(opts, :api_key) || Keyword.get(opts, :auth) ||
        Application.get_env(
          :optimal_system_agent,
          :"#{Keyword.get(opts, :provider, :none)}_api_key"
        )

    case cred do
      c when is_binary(c) and c != "" -> :erlang.phash2(c)
      c when is_tuple(c) -> :erlang.phash2(c)
      _ -> 0
    end
  end

  defp base_url(provider, opts) do
    case Keyword.get(opts, :base_url) do
      u when is_binary(u) and u != "" ->
        u

      _ ->
        case provider do
          :openai_responses ->
            Application.get_env(:optimal_system_agent, :openai_responses_url) ||
              Application.get_env(
                :optimal_system_agent,
                :openai_base_url,
                "https://api.openai.com/v1"
              )

          :openai_codex ->
            Application.get_env(
              :optimal_system_agent,
              :codex_base_url,
              "https://chatgpt.com/backend-api/codex"
            )

          :openai ->
            Application.get_env(
              :optimal_system_agent,
              :openai_base_url,
              "https://api.openai.com/v1"
            )

          _ ->
            "https://api.openai.com/v1"
        end
    end
  end

  defp websocket_url(base, provider) do
    ws =
      base
      |> String.trim_trailing("/")
      |> String.replace_prefix("https://", "wss://")
      |> String.replace_prefix("http://", "ws://")

    path = if String.ends_with?(ws, "/responses"), do: ws, else: ws <> "/responses"
    _ = provider
    path
  end

  defp request_headers(provider, opts) do
    base = [{"content-type", "application/json"}]

    auth =
      case Keyword.get(opts, :api_key) || Keyword.get(opts, :auth) do
        key when is_binary(key) and key != "" -> [{"authorization", "Bearer #{key}"}]
        {:api_key, key} when is_binary(key) -> [{"authorization", "Bearer #{key}"}]
        _ -> []
      end

    extra = Keyword.get(opts, :headers, [])
    base ++ auth ++ extra ++ [{"x-osa-transport", to_string(provider)}]
  end

  defp encode_items(items) when is_list(items) do
    Enum.map(items, fn
      %{role: role, content: content} -> %{"role" => to_string(role), "content" => content}
      %{"role" => _} = item -> item
      other -> other
    end)
  end

  defp encode_items(_), do: []

  defp normalize_provider(provider) when is_binary(provider), do: safe_atom(provider)
  defp normalize_provider(provider), do: provider

  defp safe_atom(str) do
    String.to_existing_atom(str)
  rescue
    ArgumentError -> :unknown
  end
end
