defmodule OptimalSystemAgent.Providers.FireworksNexusAutoTest do
  @moduledoc """
  Fireworks' Nexus Auto (`auto`) is one model id that routes each turn across
  Fireworks' open models AND the closed Anthropic/OpenAI models behind it — but
  it only sees a provider credential that arrives on THIS request. An
  account-level Provider Key is the other route, and this code has no way to
  provision one, so the request header is the supported path.

  Two defects are cheap to reintroduce and invisible at the call site:

    * `auto` offered but not ROUTABLE. `Registry.provider_for_model/1` resolves
      an id by substring and prefix rules built for concrete model names, so a
      bare word like `auto` is exactly the shape that can silently fail to match
      and send the user to the wrong provider.
    * provider keys attached in a way that CLOBBERS a provider's own
      `extra_headers`. OpenRouter already sets its own, and `build_headers/2`
      merges a single keyword list — an injected list that replaces rather than
      prepends turns a working provider into a 401.
  """
  use ExUnit.Case, async: false

  alias OptimalSystemAgent.Providers.OpenAICompatProvider
  alias OptimalSystemAgent.Providers.Registry

  @port_base 23_600
  @provider_keys ~w(ANTHROPIC_API_KEY OPENAI_API_KEY)

  setup do
    prev = Map.new(@provider_keys, fn k -> {k, System.get_env(k)} end)
    app_prev = Application.fetch_env(:optimal_system_agent, :fireworks_url)

    on_exit(fn ->
      Enum.each(prev, fn
        {k, nil} -> System.delete_env(k)
        {k, v} -> System.put_env(k, v)
      end)

      case app_prev do
        {:ok, v} -> Application.put_env(:optimal_system_agent, :fireworks_url, v)
        :error -> Application.delete_env(:optimal_system_agent, :fireworks_url)
      end
    end)

    Enum.each(@provider_keys, &System.delete_env/1)
    :ok
  end

  describe "auto is offered" do
    test "fireworks advertises the auto router alongside its pinned models" do
      offered = OpenAICompatProvider.available_models(:fireworks)

      assert "auto" in offered,
             "Nexus Auto must be selectable — it is the only id that reaches every " <>
               "model the key is entitled to. Offered: #{inspect(offered)}"
    end

    test "auto is selectable — the model gate accepts it, not just the catalog" do
      assert Registry.known_model?(:fireworks, "auto"),
             "`/model auto` is rejected as an unknown model when the gate only trusts " <>
               "the catalog snapshot, which carries one Fireworks id"
    end

    test "the curated fallback is selectable, so an offline picker still works" do
      assert Registry.known_model?(:fireworks, "accounts/fireworks/models/kimi-k3"),
             "with no cache read yet, the gate must fall back to the published list"
    end

    test "the gate follows the cache, so an account-only model is selectable" do
      # A model this build never hardcoded must still be usable once the
      # account's catalog has been read. Seeded directly to stay hermetic.
      :persistent_term.put({OptimalSystemAgent.Providers.FireworksModels, :ids}, [
        "auto",
        "accounts/fireworks/models/account-only-preview"
      ])

      on_exit(fn -> OptimalSystemAgent.Providers.FireworksModels.forget() end)

      assert Registry.known_model?(
               :fireworks,
               "accounts/fireworks/models/account-only-preview"
             )
    end

    test "auto is not hijacked from another provider that routes on the same id" do
      refute Registry.known_model?(:openai, "auto"),
             "`auto` is Copilot CLI's own router id; the new branch must not make it " <>
               "look like an OpenAI model"
    end

    test "auto dials the fireworks base url" do
      assert OpenAICompatProvider.base_url(:fireworks) =~ "api.fireworks.ai"
    end

    test "auto is the default — a pinned default breaks for any account without it" do
      assert OpenAICompatProvider.default_model(:fireworks) == "auto"
    end
  end

  describe "provider key passthrough" do
    test "a fireworks request carries the anthropic and openai keys as headers" do
      System.put_env("ANTHROPIC_API_KEY", "sk-ant-passthrough")
      System.put_env("OPENAI_API_KEY", "sk-openai-passthrough")

      headers = request_headers!()

      assert headers["x-anthropic-api-key"] == "sk-ant-passthrough",
             "auto cannot reach Claude models without the anthropic key on the request"

      assert headers["x-openai-api-key"] == "sk-openai-passthrough",
             "auto cannot reach OpenAI models without the openai key on the request"
    end

    test "the fireworks key itself still authenticates as the bearer token" do
      System.put_env("ANTHROPIC_API_KEY", "sk-ant-passthrough")

      headers = request_headers!()

      assert headers["authorization"] =~ "Bearer",
             "the Fireworks key bills the turn; it must stay in Authorization"

      refute headers["authorization"] =~ "sk-ant-passthrough",
             "the anthropic key must never be used as the Fireworks credential"
    end

    test "no provider keys means no provider headers — auto stays on open models" do
      headers = request_headers!()

      refute Map.has_key?(headers, "x-anthropic-api-key")
      refute Map.has_key?(headers, "x-openai-api-key")
    end

    test "only the provider keys that are actually set are sent" do
      System.put_env("ANTHROPIC_API_KEY", "sk-ant-only")

      headers = request_headers!()

      assert headers["x-anthropic-api-key"] == "sk-ant-only"
      refute Map.has_key?(headers, "x-openai-api-key")
    end
  end

  # ---------------------------------------------------------------------------
  # A real request through a local stub, so the assertion is on wire headers
  # rather than on a private function's return value.
  # ---------------------------------------------------------------------------

  defp request_headers! do
    {_server, _port, collector} = start_stub(0)

    _ =
      OpenAICompatProvider.chat(
        :fireworks,
        [%{"role" => "user", "content" => "ping"}],
        model: "auto"
      )

    headers =
      collector
      |> Agent.get(& &1)
      |> Enum.find_value(fn
        {:headers, h} -> h
        _ -> nil
      end)

    assert headers, "no request reached the stub — the fireworks path never dialled the url"
    headers
  end

  defp start_stub(attempt) when attempt > 20 do
    flunk("could not bind a stub HTTP port after 20 attempts")
  end

  defp start_stub(attempt) do
    port = @port_base + attempt

    case :gen_tcp.listen(port, [:binary, ip: {127, 0, 0, 1}, reuseaddr: true]) do
      {:ok, probe} ->
        :ok = :gen_tcp.close(probe)
        {:ok, collector} = Agent.start_link(fn -> [] end)

        {:ok, server} =
          Bandit.start_link(
            plug: {__MODULE__.StubPlug, collector},
            ip: {127, 0, 0, 1},
            port: port,
            startup_log: false
          )

        Application.put_env(:optimal_system_agent, :fireworks_url, "http://127.0.0.1:#{port}/v1")
        Application.put_env(:optimal_system_agent, :fireworks_api_key, "fw_test_key")

        # Both processes are linked to the test process and die with it, so
        # teardown has to tolerate them already being gone.
        on_exit(fn ->
          if Process.alive?(collector), do: Agent.stop(collector)
        end)

        {server, port, collector}

      {:error, _} ->
        start_stub(attempt + 1)
    end
  end

  defmodule StubPlug do
    @moduledoc false
    import Plug.Conn

    def init(state), do: state

    def call(conn, collector) do
      {:ok, _raw, conn} = read_body(conn)
      Agent.update(collector, &[{:headers, lower(conn.req_headers)} | &1])

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(
        200,
        Jason.encode!(%{
          "id" => "chatcmpl-stub",
          "object" => "chat.completion",
          "model" => "accounts/fireworks/models/kimi-k2p7-code",
          "choices" => [
            %{
              "index" => 0,
              "message" => %{"role" => "assistant", "content" => "pong"},
              "finish_reason" => "stop"
            }
          ],
          "usage" => %{"prompt_tokens" => 1, "completion_tokens" => 1, "total_tokens" => 2}
        })
      )
    end

    defp lower(headers), do: Map.new(headers, fn {k, v} -> {String.downcase(k), v} end)
  end
end
