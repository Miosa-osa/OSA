defmodule OptimalSystemAgent.Tools.Builtins.ApplyPatch.Handler do
  @moduledoc """
  File IO and atomic application for `apply_patch`.

  Parses the Codex-style envelope, validates every target path through
  `Agent.Safety.PathPolicy`, computes all new file contents in memory, emits
  streaming diff-preview events, then applies all file operations atomically
  (rolling back already-applied operations if a later write fails).
  """

  alias OptimalSystemAgent.Agent.Safety.PathPolicy
  alias OptimalSystemAgent.Tools.Builtins.ApplyPatch.Parser
  alias OptimalSystemAgent.Tools.UseContext

  @doc "Resolve the base directory for relative patch paths."
  @spec base_dir(UseContext.t() | map() | nil) :: String.t()
  def base_dir(ctx) do
    extras = if is_map(ctx), do: Map.get(ctx, :extras) || %{}, else: %{}

    case Map.get(extras, :working_dir) do
      dir when is_binary(dir) and dir != "" ->
        Path.expand(dir)

      _ ->
        case OptimalSystemAgent.Workspace.Cwd.get() do
          dir when is_binary(dir) and dir != "" -> dir
          _ -> File.cwd!()
        end
    end
  rescue
    _ -> File.cwd!()
  end

  @doc "Resolve a patch path (absolute stays, relative expands against base_dir)."
  @spec resolve_path(String.t(), String.t()) :: String.t()
  def resolve_path(path, base_dir) do
    if Path.type(path) == :absolute, do: Path.expand(path), else: Path.expand(path, base_dir)
  end

  @doc """
  Check every path in parsed hunks against `PathPolicy`.

  Returns `:ok` or `{:deny, message}`.
  """
  @spec check_hunks_paths([map()], UseContext.t() | map() | nil) ::
          :ok | {:deny, String.t()}
  def check_hunks_paths(hunks, ctx) do
    base = base_dir(ctx)

    Enum.reduce_while(hunks, :ok, fn hunk, :ok ->
      path = resolve_path(hunk.path, base)

      checks =
        case hunk.op do
          :add ->
            [{:write, path}]

          :delete ->
            [{:write, path}]

          :update ->
            move_check =
              if is_binary(hunk.move_to) and hunk.move_to != "" do
                [{:write, resolve_path(hunk.move_to, base)}]
              else
                []
              end

            [{:read, path}, {:write, path}] ++ move_check
        end

      case first_denial(checks) do
        :ok -> {:cont, :ok}
        {:deny, msg} -> {:halt, {:deny, msg}}
      end
    end)
  end

  defp first_denial(checks) do
    Enum.find_value(checks, :ok, fn
      {:read, path} ->
        case PathPolicy.check_read(path, path) do
          :ok -> nil
          {:deny, msg} -> {:deny, msg}
        end

      {:write, path} ->
        case PathPolicy.check_write(path, path) do
          :ok -> nil
          {:deny, msg} -> {:deny, msg}
        end
    end)
  end

  @doc """
  Parse and apply a patch atomically.

  Returns `{:ok, result_text, metadata}` or `{:error, message}`.
  """
  @spec execute(String.t(), UseContext.t() | map() | nil) ::
          {:ok, String.t(), map()} | {:error, String.t()}
  def execute(patch_text, ctx) when is_binary(patch_text) do
    base = base_dir(ctx)

    with {:ok, hunks} <- Parser.parse(patch_text),
         :ok <- check_hunks_paths(hunks, ctx),
         {:ok, plans} <- build_plans(hunks, base),
         :ok <- apply_plans(plans) do
      events = preview_events(patch_text, ctx)
      preview = build_preview(hunks)
      summary = build_summary(plans)

      stats = %{
        files: length(plans),
        added: Enum.reduce(plans, 0, &(&1.added + &2)),
        removed: Enum.reduce(plans, 0, &(&1.removed + &2))
      }

      files = Enum.map(plans, & &1.display)

      text =
        [summary, preview]
        |> Enum.reject(&(&1 == ""))
        |> Enum.join("\n\n")

      metadata = %{
        diff: preview,
        summary: summary,
        stats: stats,
        files: files,
        events: events
      }

      {:ok, text, metadata}
    else
      {:error, reason} -> {:error, reason}
      {:deny, reason} -> {:error, reason}
    end
  end

  # ── Plan building (no writes) ────────────────────────────────────────────

  defp build_plans(hunks, base) do
    Enum.reduce_while(hunks, {:ok, []}, fn hunk, {:ok, acc} ->
      path = resolve_path(hunk.path, base)

      case build_plan(hunk, path, base) do
        {:ok, plan} -> {:cont, {:ok, acc ++ [plan]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp build_plan(%{op: :add} = hunk, path, _base) do
    if File.exists?(path) do
      {:error, "Add File: #{hunk.path} already exists"}
    else
      content = Enum.join(hunk.lines, "\n") <> "\n"

      {:ok,
       %{
         op: :add,
         path: path,
         display: hunk.path,
         content: content,
         added: length(hunk.lines),
         removed: 0
       }}
    end
  end

  defp build_plan(%{op: :delete} = hunk, path, _base) do
    case File.read(path) do
      {:ok, old} ->
        {:ok,
         %{op: :delete, path: path, display: hunk.path, old_content: old, added: 0, removed: 0}}

      {:error, :enoent} ->
        {:error, "Delete File: #{hunk.path} not found"}

      {:error, reason} ->
        {:error, "Delete File: cannot read #{hunk.path}: #{inspect(reason)}"}
    end
  end

  defp build_plan(%{op: :update} = hunk, path, base) do
    case File.read(path) do
      {:ok, old} ->
        case Parser.apply_update(old, hunk.chunks) do
          {:ok, new_content, stats} ->
            move_to =
              if is_binary(hunk.move_to) and hunk.move_to != "" do
                resolve_path(hunk.move_to, base)
              end

            {:ok,
             %{
               op: :update,
               path: path,
               display: hunk.path,
               old_content: old,
               new_content: new_content,
               move_to: move_to,
               move_display: hunk.move_to,
               added: stats.added,
               removed: stats.removed
             }}

          {:error, reason} ->
            {:error, "Update File: #{hunk.path}: #{reason}"}
        end

      {:error, :enoent} ->
        {:error, "Update File: #{hunk.path} not found"}

      {:error, reason} ->
        {:error, "Update File: cannot read #{hunk.path}: #{inspect(reason)}"}
    end
  end

  # ── Atomic application + rollback ────────────────────────────────────────

  defp apply_plans(plans) do
    case do_apply(plans, []) do
      {:ok, _undo} ->
        :ok

      {:error, reason, undo} ->
        rollback(undo)
        {:error, reason}
    end
  end

  defp do_apply([], undo), do: {:ok, undo}

  defp do_apply([plan | rest], undo) do
    case apply_one(plan) do
      {:ok, entry} ->
        do_apply(rest, [entry | undo])

      {:error, reason} ->
        {:error, reason, undo}
    end
  end

  defp apply_one(%{op: :add} = plan) do
    with :ok <- ensure_parent_dir(plan.path),
         :ok <- write_file(plan.path, plan.content) do
      {:ok, {:created, plan.path}}
    end
  end

  defp apply_one(%{op: :delete} = plan) do
    case File.rm(plan.path) do
      :ok -> {:ok, {:restore, plan.path, plan.old_content}}
      {:error, reason} -> {:error, "Delete File: #{plan.display}: #{inspect(reason)}"}
    end
  end

  defp apply_one(%{op: :update, move_to: nil} = plan) do
    case write_file(plan.path, plan.new_content) do
      :ok -> {:ok, {:restore, plan.path, plan.old_content}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp apply_one(%{op: :update, move_to: move_to} = plan) do
    dest_backup =
      case File.read(move_to) do
        {:ok, content} -> {:restore, move_to, content}
        _ -> {:created, move_to}
      end

    with :ok <- ensure_parent_dir(move_to),
         :ok <- write_file(move_to, plan.new_content) do
      case File.rm(plan.path) do
        :ok ->
          {:ok, {:move, plan.path, plan.old_content, dest_backup}}

        {:error, reason} ->
          # Undo the destination write before reporting.
          rollback([dest_backup])
          {:error, "Move: #{plan.display}: #{inspect(reason)}"}
      end
    end
  end

  defp rollback(undo_list) do
    Enum.each(undo_list, fn
      {:created, path} ->
        _ = File.rm(path)

      {:restore, path, content} ->
        _ = File.write(path, content)

      {:move, source, source_content, dest_undo} ->
        _ = File.write(source, source_content)
        rollback([dest_undo])
    end)
  end

  defp ensure_parent_dir(path) do
    case File.mkdir_p(Path.dirname(path)) do
      :ok -> :ok
      {:error, reason} -> {:error, "Cannot create directory for #{path}: #{inspect(reason)}"}
    end
  end

  defp write_file(path, content) do
    case File.write(path, content) do
      :ok -> :ok
      {:error, reason} -> {:error, "Cannot write #{path}: #{inspect(reason)}"}
    end
  end

  # ── Preview / summary / events ───────────────────────────────────────────

  defp preview_events(patch_text, ctx) do
    Parser.stream_preview(patch_text, on_event: fn event -> emit_preview(event, ctx) end)
  end

  defp emit_preview(event, ctx) do
    if is_map(ctx) and is_function(Map.get(ctx, :emit), 2) do
      try do
        ctx.emit.(:apply_patch_preview, event)
      rescue
        _ -> :ok
      catch
        _, _ -> :ok
      end
    end

    try do
      :telemetry.execute([:osa, :apply_patch, :preview], %{count: 1}, %{event: event.event})
    rescue
      _ -> :ok
    end

    unless Map.get(Map.get(ctx || %{}, :extras) || %{}, :no_bus, false) do
      try do
        if Process.whereis(OptimalSystemAgent.Events.Bus) != nil do
          OptimalSystemAgent.Events.Bus.emit(
            :system_event,
            %{event: :apply_patch_preview, preview: event},
            session_id: Map.get(ctx || %{}, :session_id)
          )
        end
      rescue
        _ -> :ok
      catch
        _, _ -> :ok
      end
    end

    :ok
  end

  defp build_preview(hunks) do
    hunks
    |> Enum.map(fn hunk ->
      case hunk.op do
        :add ->
          ["*** Add File: #{hunk.path}" | Enum.map(hunk.lines, &("+" <> &1))]

        :delete ->
          ["*** Delete File: #{hunk.path}"]

        :update ->
          move =
            if is_binary(hunk.move_to) and hunk.move_to != "",
              do: ["*** Move to: #{hunk.move_to}"],
              else: []

          chunks =
            Enum.flat_map(hunk.chunks, fn chunk ->
              anchor = if chunk.anchor, do: ["@@ " <> chunk.anchor], else: ["@@"]

              lines =
                Enum.map(chunk.lines, fn
                  {:context, text} -> " " <> text
                  {:add, text} -> "+" <> text
                  {:remove, text} -> "-" <> text
                end)

              anchor ++ lines
            end)

          ["*** Update File: #{hunk.path}"] ++ move ++ chunks
      end
    end)
    |> List.flatten()
    |> Enum.join("\n")
  end

  defp build_summary(plans) do
    header =
      "Success. Updated #{length(plans)} file(s) (+#{Enum.reduce(plans, 0, &(&1.added + &2))} -#{Enum.reduce(plans, 0, &(&1.removed + &2))})"

    lines =
      Enum.map(plans, fn plan ->
        case plan.op do
          :add ->
            "A #{plan.display} (+#{plan.added})"

          :delete ->
            "D #{plan.display}"

          :update ->
            if is_binary(plan.move_to) and plan.move_to != "" do
              "R #{plan.display} -> #{plan.move_display} (+#{plan.added} -#{plan.removed})"
            else
              "M #{plan.display} (+#{plan.added} -#{plan.removed})"
            end
        end
      end)

    Enum.join([header | lines], "\n")
  end
end
