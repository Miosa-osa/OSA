defmodule OptimalSystemAgent.Tools.Builtins.Computer.Finished do
  @moduledoc """
  Signal that the user-requested task is complete.

  Ported from Optimal CUA's `computer.finished` halt contract. Calling this
  returns `{:halt, :finished, %{summary: ..., artifacts: ...}}`, sets
  `:osa_halt` in the process dictionary, and tags `:osa_tool_metadata` with
  `%{halt_kind: :finished}` so the loop can end cleanly.

  Artifacts that are URLs stay as declared; file artifacts count only when a
  successful write of that path is in the session's `VerificationEvidence`
  ledger (an agent cannot declare a deliverable into existence).
  """

  use OptimalSystemAgent.Tools.Behaviour

  alias OptimalSystemAgent.Agent.Loop.VerificationEvidence
  alias OptimalSystemAgent.Tools.Builtins.Computer.Helpers
  alias OptimalSystemAgent.Tools.UseContext

  @impl true
  def name, do: "computer.finished"

  @impl true
  def search_hint, do: "signal that the desktop task is complete and end the loop"

  @impl true
  def description do
    "Signal that the user-requested task is complete. Provide a one-paragraph summary " <>
      "of what was accomplished. The agent loop will terminate after this call."
  end

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "summary" => %{
          "type" => "string",
          "description" => "One-paragraph summary of what was accomplished. Must be non-empty."
        },
        "artifacts" => %{
          "type" => "array",
          "description" =>
            "Optional list of outputs produced (files, URLs, data) for the UI to surface.",
          "items" => %{
            "type" => "object",
            "properties" => %{
              "label" => %{"type" => "string", "description" => "Human-readable label"},
              "url" => %{"type" => "string", "description" => "URL or file path"}
            },
            "required" => ["label"]
          }
        }
      },
      "required" => ["summary"]
    }
  end

  @impl true
  def available?, do: Helpers.enabled?()

  @impl true
  def should_defer?, do: false

  @impl true
  def concurrency_safe?(_input, _ctx), do: false

  @impl true
  def read_only?(_input, _ctx), do: true

  @impl true
  def destructive?(_input, _ctx), do: false

  @impl true
  def validate_input(%{"summary" => summary} = input, _ctx) when is_binary(summary) do
    if String.trim(summary) == "",
      do: Helpers.invalid("summary must be non-empty"),
      else: {:ok, input}
  end

  def validate_input(%{"summary" => _}, _ctx), do: Helpers.invalid("summary must be a string")
  def validate_input(_input, _ctx), do: Helpers.invalid("Missing required parameter: summary")

  @impl true
  def execute(%{"summary" => summary} = args, %UseContext{session_id: session_id} = _ctx)
      when is_binary(summary) and summary != "" do
    declared = if is_list(args["artifacts"]), do: args["artifacts"], else: []
    {artifacts, unverified} = verified_artifacts(session_id, declared)
    summary = with_unverified_note(summary, unverified)

    payload = %{summary: summary, artifacts: artifacts}

    :telemetry.execute(
      [:osa, :session, :task_finished],
      %{summary_length: String.length(summary), artifacts_count: length(artifacts)},
      %{session_id: session_id}
    )

    Process.put(:osa_halt, {:finished, payload})
    # Tools run in short-lived tasks; carry the halt to the loop process too.
    OptimalSystemAgent.Agent.HaltSignal.signal(session_id, :finished, payload)
    merge_tool_metadata(%{halt_kind: :finished})
    emit_finished(session_id, payload)

    {:halt, :finished, payload}
  end

  def execute(%{"summary" => summary}, _ctx) when is_binary(summary) and summary == "" do
    {:error, "summary must be non-empty"}
  end

  def execute(%{"summary" => _}, _ctx), do: {:error, "summary must be a string"}
  def execute(_args, _ctx), do: {:error, "Missing required parameter: summary"}

  @impl true
  def execute(args) when is_map(args), do: execute(args, UseContext.new(%{}))
  def execute(_), do: {:error, "Missing required parameter: summary"}

  @doc """
  Split declared artifacts into `{verified, unverified}` and de-duplicate.

  URLs with a scheme are kept; file paths count only when this session
  successfully wrote that path.
  """
  @spec verified_artifacts(String.t() | nil, list()) :: {list(), list()}
  def verified_artifacts(session_id, declared) do
    written =
      if is_binary(session_id) do
        session_id
        |> VerificationEvidence.entries()
        |> Enum.filter(&(&1.success == true))
        |> Enum.flat_map(&Map.get(&1, :written_paths, []))
        |> MapSet.new()
      else
        MapSet.new()
      end

    declared
    |> Enum.filter(&(is_map(&1) or (is_binary(&1) and &1 != "")))
    |> Enum.uniq_by(&{key_of(&1, "label"), key_of(&1, "url")})
    |> Enum.split_with(fn artifact ->
      case target_of(artifact) do
        url when is_binary(url) and url != "" ->
          Regex.match?(~r{^[a-z][a-z0-9+.\-]*://}i, url) or file_written?(written, url)

        _ ->
          true
      end
    end)
  end

  defp key_of(%{} = artifact, field), do: artifact[field]
  defp key_of(text, _field) when is_binary(text), do: text

  defp target_of(%{} = artifact), do: artifact["url"] || artifact["path"]
  defp target_of(text) when is_binary(text), do: text

  defp name_of(%{} = artifact), do: artifact["label"] || artifact["url"] || artifact["path"]
  defp name_of(text) when is_binary(text), do: text

  defp file_written?(written, path) do
    base = Path.basename(path)
    Enum.any?(written, &(&1 == path or Path.basename(&1) == base))
  end

  defp with_unverified_note(summary, []), do: summary

  defp with_unverified_note(summary, unverified) do
    names = Enum.map_join(unverified, ", ", &name_of/1)
    summary <> "\n\nNot confirmed (no successful write of it this session): " <> names
  end

  defp merge_tool_metadata(meta) do
    existing = Process.get(:osa_tool_metadata) || %{}
    Process.put(:osa_tool_metadata, Map.merge(existing, meta))
  end

  defp emit_finished(session_id, payload) do
    try do
      OptimalSystemAgent.Events.Bus.emit(
        :system_event,
        %{event: :task_finished, session_id: session_id, summary: payload.summary},
        source: "computer.finished",
        session_id: session_id
      )
    rescue
      _ -> :ok
    end

    try do
      Phoenix.PubSub.broadcast(
        OptimalSystemAgent.PubSub,
        "osa:session:#{session_id}",
        {:osa_event,
         %{
           type: :task_finished,
           session_id: session_id,
           summary: payload.summary,
           artifacts: payload.artifacts
         }}
      )
    rescue
      _ -> :ok
    end

    :ok
  end
end
