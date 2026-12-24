defmodule OptimalSystemAgent.Harness.WorktreeTmuxTest do
  use ExUnit.Case, async: false

  alias OptimalSystemAgent.Git
  alias OptimalSystemAgent.Harness.{Resume, Tmux, WorktreeManager}

  setup do
    base = Path.join(System.tmp_dir!(), "osa-harness-wt-#{System.unique_integer([:positive])}")
    repo = Path.join(base, "repo")
    File.mkdir_p!(repo)
    on_exit(fn -> File.rm_rf(base) end)

    {_, 0} = Git.cmd(["init"], cd: repo, stderr_to_stdout: true)
    {_, 0} = Git.cmd(["config", "user.email", "test@example.com"], cd: repo)
    {_, 0} = Git.cmd(["config", "user.name", "Test"], cd: repo)
    File.write!(Path.join(repo, "a.txt"), "hello\n")
    {_, 0} = Git.cmd(["add", "a.txt"], cd: repo)
    {_, 0} = Git.cmd(["commit", "-m", "init"], cd: repo, stderr_to_stdout: true)

    %{base: base, repo: repo, root: Path.join(base, "harness")}
  end

  defp wait_until(fun, timeout \\ 2_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait(fun, deadline)
  end

  defp do_wait(fun, deadline) do
    if fun.() do
      true
    else
      if System.monotonic_time(:millisecond) >= deadline do
        false
      else
        Process.sleep(25)
        do_wait(fun, deadline)
      end
    end
  end

  describe "WorktreeManager" do
    test "ensure creates a worktree once and reuses it for the same branch", %{
      repo: repo,
      root: root
    } do
      assert {:ok, %{path: path, branch: "feature-x", created: true}} =
               WorktreeManager.ensure(repo, "feature-x", root: root)

      assert File.exists?(Path.join(path, "a.txt"))
      assert File.exists?(Path.join(path, ".git"))

      assert {:ok, %{path: ^path, branch: "feature-x", created: false}} =
               WorktreeManager.ensure(repo, "feature-x", root: root)

      assert length(WorktreeManager.list(root)) == 1
      assert WorktreeManager.get(path, root)["branch"] == "feature-x"

      assert {:error, reason} = WorktreeManager.ensure(repo, "-bad", root: root)
      assert reason =~ "Invalid branch"
      assert {:error, _} = WorktreeManager.ensure(repo, "bad..name", root: root)
    end

    test "status reports dirty/untracked blockers and remove keeps the branch", %{
      repo: repo,
      root: root
    } do
      {:ok, %{path: path}} = WorktreeManager.ensure(repo, "feature-y", root: root)
      assert %{blockers: [], dirty: false, untracked: false} = WorktreeManager.status(path)

      File.write!(Path.join(path, "a.txt"), "changed\n")
      assert %{dirty: true, blockers: blockers} = WorktreeManager.status(path)
      assert "dirty" in blockers

      assert {:error, {:blockers, _}} = WorktreeManager.remove(path, root: root, repo_dir: repo)
      assert File.exists?(path)

      File.write!(Path.join(path, "untracked.txt"), "new\n")
      assert "untracked" in WorktreeManager.status(path).blockers

      assert {:ok, %{removed: removed, branch_kept: "feature-y"}} =
               WorktreeManager.remove(path, root: root, repo_dir: repo, force: true)

      assert Resume.normalize_path(removed) == Resume.normalize_path(path)
      refute File.exists?(path)

      {_, code} =
        Git.cmd(["rev-parse", "--verify", "refs/heads/feature-y"],
          cd: repo,
          stderr_to_stdout: true
        )

      assert code == 0
      assert WorktreeManager.list(root) == []
    end

    test "refuses pinned and active worktrees unless forced", %{repo: repo, root: root} do
      {:ok, %{path: path}} = WorktreeManager.ensure(repo, "feature-pin", root: root, pinned: true)

      assert {:error, :pinned} = WorktreeManager.remove(path, root: root, repo_dir: repo)

      assert {:error, :active} =
               WorktreeManager.remove(path,
                 root: root,
                 repo_dir: repo,
                 force: true,
                 is_active: fn _ -> true end
               )

      assert {:ok, _} = WorktreeManager.remove(path, root: root, repo_dir: repo, force: true)
    end

    test "prunes the least-recently-used ephemeral worktrees past max_ephemeral", %{
      repo: repo,
      root: root
    } do
      {:ok, %{path: p1}} = WorktreeManager.ensure(repo, "b1", root: root, max_ephemeral: 2)
      Process.sleep(5)
      {:ok, %{path: _p2}} = WorktreeManager.ensure(repo, "b2", root: root, max_ephemeral: 2)
      Process.sleep(5)
      {:ok, %{path: _p3}} = WorktreeManager.ensure(repo, "b3", root: root, max_ephemeral: 2)

      records = WorktreeManager.list(root)
      assert length(records) == 2
      refute Enum.any?(records, &(Resume.normalize_path(&1["path"]) == Resume.normalize_path(p1)))
      refute File.exists?(p1)

      for branch <- ["b1", "b2", "b3"] do
        {_, code} =
          Git.cmd(["rev-parse", "--verify", "refs/heads/#{branch}"],
            cd: repo,
            stderr_to_stdout: true
          )

        assert code == 0, "branch #{branch} should be kept"
      end
    end
  end

  describe "Tmux helpers" do
    test "shell_quote, tmux_env and args" do
      assert Tmux.shell_quote("plain") == "'plain'"
      assert Tmux.shell_quote("a'b") == "'a'\\''b'"

      env =
        Tmux.tmux_env(%{
          "TMUX" => "/tmp/tmux",
          "TMUX_PANE" => "%1",
          "LANG" => "C",
          "PATH" => "/bin"
        })

      refute Map.has_key?(env, "TMUX")
      refute Map.has_key?(env, "TMUX_PANE")
      assert env["LANG"] == "en_US.UTF-8"
      assert env["LC_CTYPE"] == "en_US.UTF-8"

      tmux = Tmux.new(socket: "osa-test", config: "/dev/null")

      assert Tmux.args(tmux, ["has-session", "-t", "=s"]) == [
               "-u",
               "-L",
               "osa-test",
               "-f",
               "/dev/null",
               "has-session",
               "-t",
               "=s"
             ]

      assert Tmux.args(Tmux.new(), ["list-sessions"]) == ["-u", "list-sessions"]
    end

    test "drives a real isolated tmux session when tmux is installed", %{base: base} do
      socket = "osa-test-#{System.unique_integer([:positive])}"

      case Tmux.detect(socket: socket, config: "/dev/null") do
        nil ->
          :ok

        tmux ->
          on_exit(fn -> Tmux.kill_server(tmux) end)
          name = "osa-bench"

          assert {:ok, _} =
                   Tmux.new_session(tmux, name,
                     cwd: base,
                     command: "sh -c 'echo hello-tmux; sleep 10'",
                     width: 120,
                     height: 30
                   )

          assert Tmux.has_session?(tmux, name)

          assert wait_until(fn ->
                   match?({:ok, out} when is_binary(out), Tmux.capture_pane(tmux, name)) and
                     elem(Tmux.capture_pane(tmux, name), 1) =~ "hello-tmux"
                 end)

          assert {:ok, sessions} = Tmux.list_sessions(tmux)
          assert name in sessions

          log = Path.join(base, "pane.log")
          assert {:ok, _} = Tmux.pipe_pane(tmux, name, log)

          assert {:ok, _} = Tmux.kill_session(tmux, name)
          refute Tmux.has_session?(tmux, name)
      end
    end
  end
end
