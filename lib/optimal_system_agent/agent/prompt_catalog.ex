defmodule OptimalSystemAgent.Agent.PromptCatalog do
  @moduledoc """
  Model-owned prompt/config catalog with ETag refresh (Codex `models-manager`
  parity).

  Holds prompt text, tool-description, and compaction-threshold overrides that
  can be tuned from a URL without shipping a new OSA release. The compiled
  defaults remain the fallback at every layer:

    * **Opt-in.** Nothing is fetched or applied unless
      `config :optimal_system_agent, prompt_catalog_enabled: true` (and
      `prompt_catalog_url` is set). With the flag off, every accessor returns
      the caller's compiled default and no network or disk I/O happens — so
      tests and offline installs are unaffected.
    * **ETag.** `refresh/0` sends `If-None-Match: <etag>`; a `304` keeps the
      current overrides and only bumps the timestamp; a `200` replaces them
      and persists the cache atomically to disk.
    * **Disk cache.** Overrides + ETag are cached at
      `:prompt_catalog_cache_path` (default `~/.osa/prompt_catalog.json`) and
      loaded on first use after a restart, so a network failure falls back to
      the last good catalog and then to compiled defaults.
    * **No network in tests.** Inject the HTTP call with
      `:prompt_catalog_http_fun` (`fn url, headers -> {:ok, %{status, body,
      headers}} | {:error, reason} end`).

  Catalog JSON shape:

      {
        "prompts": { "static_base": "..." },
        "tool_descriptions": { "shell_execute": "..." },
        "compaction": { "compact_at_share": 0.8 }
      }

  All keys are optional; unknown keys are ignored.
  """

  require Logger

  alias OptimalSystemAgent.ConfigFile

  @table :osa_prompt_catalog
  @default_ttl_ms 5 * 60_000
  @default_timeout_ms 5_000

  @type overrides :: %{
          optional(String.t()) => term()
        }

  # ── Config ─────────────────────────────────────────────────────────────

  @doc "True when the catalog is enabled (opt-in; default false)."
  @spec enabled?() :: boolean()
  def enabled? do
    Application.get_env(:optimal_system_agent, :prompt_catalog_enabled, false) == true
  end

  @doc "The configured catalog URL, or nil."
  @spec url() :: String.t() | nil
  def url do
    case Application.get_env(:optimal_system_agent, :prompt_catalog_url) do
      u when is_binary(u) and u != "" -> u
      _ -> nil
    end
  end

  @doc "Disk cache path."
  @spec cache_path() :: String.t()
  def cache_path do
    Application.get_env(:optimal_system_agent, :prompt_catalog_cache_path) ||
      Path.join(ConfigFile.config_dir(), "prompt_catalog.json")
  end

  @doc "Refresh TTL in milliseconds."
  @spec ttl_ms() :: non_neg_integer()
  def ttl_ms do
    case Application.get_env(:optimal_system_agent, :prompt_catalog_ttl_ms, @default_ttl_ms) do
      n when is_integer(n) and n >= 0 -> n
      _ -> @default_ttl_ms
    end
  end

  # ── Public read API ────────────────────────────────────────────────────

  @doc """
  The active overrides map (`%{"prompts" => ..., "tool_descriptions" => ...,
  "compaction" => ...}`). Empty when the catalog is disabled.
  """
  @spec overrides() :: map()
  def overrides do
    if enabled?(), do: Map.get(current(), :overrides, %{}), else: %{}
  end

  @doc "Prompt override for `name`, or `default`."
  @spec prompt(atom() | String.t(), String.t()) :: String.t()
  def prompt(name, default) do
    case lookup("prompts", name) do
      text when is_binary(text) and text != "" -> text
      _ -> default
    end
  end

  @doc "Tool-description override for `tool_name`, or `default`."
  @spec tool_description(atom() | String.t(), String.t()) :: String.t()
  def tool_description(tool_name, default) do
    case lookup("tool_descriptions", tool_name) do
      text when is_binary(text) and text != "" -> text
      _ -> default
    end
  end

  @doc "A single compaction threshold override, or nil."
  @spec compaction_override(atom() | String.t()) :: number() | nil
  def compaction_override(key) do
    case lookup("compaction", key) do
      n when is_number(n) -> n
      _ -> nil
    end
  end

  @doc "All compaction overrides as a map (string keys)."
  @spec compaction_overrides() :: map()
  def compaction_overrides do
    case Map.get(overrides(), "compaction") do
      map when is_map(map) -> map
      _ -> %{}
    end
  end

  @doc "Current ETag, or nil."
  @spec etag() :: String.t() | nil
  def etag, do: Map.get(current(), :etag)

  @doc "When the catalog was last successfully refreshed (monotonic ms), or nil."
  @spec fetched_at() :: integer() | nil
  def fetched_at, do: Map.get(current(), :fetched_at)

  # ── Refresh ────────────────────────────────────────────────────────────

  @doc """
  Fetch the catalog with an ETag conditional request.

  Returns `{:ok, :disabled | :no_url | :not_modified | :updated}` or
  `{:error, reason}` (current overrides are kept on any failure). Never raises.
  """
  @spec refresh() :: {:ok, atom()} | {:error, term()}
  def refresh do
    cond do
      not enabled?() ->
        {:ok, :disabled}

      url() == nil ->
        {:ok, :no_url}

      true ->
        do_refresh(url(), etag())
    end
  rescue
    e -> {:error, {:exception, Exception.message(e)}}
  end

  @doc """
  Refresh in the background when the catalog is enabled and older than
  `ttl_ms/0`. Fire-and-forget; a no-op when disabled or fresh.
  """
  @spec maybe_refresh_async() :: :ok
  def maybe_refresh_async do
    if enabled?() and url() != nil and stale?() do
      stamp_attempt()

      run = fn ->
        _ = refresh()
        :ok
      end

      case Process.whereis(OptimalSystemAgent.TaskSupervisor) do
        pid when is_pid(pid) ->
          Task.Supervisor.start_child(OptimalSystemAgent.TaskSupervisor, run)

        _ ->
          spawn(run)
      end
    end

    :ok
  rescue
    _ -> :ok
  end

  defp stale? do
    now = System.monotonic_time(:millisecond)

    case fetched_at() do
      at when is_integer(at) ->
        age = now - at
        # A disk-cached timestamp from a previous VM has a different monotonic
        # base; a negative age means it cannot be trusted as fresh.
        age < 0 or age > ttl_ms()

      _ ->
        true
    end
  end

  defp stamp_attempt do
    ensure_table()
    :ets.insert(@table, {:last_attempt, System.monotonic_time(:millisecond)})
  end

  defp do_refresh(url, current_etag) do
    headers =
      if is_binary(current_etag) and current_etag != "",
        do: [{"if-none-match", current_etag}],
        else: []

    case http_get(url, headers) do
      {:ok, %{status: 304}} ->
        store(%{current() | fetched_at: System.monotonic_time(:millisecond)})
        {:ok, :not_modified}

      {:ok, %{status: 200, body: body} = resp} ->
        with {:ok, decoded} <- decode_body(body),
             {:ok, overrides} <- normalize_overrides(decoded) do
          new_etag = response_etag(resp) || Map.get(decoded, "etag") || current_etag

          state = %{
            etag: new_etag,
            overrides: overrides,
            fetched_at: System.monotonic_time(:millisecond),
            source: :remote
          }

          store(state)
          persist(state)
          {:ok, :updated}
        else
          {:error, reason} -> {:error, reason}
        end

      {:ok, %{status: status}} ->
        {:error, {:http, status}}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    e -> {:error, {:exception, Exception.message(e)}}
  end

  defp http_get(url, headers) do
    case Application.get_env(:optimal_system_agent, :prompt_catalog_http_fun) do
      fun when is_function(fun, 2) ->
        fun.(url, headers)

      _ ->
        timeout =
          Application.get_env(
            :optimal_system_agent,
            :prompt_catalog_timeout_ms,
            @default_timeout_ms
          )

        case Req.get(url, headers: headers, receive_timeout: timeout, retry: false) do
          {:ok, %Req.Response{status: status, body: body, headers: resp_headers}} ->
            {:ok, %{status: status, body: body, headers: resp_headers}}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  defp decode_body(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, map} when is_map(map) -> {:ok, map}
      {:ok, _other} -> {:error, :invalid_catalog}
      {:error, reason} -> {:error, {:invalid_json, reason}}
    end
  end

  defp decode_body(body) when is_map(body), do: {:ok, body}
  defp decode_body(_), do: {:error, :invalid_catalog}

  defp normalize_overrides(map) when is_map(map) do
    prompts = string_map(Map.get(map, "prompts") || Map.get(map, :prompts))
    tools = string_map(Map.get(map, "tool_descriptions") || Map.get(map, :tool_descriptions))
    compaction = string_map(Map.get(map, "compaction") || Map.get(map, :compaction))

    {:ok, %{"prompts" => prompts, "tool_descriptions" => tools, "compaction" => compaction}}
  end

  defp normalize_overrides(_), do: {:error, :invalid_catalog}

  defp string_map(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {to_string(k), v} end)
  end

  defp string_map(_), do: %{}

  defp response_etag(%{headers: headers}) when is_map(headers) do
    Enum.find_value(headers, fn {k, v} ->
      if String.downcase(to_string(k)) == "etag", do: List.first(List.wrap(v))
    end)
  end

  defp response_etag(%{headers: headers}) when is_list(headers) do
    Enum.find_value(headers, fn
      {k, v} -> if String.downcase(to_string(k)) == "etag", do: v
      _ -> nil
    end)
  end

  defp response_etag(_), do: nil

  # ── Disk cache ─────────────────────────────────────────────────────────

  defp persist(state) do
    payload =
      Jason.encode!(%{
        "etag" => state.etag,
        "fetched_at" => state.fetched_at,
        "overrides" => state.overrides
      })

    path = cache_path()
    File.mkdir_p!(Path.dirname(path))
    tmp = path <> ".tmp"

    with :ok <- File.write(tmp, payload),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      other ->
        _ = File.rm(tmp)
        Logger.debug("[prompt_catalog] could not persist cache: #{inspect(other)}")
        :ok
    end
  rescue
    _ -> :ok
  end

  defp load_disk_cache do
    with true <- enabled?(),
         {:ok, body} <- File.read(cache_path()),
         {:ok, decoded} when is_map(decoded) <- Jason.decode(body),
         {:ok, overrides} <- normalize_overrides(Map.get(decoded, "overrides") || decoded) do
      %{
        etag: Map.get(decoded, "etag"),
        overrides: overrides,
        fetched_at: Map.get(decoded, "fetched_at"),
        source: :disk
      }
    else
      _ ->
        %{etag: nil, overrides: %{}, fetched_at: nil, source: :default}
    end
  rescue
    _ -> %{etag: nil, overrides: %{}, fetched_at: nil, source: :default}
  end

  # ── State ──────────────────────────────────────────────────────────────

  @doc false
  def current do
    ensure_table()

    case :ets.lookup(@table, :current) do
      [{:current, state}] ->
        state

      _ ->
        state = load_disk_cache()
        :ets.insert(@table, {:current, state})
        state
    end
  rescue
    _ -> %{etag: nil, overrides: %{}, fetched_at: nil, source: :default}
  end

  @doc false
  def store(state) when is_map(state) do
    ensure_table()
    :ets.insert(@table, {:current, state})
    :ok
  rescue
    _ -> :ok
  end

  @doc "Clear in-memory catalog state (test seam; does not touch the disk cache)."
  @spec reset() :: :ok
  def reset do
    if :ets.whereis(@table) != :undefined do
      :ets.delete_all_objects(@table)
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

  defp lookup(section, key) do
    case Map.get(overrides(), section) do
      map when is_map(map) -> Map.get(map, to_string(key))
      _ -> nil
    end
  end
end
