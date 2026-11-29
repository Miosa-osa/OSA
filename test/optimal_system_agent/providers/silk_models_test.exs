defmodule OptimalSystemAgent.Providers.SilkModelsTest do
  use ExUnit.Case, async: false

  alias OptimalSystemAgent.Providers.{OpenAICompatProvider, Registry, SilkModels}

  test "Silk is routed through the OpenAI-compatible provider" do
    assert Registry.compat_routed?(:silk)
    assert OpenAICompatProvider.base_url(:silk) == "https://api.silkcompute.com"
    assert OpenAICompatProvider.default_model(:silk) == "deepseek-v4.1-flash-1017-uncensored"
  end

  test "the streaming request uses native Silk effort for every catalog model" do
    alias OptimalSystemAgent.Providers.OpenAICompat

    for {level, expected} <- [
          fast: "low",
          medium: "high",
          xhigh: "max",
          ultra: "max",
          off: "none"
        ] do
      request =
        OpenAICompat.build_stream_body("future-model", [],
          provider: :silk,
          reasoning_effort: level
        )

      assert request.reasoning_effort == expected
    end
  end

  defmodule LocalSilk do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, {owner, models}) do
      with ["Bearer fixture-key"] <- get_req_header(conn, "authorization") do
        case {conn.method, conn.request_path} do
          {"GET", "/models"} ->
            reply(conn, %{data: Enum.map(models, &%{id: &1})})

          {"POST", "/chat/completions"} ->
            {:ok, body, conn} = read_body(conn)
            send(owner, {:completion, Jason.decode!(body)})

            reply(conn, %{
              choices: [%{message: %{content: "Silk fixture reply"}, finish_reason: "stop"}]
            })

          _ ->
            send_resp(conn, 404, "")
        end
      else
        _ -> send_resp(conn, 401, "")
      end
    end

    defp reply(conn, payload) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(payload))
    end
  end

  test "discovers every model and routes each selection over HTTP" do
    {:ok, _} = Application.ensure_all_started(:bandit)
    {:ok, _} = Application.ensure_all_started(:req)
    models = [OpenAICompatProvider.default_model(:silk) | ~w(
      kimi-k3.1-pro-uncensored glm-5.3-uncensored glm-5.3-flash-uncensored hy4-uncensored
      future-silk-model
    )]

    server =
      start_supervised!(
        {Bandit, plug: {LocalSilk, {self(), models}}, ip: {127, 0, 0, 1}, port: 0}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    set_provider_config(:silk_url, "http://127.0.0.1:#{port}")

    assert {:ok, setup_models} =
             OptimalSystemAgent.Onboarding.model_list("silk", api_key: "fixture-key")

    assert Enum.map(setup_models, & &1.id) == models
    set_provider_config(:silk_api_key, "fixture-key")

    assert {:ok, %{configured?: true, available_models: ^models}} = Registry.provider_info(:silk)

    for model <- models do
      assert {:ok, %{content: "Silk fixture reply"}} =
               OpenAICompatProvider.chat(:silk, [%{role: "user", content: "Hello"}],
                 model: model,
                 effort: :high
               )

      assert_receive {:completion, %{"model" => ^model, "reasoning_effort" => "high"}}
    end
  end

  defp set_provider_config(key, value) do
    app = :optimal_system_agent
    previous = Application.fetch_env(app, key)
    Application.put_env(app, key, value)

    on_exit(fn ->
      case previous do
        {:ok, old} -> Application.put_env(app, key, old)
        :error -> Application.delete_env(app, key)
      end
    end)
  end

  test "the live catalog keeps new model IDs and ignores malformed or duplicate entries" do
    assert SilkModels.model_ids(%{
             "data" => [
               %{"id" => "current-model"},
               %{"id" => "future-model"},
               %{"id" => "current-model"},
               %{"id" => ""},
               %{}
             ]
           }) == ["current-model", "future-model"]

    assert SilkModels.model_ids(%{"error" => %{}}) == []
  end

  test "setup refuses a key Silk rejects, and lists the published models when Silk is unreachable" do
    {:ok, _} = Application.ensure_all_started(:bandit)
    {:ok, _} = Application.ensure_all_started(:req)

    server =
      start_supervised!(
        {Bandit, plug: {LocalSilk, {self(), ["hy4-uncensored"]}}, ip: {127, 0, 0, 1}, port: 0}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    set_provider_config(:silk_url, "http://127.0.0.1:#{port}")

    assert SilkModels.fetch("wrong-key") == {:error, :unauthorized}

    assert OptimalSystemAgent.Onboarding.model_list("silk", api_key: "wrong-key") ==
             {:error, "Silk Compute did not accept this key"}

    set_provider_config(:silk_url, "http://127.0.0.1:1")

    assert {:ok, offline} =
             OptimalSystemAgent.Onboarding.model_list("silk", api_key: "fixture-key")

    assert Enum.map(offline, & &1.id) == SilkModels.published()
    assert length(SilkModels.published()) == 7
    assert SilkModels.available_models("fixture-key") == SilkModels.published()
  end
end
