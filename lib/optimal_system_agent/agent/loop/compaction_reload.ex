defmodule OptimalSystemAgent.Agent.Loop.CompactionReload do
  @moduledoc """
  Post-compaction reload manifest (CC/Qwen/Kiro parity).

  After a fold, the model has lost the verbatim conversation that named the
  project's instructions, the active skills, the open plan, and the files it
  was just working on. `CompactRestore` re-injects file bodies and tasks, and
  `CompactionSafety` reminds about in-flight background work; this manifest is
  the compact index of everything else the model needs to RE-ATTACH:

    * **Instructions** — instruction files (`AGENTS.md`, `CLAUDE.md`, …) found
      walking up from the working directory. They live in the system prompt,
      so the manifest names them and says to re-read if lost.
    * **Active skills** — selected skill names from `ActiveSkills`; the model
      reloads a body with `skill_view` if it needs the full procedure.
    * **Open plan** — pending/in-progress tasks from `Agent.Tasks`, with the
      same status icons `CompactRestore` uses.
    * **Recent files** — paths this session read/touched (from the shared
      `:osa_files_read` ledger), most recent last.

  Every section is optional; when none has content the builder returns `nil`
  so a fold never pays for an empty block. The whole manifest is clamped to
  `:compaction_reload_manifest_max_tokens` (default 1,200) so it cannot
  re-inflate a freshly compacted window.
  """

  require Logger

  alias OptimalSystemAgent.Agent.ActiveSkills
  alias OptimalSystemAgent.Agent.CompactRestore

  @default_max_tokens 1_200
  @max_recent_files 10
  @max_instructions 5
  @max_plan_items 10

  @truncation_notice "\n\n[Reload manifest truncated to fit the compacted window.]"

  @doc """
  Build the reload manifest as a `role: "system"` message, or `nil` when there
  is nothing to list. Never raises.
  """
  @spec build_manifest_message(String.t() | nil) :: map() | nil
  def build_manifest_message(session_id) do
    sections =
      [
        instructions_section(),
        skills_section(session_id),
        plan_section(session_id),
        recent_files_section(session_id)
      ]
      |> Enum.reject(&is_nil/1)

    if sections == [] do
      nil
    else
      content =
        "[Post-compaction reload manifest — older history was compacted. " <>
          "Re-attach anything you still need:]\n\n" <>
          Enum.join(sections, "\n\n")

      clamp(%{role: "system", content: content}, max_tokens())
    end
  rescue
    e ->
      Logger.debug("[compaction_reload] manifest build failed: #{inspect(e)}")
      nil
  end

  @doc false
  def instructions_section do
    files =
      File.cwd!()
      |> ancestor_dirs()
      |> Enum.flat_map(fn dir ->
        OptimalSystemAgent.Agent.ProjectInstructions.instruction_files()
        |> Enum.find_value([], fn name ->
          path = Path.join(dir, name)
          if File.regular?(path), do: [path], else: nil
        end)
      end)
      |> Enum.uniq()
      |> Enum.take(@max_instructions)

    case files do
      [] ->
        nil

      _ ->
        lines = Enum.map_join(files, "\n", &"- `#{&1}`")

        "## Instructions (in the system prompt; re-read if you lost them)\n#{lines}"
    end
  rescue
    _ -> nil
  end

  @doc false
  def skills_section(session_id) when is_binary(session_id) do
    case ActiveSkills.list(session_id) do
      [] ->
        nil

      names ->
        lines = Enum.map_join(names, "\n", &"- #{&1}")

        "## Active Skills (reload a body with `skill_view` if needed)\n#{lines}"
    end
  rescue
    _ -> nil
  end

  def skills_section(_), do: nil

  @doc false
  def plan_section(session_id) when is_binary(session_id) do
    tasks =
      try do
        OptimalSystemAgent.Agent.Tasks.get_tasks(session_id)
      rescue
        _ -> []
      catch
        _, _ -> []
      end

    open =
      tasks
      |> List.wrap()
      |> Enum.filter(&(Map.get(&1, :status) in [:pending, :in_progress]))
      |> Enum.take(@max_plan_items)

    case open do
      [] ->
        nil

      items ->
        lines =
          Enum.map_join(items, "\n", fn task ->
            icon =
              if Map.get(task, :status) == :in_progress, do: "[~]", else: "[ ]"

            "- #{icon} #{CompactRestore.task_subject(task)}"
          end)

        "## Open Plan\n#{lines}"
    end
  end

  def plan_section(_), do: nil

  @doc false
  def recent_files_section(session_id) when is_binary(session_id) do
    files =
      try do
        :ets.match(:osa_files_read, {{session_id, :"$1"}, :_})
        |> Enum.map(fn [path] -> path end)
        |> Enum.filter(&is_binary/1)
        |> Enum.uniq()
        |> Enum.take(-@max_recent_files)
      rescue
        _ -> []
      catch
        _, _ -> []
      end

    case files do
      [] ->
        nil

      _ ->
        lines = Enum.map_join(files, "\n", &"- `#{&1}`")

        "## Recent Files\n#{lines}"
    end
  end

  def recent_files_section(_), do: nil

  defp ancestor_dirs(dir) do
    parent = Path.dirname(dir)

    if parent == dir do
      [dir]
    else
      [dir | ancestor_dirs(parent)]
    end
  end

  defp max_tokens do
    case Application.get_env(
           :optimal_system_agent,
           :compaction_reload_manifest_max_tokens,
           @default_max_tokens
         ) do
      n when is_integer(n) and n > 0 -> n
      _ -> @default_max_tokens
    end
  end

  defp clamp(%{content: content} = msg, max_tokens) do
    if OptimalSystemAgent.Agent.Compactor.estimate_tokens([msg]) <= max_tokens do
      msg
    else
      notice_chars = String.length(@truncation_notice)
      overhead_chars = 32
      budget = max(max_tokens * 4 - notice_chars - overhead_chars, 0)

      %{msg | content: String.slice(content, 0, budget) <> @truncation_notice}
    end
  end
end
