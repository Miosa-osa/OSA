defmodule OptimalSystemAgent.Harness.AdapterHost do
  @moduledoc """
  The message protocol between a harness adapter process and the session
  manager (the manager's side of a running harness session).

  Adapters emit events and ask for approvals by sending messages to the host
  pid; the host answers approval requests with `answer/3`:

    * `{:harness_event, adapter_pid, event}` — event is `%{type: :native_session | :item | :delta | :reasoning_clamped | :turn_settled, ...}`
    * `{:harness_approval_request, adapter_pid, ref, %{tool_name, summary, input_preview}}`
    * `{:harness_approval_answer, ref, %{decision: "approve" | "deny", note: String.t() | nil}}`
  """

  @type approval_request :: %{
          tool_name: String.t(),
          summary: String.t(),
          input_preview: String.t() | nil
        }

  @doc "Emit an adapter event to the host."
  def emit(host, adapter_pid, event) when is_pid(host) do
    send(host, {:harness_event, adapter_pid, event})
    :ok
  end

  def emit(_host, _adapter_pid, _event), do: :ok

  @doc "Ask the host for approval (non-blocking; the answer arrives as a message to the adapter)."
  def request_approval(host, adapter_pid, ref, %{tool_name: _, summary: _} = request) do
    if is_pid(host) do
      send(host, {:harness_approval_request, adapter_pid, ref, request})
    end

    :ok
  end

  @doc "Answer a pending approval request from an adapter."
  def answer(adapter_pid, ref, answer) when is_pid(adapter_pid) do
    send(adapter_pid, {:harness_approval_answer, ref, normalize_answer(answer)})
    :ok
  end

  def normalize_answer(%{decision: d} = a) do
    %{"decision" => to_string(d), "note" => a[:note] || a["note"]}
  end

  def normalize_answer(%{"decision" => d} = a) do
    %{"decision" => to_string(d), "note" => a["note"]}
  end

  def normalize_answer(_), do: %{"decision" => "deny", "note" => nil}

  @doc "Decide whether an answer approves the action."
  def approved?(%{"decision" => d}), do: d in ["approve", "approved", "allow", "accept"]
  def approved?(%{decision: d}), do: to_string(d) in ["approve", "approved", "allow", "accept"]
  def approved?(_), do: false
end
