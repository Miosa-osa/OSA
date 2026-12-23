defmodule OptimalSystemAgent.Harness.WorktreeManager do
  @moduledoc """
  Chat worktrees, ported from Miosa Desktop's `worktree/manager.ts` and built
  on OSA's `Workspace.FastWorktree` + `Git` hardening.

    * `ephemeral` or `persistent`; at most `maxEphemeral` (15) ephemeral ones,
      least recently used removed first.
    * Never removed when pinned, active, dirty/untracked, or with unpushed
      commits.
    * Removal takes the checkout only; the branch is always kept.
    * A branch already checked out in a worktree is reused there.
    * Records live in `<root>/worktrees.json` (default `~/.osa/harness`).
  """

  alias OptimalSystemAgent.Git
  alias OptimalSystemAgent.Harness.Resume
  alias OptimalSystemAgent.Workspace.FastWorktree

  @default_max_ephemeral 15

  def default_root do
    Application.get_env(:optimal_system_agent, :harness_root) ||
      Path.join([System.user_home!(), ".osa", "harness"])
  end

  def max_ephemeral(opts \\ []), do: Keyword.get(opts, :max_ephemeral, @default_max_ephemeral)

  # ── Records ───────────────────────────────────────────────────────────

  def state_file(root \\ default_root()), do: Path.join(root, "worktrees.json")

  @doc "List recorded worktrees."
  def list(root \\ default_root()) do
    read_records(root)
  end

  @doc "Find a recorded worktree by path."
  def get(path, root \\ default_root()) do
    path = Resume.normalize_path(Path.expand(path))
    Enum.find(read_records(root), &(&1["path"] == path))
  end

  defp read_records(root) do
    case File.read(state_file(root)) do
      {:ok, body} ->
        case Jason.decode(body) do
          {:ok, %{"worktrees" => list}} when is_list(list) -> list
          _ -> []
        end

      _ ->
        []
    end
  end

  defp write_records(root, records) do
    path = state_file(root)
    File.mkdir_p!(Path.dirname(path))
    tmp = path <> ".tmp"
    File.write!(tmp, Jason.encode!(%{"worktrees" => records}, pretty: true))
    File.rename!(tmp, path)
    _ = File.chmod(path, 0o600)
    :ok
  end

  defp remember(
         root,
         %{path: path, workspace_path: workspace_path, branch: branch},
         kind,
         pinned,
         scope
       ) do
    path = Resume.normalize_path(Path.expand(path))
    workspace_path = Resume.normalize_path(Path.expand(workspace_path))
    now = System.system_time(:millisecond)
    records = read_records(root)

    existing = Enum.find(records, &(&1["path"] == path))

    record = %{
      "path" => path,
      "workspacePath" => workspace_path,
      "branch" => branch,
      "kind" => kind,
      "pinned" => pinned || (existing && existing["pinned"]) || false,
      "lastUsedAt" => now,
      "scope" => scope
    }

    records =
      if existing do
        Enum.map(records, fn r -> if r["path"] == path, do: record, else: r end)
      else
        records ++ [record]
      end

    write_records(root, records)
    record
  end

  # ── Ensure ────────────────────────────────────────────────────────────

  @doc """
  Return the worktree for `branch` of `repo_dir`, creating it when needed.

  Options: `:root`, `:kind` ("ephemeral" default | "persistent"), `:pinned`,
  `:base_branch`, `:path`, `:scope`, `:is_active` (fun path -> bool),
  `:max_ephemeral`.
  """
  @spec ensure(String.t(), String.t(), keyword()) ::
          {:ok, %{path: String.t(), branch: String.t(), created: boolean()}}
          | {:error, String.t()}
  def ensure(repo_dir, branch, opts \\ []) when is_binary(repo_dir) and is_binary(branch) do
    repo_dir = Resume.normalize_path(Path.expand(repo_dir))
    root = Keyword.get(opts, :root, default_root())
    kind = to_string(Keyword.get(opts, :kind, "ephemeral"))
    pinned = Keyword.get(opts, :pinned, false) == true
    scope = Keyword.get(opts, :scope)

    cond do
      String.starts_with?(branch, "-") ->
        {:error, "Invalid branch name #{inspect(branch)}"}

      not valid_branch?(repo_dir, branch) ->
        {:error, "Invalid branch name #{inspect(branch)}"}

      not inside_git_repo?(repo_dir) ->
        {:error, "#{repo_dir} is not inside a git repository"}

      true ->
        listed = list_worktrees(repo_dir)
        matching = Enum.filter(listed, &(&1.branch == branch))

        # Clear registrations whose checkout was deleted by hand so `worktree add`
        # can reuse the branch. Locked worktrees fail to remove and stay.
        existing =
          Enum.find(matching, fn w -> File.exists?(w.path) end) ||
            (
              Enum.each(matching, fn gone ->
                _ =
                  Git.cmd(["worktree", "remove", gone.path], cd: repo_dir, stderr_to_stdout: true)
              end)

              nil
            )

        cond do
          existing && Resume.normalize_path(existing.path) != repo_dir ->
            remember(
              root,
              %{path: existing.path, workspace_path: repo_dir, branch: branch},
              kind,
              pinned,
              scope
            )

            prune_ephemeral(root, repo_dir, opts)
            {:ok, %{path: existing.path, branch: branch, created: false}}

          true ->
            path =
              Resume.normalize_path(
                Path.expand(Keyword.get(opts, :path) || default_path(root, branch, repo_dir))
              )

            if File.exists?(path) do
              {:error, "Worktree path already exists: #{path}"}
            else
              id = branch_slug(branch)
              ref = Keyword.get(opts, :base_branch) || "HEAD"

              case FastWorktree.create(id,
                     repo_dir: repo_dir,
                     branch: branch,
                     ref: ref,
                     path: path
                   ) do
                {:ok, %{path: created_path, branch: created_branch}} ->
                  remember(
                    root,
                    %{path: created_path, workspace_path: repo_dir, branch: created_branch},
                    kind,
                    pinned,
                    scope
                  )

                  prune_ephemeral(root, repo_dir, opts)
                  {:ok, %{path: created_path, branch: created_branch, created: true}}

                {:error, reason} ->
                  {:error, to_string(reason)}
              end
            end
        end
    end
  end

  defp valid_branch?(repo_dir, branch) do
    case Git.cmd(["check-ref-format", "--branch", branch], cd: repo_dir, stderr_to_stdout: true) do
      {_, 0} -> true
      _ -> false
    end
  end

  defp inside_git_repo?(dir) do
    case Git.cmd(["rev-parse", "--git-dir"], cd: dir, stderr_to_stdout: true) do
      {_, 0} -> true
      _ -> false
    end
  end

  defp default_path(root, branch, repo_dir) do
    Path.join([root, "trees", branch_slug(branch), Path.basename(repo_dir)])
  end

  defp branch_slug(branch) do
    branch |> String.replace(~r/[^A-Za-z0-9._-]+/u, "-") |> String.trim("-")
  end

  @doc "Parse `git worktree list --porcelain` output."
  def list_worktrees(repo_dir) do
    parse_worktrees(repo_dir)
  end

  defp parse_worktrees(repo_dir) do
    case Git.cmd(["worktree", "list", "--porcelain"], cd: repo_dir, stderr_to_stdout: true) do
      {out, 0} ->
        out
        |> String.split("\n\n", trim: true)
        |> Enum.map(fn block ->
          lines = String.split(block, "\n", trim: true)

          path =
            Enum.find_value(lines, fn line ->
              case String.split(line, " ", parts: 2) do
                ["worktree", p] -> p
                _ -> nil
              end
            end)

          branch =
            Enum.find_value(lines, fn line ->
              case String.split(line, " ", parts: 2) do
                ["branch", ref] -> ref |> String.replace_prefix("refs/heads/", "")
                _ -> nil
              end
            end)

          %{path: path, branch: branch}
        end)
        |> Enum.reject(&is_nil(&1.path))

      _ ->
        []
    end
  end

  # ── Status / removal ──────────────────────────────────────────────────

  @doc "Inspect a worktree: dirty/untracked/unpushed flags and blockers."
  def status(path) do
    path = Resume.normalize_path(Path.expand(path))

    {porcelain, _} = Git.cmd(["status", "--porcelain"], cd: path, stderr_to_stdout: true)
    lines = porcelain |> String.split("\n", trim: true)
    dirty = Enum.any?(lines, fn l -> not String.starts_with?(l, "??") end)
    untracked = Enum.any?(lines, fn l -> String.starts_with?(l, "??") end)

    unpushed =
      case Git.cmd(["rev-list", "--count", "@{u}..HEAD"], cd: path, stderr_to_stdout: true) do
        {out, 0} -> String.trim(out) != "0"
        _ -> false
      end

    branch =
      case Git.cmd(["rev-parse", "--abbrev-ref", "HEAD"], cd: path, stderr_to_stdout: true) do
        {out, 0} -> String.trim(out)
        _ -> nil
      end

    blockers =
      []
      |> then(fn b -> if dirty, do: ["dirty" | b], else: b end)
      |> then(fn b -> if untracked, do: ["untracked" | b], else: b end)
      |> then(fn b -> if unpushed, do: ["unpushed" | b], else: b end)

    %{
      path: path,
      branch: branch,
      dirty: dirty,
      untracked: untracked,
      unpushed: unpushed,
      blockers: blockers
    }
  end

  @doc """
  Remove a worktree checkout (never its branch). Refuses when pinned, active,
  or when there are uncommitted/untracked files or unpushed commits unless
  `force: true`.
  """
  @spec remove(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def remove(path, opts \\ []) do
    root = Keyword.get(opts, :root, default_root())
    path = Resume.normalize_path(Path.expand(path))
    record = get(path, root)
    repo_dir = (record && record["workspacePath"]) || Keyword.get(opts, :repo_dir)
    repo_dir = if is_binary(repo_dir), do: Resume.normalize_path(Path.expand(repo_dir)), else: nil
    force = Keyword.get(opts, :force, false) == true
    active = Keyword.get(opts, :is_active, fn _ -> false end)

    st =
      if File.exists?(path),
        do: status(path),
        else: %{blockers: [], branch: record && record["branch"]}

    cond do
      is_nil(record) and is_nil(repo_dir) ->
        {:error, "unknown worktree #{path}"}

      active.(path) ->
        {:error, :active}

      (not force and record) && record["pinned"] == true ->
        {:error, :pinned}

      not force and st.blockers != [] ->
        {:error, {:blockers, st.blockers}}

      true ->
        _ =
          if repo_dir do
            Git.cmd(["worktree", "remove", "--force", path], cd: repo_dir, stderr_to_stdout: true)
          end

        if File.exists?(path), do: File.rm_rf(path)

        if repo_dir do
          _ = Git.cmd(["worktree", "prune"], cd: repo_dir, stderr_to_stdout: true)
        end

        records = read_records(root) |> Enum.reject(&(&1["path"] == path))
        write_records(root, records)
        {:ok, %{removed: path, branch_kept: st.branch || (record && record["branch"])}}
    end
  end

  defp prune_ephemeral(root, repo_dir, opts) do
    max = max_ephemeral(opts)
    is_active = Keyword.get(opts, :is_active, fn _ -> false end)
    records = read_records(root)

    ephemeral =
      records
      |> Enum.filter(&(&1["kind"] == "ephemeral"))
      |> Enum.sort_by(&(&1["lastUsedAt"] || 0))

    excess = length(ephemeral) - max

    if excess > 0 do
      ephemeral
      |> Enum.take(excess)
      |> Enum.each(fn record ->
        _ = remove(record["path"], root: root, repo_dir: repo_dir, is_active: is_active)
      end)
    end

    :ok
  end
end
