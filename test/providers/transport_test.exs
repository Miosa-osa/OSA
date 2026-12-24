defmodule OptimalSystemAgent.Providers.TransportTest do
  @moduledoc """
  Provider transport abstraction: SSE default, WebSocket preconnect/reuse and
  incremental continuation scaffolding behind a config flag.
  """
  use ExUnit.Case, async: false

  alias OptimalSystemAgent.Providers.Transport

  setup do
    keys = [
      :provider_websocket_enabled,
      :provider_transport,
      :transport_connector_fun,
      :openai_base_url
    ]

    prev = Enum.map(keys, &{&1, Application.get_env(:optimal_system_agent, &1)})
    Transport.reset()

    on_exit(fn ->
      Enum.each(prev, fn
        {k, nil} -> Application.delete_env(:optimal_system_agent, k)
        {k, v} -> Application.put_env(:optimal_system_agent, k, v)
      end)

      Transport.reset()
    end)

    :ok
  end

  describe "plan/2" do
    test "SSE is the default and always the fallback" do
      plan = Transport.plan(:openai_responses, base_url: "https://api.openai.com/v1")

      assert plan.transport == :sse
      assert plan.fallback == :sse
      assert plan.preconnect? == false
      assert plan.incremental? == false
    end

    test "WebSocket requires the opt-in flag and a capable provider" do
      Application.put_env(:optimal_system_agent, :provider_websocket_enabled, true)

      ws = Transport.plan(:openai_responses, base_url: "https://api.openai.com/v1")
      assert ws.transport == :websocket
      assert ws.preconnect? == true
      assert ws.incremental? == true
      assert ws.fallback == :sse

      # A provider with no WS wire stays on SSE even when requested.
      sse = Transport.plan(:anthropic, base_url: "https://api.anthropic.com/v1")
      assert sse.transport == :sse
      assert sse.fallback == :sse
    end

    test "explicit per-provider config selects the transport" do
      Application.put_env(:optimal_system_agent, :provider_transport, %{
        openai_responses: :websocket
      })

      plan = Transport.plan(:openai_responses)
      assert plan.transport == :websocket

      Application.put_env(:optimal_system_agent, :provider_transport, %{openai_responses: :sse})
      assert Transport.plan(:openai_responses).transport == :sse
    end
  end

  describe "preconnect / connection reuse pool" do
    test "disabled by default" do
      assert Transport.preconnect(:openai_responses) == :disabled
      refute Transport.pooled?(:openai_responses)
    end

    test "preconnect then acquire reuses the pooled connection" do
      Application.put_env(:optimal_system_agent, :provider_websocket_enabled, true)
      opts = [base_url: "https://api.openai.com/v1", api_key: "sk-secret"]

      assert {:ok, key} = Transport.preconnect(:openai_responses, opts)
      assert Transport.pooled?(:openai_responses, opts)
      assert {:reuse, ^key} = Transport.acquire(:openai_responses, opts)

      assert :ok = Transport.release(:openai_responses, opts)
      assert {:reuse, ^key} = Transport.acquire(:openai_responses, opts)

      assert :ok = Transport.drop(:openai_responses, opts)
      refute Transport.pooled?(:openai_responses, opts)
      assert {:new, ^key} = Transport.acquire(:openai_responses, opts)
    end

    test "reuse key is stable per provider/endpoint/auth revision and never holds the raw key" do
      opts = [base_url: "https://api.openai.com/v1", api_key: "sk-secret-value"]
      key = Transport.plan(:openai_responses, opts).reuse_key

      assert key == Transport.plan(:openai_responses, opts).reuse_key

      refute key ==
               Transport.plan(:openai_responses, Keyword.put(opts, :api_key, "sk-other")).reuse_key

      refute inspect(key) =~ "sk-secret-value"
    end

    test "the injected connector is called with the request descriptor" do
      Application.put_env(:optimal_system_agent, :provider_websocket_enabled, true)
      test_pid = self()

      Application.put_env(:optimal_system_agent, :transport_connector_fun, fn descriptor ->
        send(test_pid, {:descriptor, descriptor})
        {:ok, make_ref()}
      end)

      opts = [base_url: "https://api.openai.com/v1", api_key: "k", model: "gpt-x"]
      assert {:ok, _key} = Transport.preconnect(:openai_responses, opts)

      assert_received {:descriptor,
                       %{provider: :openai_responses, url: "wss://api.openai.com/v1/responses"}}
    end

    test "a failed connector surfaces an error and does not pool" do
      Application.put_env(:optimal_system_agent, :provider_websocket_enabled, true)

      Application.put_env(:optimal_system_agent, :transport_connector_fun, fn _ ->
        {:error, :refused}
      end)

      assert {:error, :refused} =
               Transport.preconnect(:openai_responses, base_url: "https://api.openai.com/v1")

      refute Transport.pooled?(:openai_responses, base_url: "https://api.openai.com/v1")
    end

    test "stale pooled entries expire" do
      Application.put_env(:optimal_system_agent, :provider_websocket_enabled, true)
      opts = [base_url: "https://api.openai.com/v1"]
      key = Transport.plan(:openai_responses, opts).reuse_key

      if :ets.whereis(:osa_provider_transport) == :undefined do
        :ets.new(:osa_provider_transport, [:named_table, :public, :set])
      end

      :ets.insert(
        :osa_provider_transport,
        {{:conn, key},
         %{
           state: :preconnected,
           last_used_at: 0,
           created_at: 0,
           provider: :openai_responses,
           ref: nil
         }}
      )

      refute Transport.pooled?(:openai_responses, opts)
      assert {:new, ^key} = Transport.acquire(:openai_responses, opts)
    end
  end

  describe "request builder" do
    test "builds a wss descriptor with auth headers and payload" do
      desc =
        Transport.build_websocket_request(:openai_responses,
          base_url: "https://api.openai.com/v1",
          api_key: "sk-test",
          model: "gpt-x",
          messages: [%{role: "user", content: "hello"}],
          max_tokens: 512
        )

      assert desc.url == "wss://api.openai.com/v1/responses"
      assert {"authorization", "Bearer sk-test"} in desc.headers
      assert desc.payload["model"] == "gpt-x"
      assert desc.payload["stream"] == true
      assert desc.payload["max_output_tokens"] == 512
      assert desc.payload["input"] == [%{"role" => "user", "content" => "hello"}]
      refute Map.has_key?(desc.payload, "previous_response_id")
    end

    test "incremental continuation sends only new items with previous_response_id" do
      opts = [
        model: "gpt-x",
        messages: [
          %{role: "user", content: "old question"},
          %{role: "assistant", content: "old answer"},
          %{role: "user", content: "new question"}
        ],
        previous_response_id: "resp_123",
        incremental_items: [%{role: "user", content: "new question"}]
      ]

      payload = Transport.incremental_payload(:openai_responses, opts)
      assert payload["previous_response_id"] == "resp_123"
      assert payload["input"] == [%{"role" => "user", "content" => "new question"}]
    end

    test "without a response chain the full history is sent" do
      messages = [%{role: "user", content: "a"}, %{role: "assistant", content: "b"}]
      payload = Transport.incremental_payload(:openai_responses, model: "m", messages: messages)

      assert length(payload["input"]) == 2
      refute Map.has_key?(payload, "previous_response_id")
    end

    test "non-responses providers ignore previous_response_id" do
      payload =
        Transport.incremental_payload(:openai,
          model: "m",
          messages: [%{role: "user", content: "a"}],
          previous_response_id: "resp_1"
        )

      refute Map.has_key?(payload, "previous_response_id")
      assert payload["input"] == [%{"role" => "user", "content" => "a"}]
    end
  end

  test "should_fallback? recognises 426 / unsupported upgrade" do
    assert Transport.should_fallback?(426)
    assert Transport.should_fallback?({:http_error, 426, "upgrade required"})
    assert Transport.should_fallback?(:websocket_unsupported)
    refute Transport.should_fallback?(200)
    refute Transport.should_fallback?({:http_error, 500, "boom"})
  end
end
