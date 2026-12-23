defmodule OptimalSystemAgent.Providers.FireworksHeaderMergeTest do
  @moduledoc """
  Provider-key injection must not cost a provider its own headers.

  `OpenAICompat.build_headers/2` merges ONE `extra_headers` list, and providers
  already use it for their own headers (OpenRouter sends `HTTP-Referer` and
  `X-Title` there). The Fireworks Nexus Auto passthrough injects the Anthropic
  and OpenAI keys into that same list, so two things have to hold:

    1. The injected keys actually reach the wire. Asserted end to end, through
       `chat/3` against a local stub, rather than by calling a helper directly —
       a helper returning the right list proves nothing about the request that
       leaves the process.
    2. When a list is already present, the keys are PREPENDED to it. Replacing
       it would silently drop another provider's routing headers and turn a
       working provider into a refused request.

  (2) cannot be driven end to end today: Fireworks is the only provider that
  receives these keys, and its config carries no `extra_headers` of its own. So
  it is asserted against `build_headers/2` — the public function the real path
  calls — with the exact keyword list shape the pipeline produces.
  """
  use ExUnit.Case, async: false

  alias OptimalSystemAgent.Providers.{FireworksModels, OpenAICompat, OpenAICompatProvider}

  @port_base 23_700
  @provider_keys ~w(ANTHROPIC_API_KEY OPENAI_API_KEY)

  setup do
    prev = Map.new(@provider_keys, fn k -> {k, System.get_env(k)} end)
    app_prev = Application.fetch_env(:optimal_system_agent, :fireworks_url)
    api_prev = Application.fetch_env(:optimal_system_agent, :fireworks_api_key)

    on_exit(fn ->
      Enum.each(prev, fn
        {k, nil} -> System.delete_env(k)
        {k, v} -> System.put_env(k, v)
      end)

      restore(:fireworks_url, app_prev)
      restore(:fireworks_api_key, api_prev)
    end)

    Enum.each(@provider_keys, &System.delete_env/1)
    FireworksModels.forget()
    :ok
  end

  defp restore(key, {:ok, v}), do: Application.put_env(:optimal_system_agent, key, v)

  defp restore(key, :error) do
    Application.delete_env(:optimal_system_agent, key)
  end

  describe "provider keys on the wire" do
    test "both provider keys reach a real request alongside the bearer token" do
      System.put_env("ANTHROPIC_API_KEY", "sk-ant-merge")
      System.put_env("OPENAI_API_KEY", "sk-openai-merge")

      headers = wire_headers!()

      assert headers["x-anthropic-api-key"] == "sk-ant-merge"
      assert headers["x-openai-api-key"] == "sk-openai-merge"
      assert headers["authorization"] == "Bearer fw_test_key"
    end

    test "the bearer token is never replaced by an injected provider key" do
      System.put_env("ANTHROPIC_API_KEY", "sk-ant-merge")

      headers = wire_headers!()

      refute headers["authorization"] =~ "sk-ant-merge",
             "the Fireworks key bills the turn; it must stay the credential"
    end
  end

  describe "merging with a provider's existing headers" do
    test "an injected key is prepended to the provider's own headers, never replacing them" do
      ours = [{"x-anthropic-api-key", "sk-ant-merge"}]

      headers =
        OpenAICompat.build_headers("fw_key", extra_headers: ours ++ [{"x-own-header", "kept"}])

      names = Enum.map(headers, fn {k, _} -> String.downcase(k) end)

      assert "x-anthropic-api-key" in names, "the provider key must reach the request"

      assert "x-own-header" in names,
             "the provider's own extra header was DROPPED — injecting provider keys " <>
               "replaced the list instead of merging with it"

      assert List.last(headers) == {"x-own-header", "kept"},
             "the provider's own header should keep its position after the injected keys"
    end

    test "with no provider keys set, a provider's own headers are untouched" do
      headers = OpenAICompat.build_headers("fw_key", extra_headers: [{"x-own-header", "kept"}])

      names = Enum.map(headers, fn {k, _} -> String.downcase(k) end)

      assert "x-own-header" in names
      refute "x-anthropic-api-key" in names
      refute "x-openai-api-key" in names
    end
  end

  # ---------------------------------------------------------------------------

  defp wire_headers! do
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

        on_exit(fn -> if Process.alive?(collector), do: Agent.stop(collector) end)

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
          "model" => "auto",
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
