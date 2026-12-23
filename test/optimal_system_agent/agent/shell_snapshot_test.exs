defmodule OptimalSystemAgent.Agent.ShellSnapshotTest do
  use ExUnit.Case, async: false

  alias OptimalSystemAgent.Agent.ShellSnapshot

  setup do
    ShellSnapshot.invalidate()
    previous_secret = System.get_env("OSA_SNAPSHOT_SECRET")

    on_exit(fn ->
      ShellSnapshot.invalidate()

      if previous_secret do
        System.put_env("OSA_SNAPSHOT_SECRET", previous_secret)
      else
        System.delete_env("OSA_SNAPSHOT_SECRET")
      end
    end)

    :ok
  end

  defp fake_shell(dir, body) do
    path = Path.join(dir, "fake-shell-#{System.unique_integer([:positive])}.sh")
    File.write!(path, "#!/bin/sh\n" <> body <> "\n")
    File.chmod!(path, 0o755)
    path
  end

  test "parse_env splits NUL-separated entries on the first =" do
    env = ShellSnapshot.parse_env("A=1\0B=two=three\0EMPTY=\0\0BAD")
    assert env == %{"A" => "1", "B" => "two=three", "EMPTY" => ""}
  end

  test "captures the login shell environment once and caches it" do
    dir = Path.join(System.tmp_dir!(), "osa-snap-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    shell =
      fake_shell(
        dir,
        ~S(printf 'OSA_SNAPSHOT_TEST=yes\0FOO=bar\0PATH=/usr/bin:/bin\0')
      )

    refute ShellSnapshot.captured?()
    assert {:ok, snap} = ShellSnapshot.prewarm(shell: shell)
    assert snap.env["OSA_SNAPSHOT_TEST"] == "yes"
    assert snap.env["FOO"] == "bar"
    assert snap.shell == shell
    assert snap.count == 3
    assert ShellSnapshot.captured?()
    assert ShellSnapshot.get().captured_at == snap.captured_at

    # second prewarm returns the cached snapshot without re-running the shell
    Process.sleep(5)
    assert {:ok, snap2} = ShellSnapshot.prewarm(shell: "/nonexistent/shell")
    assert snap2.captured_at == snap.captured_at
  end

  test "env/1 layers snapshot under OS.Env scrub and explicit extras" do
    dir = Path.join(System.tmp_dir!(), "osa-snap-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    System.put_env("OSA_SNAPSHOT_SECRET", "x")

    shell =
      fake_shell(
        dir,
        ~S(printf 'OSA_SNAPSHOT_TEST=yes\0FOO=bar\0OSA_SNAPSHOT_SECRET=leaked\0')
      )

    assert {:ok, _snap} = ShellSnapshot.capture(shell: shell)
    env_map = ShellSnapshot.env() |> Map.new()

    assert env_map[~c"OSA_SNAPSHOT_TEST"] == ~c"yes"
    assert env_map[~c"FOO"] == ~c"bar"
    # Secret-shaped variable from the login shell is unset by the scrub.
    assert env_map[~c"OSA_SNAPSHOT_SECRET"] == false

    override = ShellSnapshot.env([{"FOO", "override"}]) |> Map.new()
    assert override[~c"FOO"] == ~c"override"
  end

  test "env/1 without a snapshot still applies the scrub" do
    System.put_env("OSA_SNAPSHOT_SECRET", "x")
    env_map = ShellSnapshot.env([{"EXTRA", "1"}]) |> Map.new()
    assert env_map[~c"EXTRA"] == ~c"1"
    assert env_map[~c"OSA_SNAPSHOT_SECRET"] == false
  end

  test "capture returns timeout error when the shell hangs" do
    dir = Path.join(System.tmp_dir!(), "osa-snap-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    shell = fake_shell(dir, "sleep 2")
    assert {:error, :timeout} = ShellSnapshot.capture(shell: shell, timeout_ms: 100)
    refute ShellSnapshot.captured?()
  end

  test "capture returns exit status error for a failing shell" do
    dir = Path.join(System.tmp_dir!(), "osa-snap-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    shell = fake_shell(dir, "echo bad >&2; exit 7")
    assert {:error, {:exit_status, 7, _}} = ShellSnapshot.capture(shell: shell)
  end

  test "invalidate clears the cache and refresh re-captures" do
    dir = Path.join(System.tmp_dir!(), "osa-snap-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    shell = fake_shell(dir, ~S(printf 'A=1\0'))
    assert {:ok, snap} = ShellSnapshot.capture(shell: shell)
    ShellSnapshot.invalidate()
    refute ShellSnapshot.captured?()
    assert ShellSnapshot.get() == nil

    Process.sleep(5)
    assert {:ok, snap2} = ShellSnapshot.refresh(shell: shell)
    assert snap2.captured_at > snap.captured_at
  end

  test "prewarm_async reports cached once captured" do
    dir = Path.join(System.tmp_dir!(), "osa-snap-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    shell = fake_shell(dir, ~S(printf 'A=1\0'))
    assert {:ok, snap} = ShellSnapshot.capture(shell: shell)
    assert snap.env["A"] == "1"
    assert ShellSnapshot.prewarm_async(shell: shell) == :cached
  end

  test "prewarm_async captures in the background" do
    dir = Path.join(System.tmp_dir!(), "osa-snap-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    shell = fake_shell(dir, ~S(printf 'ASYNC_VAR=yes\0'))
    ShellSnapshot.invalidate()

    assert {:ok, _pid} = ShellSnapshot.prewarm_async(shell: shell)
    wait_until(fn -> ShellSnapshot.captured?() end, 2_000)
    assert ShellSnapshot.get().env["ASYNC_VAR"] == "yes"
  end

  defp wait_until(fun, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_until(fun, deadline)
  end

  defp do_wait_until(fun, deadline) do
    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("condition not met before timeout")

      true ->
        Process.sleep(20)
        do_wait_until(fun, deadline)
    end
  end
end
