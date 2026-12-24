defmodule OptimalSystemAgent.Harness.Resume do
  @moduledoc """
  Resume rules for a harness's native session, ported from Miosa Desktop's
  `session/resume.ts` (PLAN 2.5). All must hold:

    1. the harness's session file exists on this machine;
    2. the working directory is the same path after normalisation;
    3. the session is under 30 days old;
    4. the last turn finished, or was interrupted by the runner itself;
    5. the Chat is on the same harness account the session was made with.

  Otherwise the Chat starts a fresh harness session seeded with the transcript.
  """

  @resume_max_age_ms 30 * 24 * 60 * 60 * 1000

  def resume_max_age_ms, do: @resume_max_age_ms

  @doc """
  Decide whether a stored native session can be resumed.

  `facts` is a map with `:native_session_id`, `:saved_cwd`, `:cwd`,
  `:session_file_exists`, `:last_active_at`, `:now`, `:last_turn_status`,
  `:interrupted_by_runner`, `:saved_account`, `:account`.
  """
  @spec decide(map()) :: %{resume: boolean(), reason: String.t() | nil}
  def decide(facts) when is_map(facts) do
    cond do
      normalize_path(get(facts, :saved_cwd)) != normalize_path(get(facts, :cwd)) ->
        %{resume: false, reason: "the Chat's folder changed"}

      get(facts, :saved_account) != get(facts, :account) ->
        %{resume: false, reason: "the Chat moved to another account"}

      get(facts, :session_file_exists) != true ->
        %{resume: false, reason: "the earlier session's file is not on this computer"}

      get(facts, :now, 0) - get(facts, :last_active_at, 0) > @resume_max_age_ms ->
        %{resume: false, reason: "the earlier session is more than 30 days old"}

      true ->
        status = get(facts, :last_turn_status)

        finished =
          status in [nil, "completed", "failed", "cancelled"] or
            get(facts, :interrupted_by_runner) == true

        if finished do
          %{resume: true, reason: nil}
        else
          %{resume: false, reason: "the last turn did not finish"}
        end
    end
  end

  @doc "Resolve symlinks and trailing slashes so the same folder compares equal."
  @spec normalize_path(String.t() | nil) :: String.t()
  def normalize_path(nil), do: ""

  def normalize_path(path) when is_binary(path) do
    absolute = Path.expand(path)
    resolved = resolve_parts(Path.split(absolute), "/", 0)
    trimmed = String.trim_trailing(resolved, "/")
    if trimmed == "", do: "/", else: trimmed
  end

  defp resolve_parts(_parts, current, depth) when depth > 40, do: current

  defp resolve_parts([], current, _depth), do: current

  defp resolve_parts(["/" | rest], _current, depth), do: resolve_parts(rest, "/", depth)

  defp resolve_parts([part | rest], current, depth) do
    candidate = if current == "/", do: "/" <> part, else: Path.join(current, part)

    case :file.read_link(String.to_charlist(candidate)) do
      {:ok, target} ->
        target = List.to_string(target)
        abs = if String.starts_with?(target, "/"), do: target, else: Path.join(current, target)
        resolve_parts(Path.split(Path.expand(abs)) ++ rest, "/", depth + 1)

      _ ->
        resolve_parts(rest, candidate, depth)
    end
  end

  @doc "The first prompt of a fresh harness session that continues a Chat: transcript so far, then the message."
  @spec seeded_prompt([map()], String.t()) :: String.t()
  def seeded_prompt(transcript, prompt) do
    lines =
      Enum.flat_map(transcript, fn item ->
        kind = item["kind"] || item[:kind]
        text = item["text"] || item[:text] || ""

        case kind do
          "user_message" ->
            ["User: #{text}"]

          "agent_message" ->
            ["Assistant: #{text}"]

          "tool_call" ->
            verb = item["verb"] || item[:verb] || ""
            target = item["target"] || item[:target] || ""
            status = item["status"] || item[:status] || ""
            ["(Tool: #{verb} #{target}, #{status})"]

          _ ->
            []
        end
      end)

    if lines == [] do
      prompt
    else
      [
        "This continues an earlier conversation in this repository. Its transcript so far:",
        ""
        | lines
      ]
      |> Kernel.++(["", "The new message:", "", prompt])
      |> Enum.join("\n")
    end
  end

  defp get(map, key, default \\ nil) do
    case Map.fetch(map, key) do
      {:ok, v} -> v
      :error -> Map.get(map, Atom.to_string(key), default)
    end
  end
end
