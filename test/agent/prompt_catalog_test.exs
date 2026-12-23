defmodule OptimalSystemAgent.Agent.PromptCatalogTest do
  @moduledoc """
  Model-owned prompt/config catalog with ETag refresh and disk cache fallback.
  All HTTP is injected — no network in tests.
  """
  use ExUnit.Case, async: false

  alias OptimalSystemAgent.Agent.{Context, PromptCatalog}
  alias OptimalSystemAgent.Agent.Loop.CompactionThresholds
  alias OptimalSystemAgent.Providers.OpenAICompat

  setup do
    cache_path =
      Path.join(System.tmp_dir!(), "osa_catalog_#{System.unique_integer([:positive])}.json")

    keys = [
      :prompt_catalog_enabled,
      :prompt_catalog_url,
      :prompt_catalog_cache_path,
      :prompt_catalog_http_fun,
      :prompt_catalog_ttl_ms
    ]

    prev = Enum.map(keys, &{&1, Application.get_env(:optimal_system_agent, &1)})

    Application.put_env(:optimal_system_agent, :prompt_catalog_cache_path, cache_path)
    PromptCatalog.reset()

    on_exit(fn ->
      Enum.each(prev, fn
        {k, nil} -> Application.delete_env(:optimal_system_agent, k)
        {k, v} -> Application.put_env(:optimal_system_agent, k, v)
      end)

      PromptCatalog.reset()
      File.rm(cache_path)
    end)

    {:ok, cache_path: cache_path}
  end

  defp enable!(url \\ "https://catalog.example/prompt.json") do
    Application.put_env(:optimal_system_agent, :prompt_catalog_enabled, true)
    Application.put_env(:optimal_system_agent, :prompt_catalog_url, url)
  end

  defp catalog_body do
    Jason.encode!(%{
      "prompts" => %{"static_base" => "REMOTE STATIC BASE"},
      "tool_descriptions" => %{"shell_execute" => "REMOTE SHELL DESCRIPTION"},
      "compaction" => %{"compact_at_share" => 0.8}
    })
  end

  test "disabled by default: no network, compiled defaults returned" do
    test_pid = self()

    Application.put_env(:optimal_system_agent, :prompt_catalog_http_fun, fn _url, _headers ->
      send(test_pid, :http_called)
      {:ok, %{status: 200, body: catalog_body()}}
    end)

    refute PromptCatalog.enabled?()
    assert PromptCatalog.overrides() == %{}
    assert PromptCatalog.prompt(:static_base, "DEFAULT") == "DEFAULT"
    assert PromptCatalog.tool_description("shell_execute", "DEFAULT") == "DEFAULT"
    assert PromptCatalog.compaction_override(:compact_at_share) == nil
    assert PromptCatalog.refresh() == {:ok, :disabled}
    refute_received :http_called
  end

  test "200 response installs overrides, records the ETag, and persists the cache", %{
    cache_path: cache_path
  } do
    enable!()

    Application.put_env(:optimal_system_agent, :prompt_catalog_http_fun, fn url, headers ->
      assert url == "https://catalog.example/prompt.json"
      assert headers == []
      {:ok, %{status: 200, body: catalog_body(), headers: %{"ETag" => "\"v1\""}}}
    end)

    assert {:ok, :updated} = PromptCatalog.refresh()
    assert PromptCatalog.etag() == "\"v1\""
    assert PromptCatalog.prompt(:static_base, "DEFAULT") == "REMOTE STATIC BASE"
    assert PromptCatalog.tool_description(:shell_execute, "DEFAULT") == "REMOTE SHELL DESCRIPTION"
    assert PromptCatalog.compaction_override(:compact_at_share) == 0.8
    assert PromptCatalog.fetched_at() != nil

    cached = cache_path |> File.read!() |> Jason.decode!()
    assert cached["etag"] == "\"v1\""
    assert cached["overrides"]["tool_descriptions"]["shell_execute"] == "REMOTE SHELL DESCRIPTION"
  end

  test "a conditional refresh sends If-None-Match and handles 304" do
    enable!()
    test_pid = self()

    Application.put_env(:optimal_system_agent, :prompt_catalog_http_fun, fn _url, headers ->
      send(test_pid, {:headers, headers})

      case headers do
        [{"if-none-match", "\"v1\""}] ->
          {:ok, %{status: 304, body: "", headers: %{}}}

        _ ->
          {:ok, %{status: 200, body: catalog_body(), headers: %{"etag" => "\"v1\""}}}
      end
    end)

    assert {:ok, :updated} = PromptCatalog.refresh()
    assert_received {:headers, []}

    assert {:ok, :not_modified} = PromptCatalog.refresh()
    assert_received {:headers, [{"if-none-match", "\"v1\""}]}
    assert PromptCatalog.prompt(:static_base, "DEFAULT") == "REMOTE STATIC BASE"
  end

  test "failures keep the current overrides and fall back gracefully" do
    enable!()

    Application.put_env(:optimal_system_agent, :prompt_catalog_http_fun, fn _url, _headers ->
      {:ok, %{status: 200, body: catalog_body(), headers: %{"etag" => "\"v1\""}}}
    end)

    assert {:ok, :updated} = PromptCatalog.refresh()

    Application.put_env(:optimal_system_agent, :prompt_catalog_http_fun, fn _url, _headers ->
      {:error, :timeout}
    end)

    assert {:error, :timeout} = PromptCatalog.refresh()
    assert PromptCatalog.prompt(:static_base, "DEFAULT") == "REMOTE STATIC BASE"

    Application.put_env(:optimal_system_agent, :prompt_catalog_http_fun, fn _url, _headers ->
      {:ok, %{status: 500, body: "boom"}}
    end)

    assert {:error, {:http, 500}} = PromptCatalog.refresh()
    assert PromptCatalog.prompt(:static_base, "DEFAULT") == "REMOTE STATIC BASE"

    Application.put_env(:optimal_system_agent, :prompt_catalog_http_fun, fn _url, _headers ->
      {:ok, %{status: 200, body: "not json"}}
    end)

    assert {:error, {:invalid_json, _}} = PromptCatalog.refresh()
    assert PromptCatalog.prompt(:static_base, "DEFAULT") == "REMOTE STATIC BASE"
  end

  test "disk cache is loaded on cold start without a network call" do
    enable!()

    Application.put_env(:optimal_system_agent, :prompt_catalog_http_fun, fn _url, _headers ->
      {:ok, %{status: 200, body: catalog_body(), headers: %{"etag" => "\"v1\""}}}
    end)

    assert {:ok, :updated} = PromptCatalog.refresh()

    # Simulate a process restart: drop in-memory state, keep the disk cache.
    PromptCatalog.reset()

    Application.put_env(:optimal_system_agent, :prompt_catalog_http_fun, fn _url, _headers ->
      flunk("refresh must not be needed to read the disk cache")
    end)

    assert PromptCatalog.prompt(:static_base, "DEFAULT") == "REMOTE STATIC BASE"
    assert PromptCatalog.etag() == "\"v1\""
  end

  describe "wiring into compiled defaults" do
    test "compaction threshold override changes compact_at" do
      assert CompactionThresholds.compact_at(200_000) == 167_000

      enable!()

      Application.put_env(:optimal_system_agent, :prompt_catalog_http_fun, fn _url, _headers ->
        {:ok, %{status: 200, body: catalog_body(), headers: %{"etag" => "\"v1\""}}}
      end)

      assert {:ok, :updated} = PromptCatalog.refresh()
      assert CompactionThresholds.compact_at(200_000) == 160_000
    end

    test "tool description override reaches the provider schema" do
      enable!()

      PromptCatalog.store(%{
        etag: nil,
        overrides: %{"tool_descriptions" => %{"shell_execute" => "OVERRIDDEN"}},
        fetched_at: 0,
        source: :test
      })

      formatted =
        OpenAICompat.format_tools([
          %{name: "shell_execute", description: "compiled description", parameters: %{}}
        ])

      assert get_in(formatted, [Access.at(0), "function", "description"]) == "OVERRIDDEN"
    end

    test "static-base prompt override reaches Context.build" do
      enable!()

      PromptCatalog.store(%{
        etag: nil,
        overrides: %{"prompts" => %{"static_base" => "CATALOG BASE TEXT"}},
        fetched_at: 0,
        source: :test
      })

      state = %{
        session_id: "catalog-#{System.unique_integer([:positive])}",
        channel: :cli,
        messages: [%{role: "user", content: "hi"}],
        plan_mode: false,
        working_dir: "/tmp",
        provider: :anthropic,
        model: "claude-sonnet-4-6"
      }

      %{messages: [system | _]} = Context.build(state)

      text =
        case system.content do
          blocks when is_list(blocks) ->
            Enum.map_join(blocks, "", fn b -> b[:text] || b["text"] || "" end)

          bin when is_binary(bin) ->
            bin
        end

      assert text =~ "CATALOG BASE TEXT"
    end
  end
end
