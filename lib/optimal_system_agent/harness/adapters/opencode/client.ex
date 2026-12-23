defmodule OptimalSystemAgent.Harness.Adapters.OpenCode.Client do
  @moduledoc """
  The HTTP/SSE client contract for one `opencode serve`, ported from Miosa
  Desktop's `adapters/opencode/client.ts`.

  The default implementation (`OpenCode.HttpClient`) uses `Req`; tests inject
  a fake client module through `client:` in the adapter options.
  """

  @callback start(options :: map()) :: {:ok, term()} | {:error, term()}
  @callback request(
              client :: term(),
              method :: String.t(),
              path :: String.t(),
              body :: term() | nil
            ) ::
              {:ok, term()} | {:error, term()}
  @callback subscribe(client :: term(), pid :: pid()) :: :ok
  @callback close(client :: term()) :: :ok
  @callback session_exists?(client :: term(), session_id :: String.t()) :: boolean()

  defmodule HttpClient do
    @moduledoc """
    Default `opencode serve` client: REST calls plus the `/event` SSE stream,
    with HTTP basic auth (user `opencode`, the password from
    `OPENCODE_SERVER_PASSWORD`). Events are sent to the subscriber as
    `{:opencode_event, %{"type" => ..., "properties" => ...}}`.
    """
    @behaviour OptimalSystemAgent.Harness.Adapters.OpenCode.Client

    alias OptimalSystemAgent.Harness.Adapters.OpenCode.Sse

    @impl true
    def start(options) do
      base_url = options[:base_url] || options["base_url"]
      password = options[:password] || options["password"]
      directory = options[:directory] || options["directory"] || File.cwd!()

      if is_binary(base_url) and base_url != "" do
        auth = "Basic " <> Base.encode64("opencode:" <> to_string(password || ""))
        {:ok, %{base_url: String.trim_trailing(base_url, "/"), auth: auth, directory: directory}}
      else
        {:error, "missing OpenCode server URL"}
      end
    end

    @impl true
    def request(client, method, path, body \\ nil) do
      url = url(client, path)

      headers =
        [{"authorization", client.auth}] ++
          if(is_nil(body), do: [], else: [{"content-type", "application/json"}])

      opts = [
        method: String.downcase(method),
        url: url,
        headers: headers,
        retry: false,
        receive_timeout: 30_000
      ]

      opts = if is_nil(body), do: opts, else: Keyword.put(opts, :body, Jason.encode!(body))

      case Req.request(opts) do
        {:ok, %Req.Response{status: status, body: resp_body}} when status in 200..299 ->
          cond do
            is_nil(resp_body) or resp_body == "" ->
              {:ok, nil}

            is_map(resp_body) or is_list(resp_body) ->
              {:ok, resp_body}

            is_binary(resp_body) ->
              case Jason.decode(resp_body) do
                {:ok, decoded} -> {:ok, decoded}
                _ -> {:ok, resp_body}
              end

            true ->
              {:ok, resp_body}
          end

        {:ok, %Req.Response{status: status, body: resp_body}} ->
          {:error,
           "OpenCode #{method} #{path}: #{status} #{inspect(resp_body) |> String.slice(0, 200)}"}

        {:error, reason} ->
          {:error, "OpenCode #{method} #{path}: #{Exception.message(reason)}"}
      end
    end

    @impl true
    def subscribe(client, pid) do
      Task.start(fn -> subscribe_loop(client, pid) end)
      :ok
    end

    defp subscribe_loop(client, pid) do
      callback = fn
        {:data, data}, {req, resp} ->
          {events, buffer} = Sse.push(Process.get(:sse_buffer, ""), data)
          Process.put(:sse_buffer, buffer)
          Enum.each(events, fn event -> send(pid, {:opencode_event, event}) end)
          {req, resp}

        _other, acc ->
          acc
      end

      Req.get(url(client, "/event"),
        headers: [{"authorization", client.auth}, {"accept", "text/event-stream"}],
        into: callback,
        receive_timeout: :infinity
      )

      send(pid, :opencode_stream_closed)
    rescue
      _ -> send(pid, :opencode_stream_closed)
    catch
      _, _ -> send(pid, :opencode_stream_closed)
    end

    @impl true
    def close(_client), do: :ok

    @impl true
    def session_exists?(client, session_id) do
      case request(client, "GET", "/session/" <> URI.encode_www_form(session_id)) do
        {:ok, _} -> true
        _ -> false
      end
    end

    defp url(client, path) do
      sep = if String.contains?(path, "?"), do: "&", else: "?"
      client.base_url <> path <> sep <> "directory=" <> URI.encode_www_form(client.directory)
    end
  end
end
