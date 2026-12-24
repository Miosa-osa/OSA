defmodule OptimalSystemAgent.Harness.Adapters.Codex.Rpc do
  @moduledoc """
  Newline-delimited JSON-RPC framing for `codex app-server`, ported from
  Miosa Desktop's `adapters/codex/rpc.ts`.

  Requests both ways, notifications from the server, and no `jsonrpc` member
  on the wire (Codex omits and accepts messages without it).
  """

  defstruct next_id: 1, pending: %{}

  def new, do: %__MODULE__{}

  @doc "Encode a client request; returns `{id, line, rpc}`."
  def request(%__MODULE__{} = rpc, method, params) do
    id = rpc.next_id
    line = encode_request(id, method, params)
    {id, line, %{rpc | next_id: id + 1}}
  end

  def encode_request(id, method, params) do
    Jason.encode!(%{"id" => id, "method" => method, "params" => params})
  end

  def encode_notification(method), do: Jason.encode!(%{"method" => method})

  def encode_notification(method, params) do
    Jason.encode!(%{"method" => method, "params" => params})
  end

  def encode_response(id, result), do: Jason.encode!(%{"id" => id, "result" => result})

  def encode_error(id, code, message) do
    Jason.encode!(%{"id" => id, "error" => %{"code" => code, "message" => message}})
  end

  @doc """
  Classify one decoded/raw JSON-RPC line.

  Returns `{:request, id, method, params}`, `{:notification, method, params}`,
  `{:response, id, result}`, `{:response_error, id, error}` or `:ignore`.
  """
  def parse_line(line) when is_binary(line) do
    case Jason.decode(line) do
      {:ok, %{} = message} -> parse_message(message)
      _ -> :ignore
    end
  end

  def parse_line(%{} = message), do: parse_message(message)
  def parse_line(_), do: :ignore

  defp parse_message(message) do
    id = message["id"]
    method = if is_binary(message["method"]), do: message["method"], else: nil
    params = message["params"]

    cond do
      method != nil and id != nil ->
        {:request, id, method, params}

      method != nil ->
        {:notification, method, params}

      id != nil and is_map(message["error"]) ->
        {:response_error, id, message["error"]}

      id != nil ->
        {:response, id, message["result"]}

      true ->
        :ignore
    end
  end
end
