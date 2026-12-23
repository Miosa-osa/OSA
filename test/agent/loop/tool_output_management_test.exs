defmodule OptimalSystemAgent.Agent.Loop.ToolOutputManagementTest do
  @moduledoc """
  SP-10 + file-read dedup + spill paging:

    * tool-output cap is parameterised by profile (16 KB default, 24/32 KB opt-in)
    * spilled output is paged through `expand_output` with explicit next offsets
    * re-reading an unchanged file returns a short "unchanged since last read" note
  """
  use ExUnit.Case, async: false

  alias OptimalSystemAgent.Agent.Loop.{ToolExecutor, ToolOutputPolicy, ToolResultStorage}
  alias OptimalSystemAgent.Tools.Builtins.ExpandOutput
  alias OptimalSystemAgent.Tools.Builtins.FileRead.Handler, as: FileRead
  alias OptimalSystemAgent.Tools.FileState
  alias OptimalSystemAgent.Tools.UseContext

  setup do
    keys = [:tool_output_profile, :max_tool_output_bytes]

    prev =
      Enum.map(keys, fn k ->
        v = Application.get_env(:optimal_system_agent, k)

        if v == nil,
          do: Application.delete_env(:optimal_system_agent, k),
          else: Application.put_env(:optimal_system_agent, k, v)

        {k, v}
      end)

    on_exit(fn ->
      Enum.each(prev, fn
        {k, nil} -> Application.delete_env(:optimal_system_agent, k)
        {k, v} -> Application.put_env(:optimal_system_agent, k, v)
      end)
    end)

    :ok
  end

  describe "ToolOutputPolicy profiles" do
    test "default profile is compact at 16 KB" do
      Application.delete_env(:optimal_system_agent, :tool_output_profile)
      Application.delete_env(:optimal_system_agent, :max_tool_output_bytes)

      assert ToolOutputPolicy.byte_cap() == 16_384
      assert ToolExecutor.tool_output_cap() == 16_384
    end

    test "balanced and generous profiles raise the cap to 24 KB and 32 KB" do
      Application.put_env(:optimal_system_agent, :tool_output_profile, :balanced)
      assert ToolOutputPolicy.byte_cap() == 24_576
      assert ToolExecutor.tool_output_cap() == 24_576

      Application.put_env(:optimal_system_agent, :tool_output_profile, :generous)
      assert ToolOutputPolicy.byte_cap() == 32_768
      assert ToolExecutor.tool_output_cap() == 32_768
    end

    test "an explicit max_tool_output_bytes wins when no profile is set" do
      Application.delete_env(:optimal_system_agent, :tool_output_profile)
      Application.put_env(:optimal_system_agent, :max_tool_output_bytes, 12_345)
      assert ToolOutputPolicy.byte_cap() == 12_345
    end

    test "unknown profile values fall back to the default cap" do
      Application.put_env(:optimal_system_agent, :tool_output_profile, :nope)
      Application.put_env(:optimal_system_agent, :max_tool_output_bytes, 10_000)
      assert ToolOutputPolicy.configured_profile() == nil
      assert ToolOutputPolicy.byte_cap() == 10_000
    end

    test "the storage offload honours the configured profile" do
      content = String.duplicate("line of output\n", 1_400)

      Application.put_env(:optimal_system_agent, :tool_output_profile, :compact)
      offloaded = ToolResultStorage.apply_budget(content, "shell_execute", "c1", "s1")
      assert offloaded =~ "Handle:"

      Application.put_env(:optimal_system_agent, :tool_output_profile, :generous)
      inline = ToolResultStorage.apply_budget(content, "shell_execute", "c2", "s1")
      assert inline == content
    end
  end

  describe "expand_output paging" do
    setup do
      content = Enum.map_join(1..300, "\n", &"line #{&1}")

      {:ok, path} =
        ToolResultStorage.persist(
          content,
          "shell_execute",
          "page-#{System.unique_integer([:positive])}",
          "sess-page"
        )

      handle = Path.basename(path)
      on_exit(fn -> File.rm(path) end)
      {:ok, handle: handle}
    end

    test "a page names the next offset and remaining lines", %{handle: handle} do
      assert {:ok, out} =
               ExpandOutput.execute(%{"handle" => handle, "offset" => 1, "limit" => 100})

      assert out =~ "Lines 1-100 of 300"
      assert out =~ "Next page: expand_output with offset=101"
      assert out =~ "200 lines remaining"
    end

    test "the last page reports end of output", %{handle: handle} do
      assert {:ok, out} =
               ExpandOutput.execute(%{"handle" => handle, "offset" => 250, "limit" => 100})

      assert out =~ "Lines 250-300 of 300"
      assert out =~ "End of stored output"
      refute out =~ "Next page"
    end
  end

  describe "file_read unchanged dedup" do
    setup do
      FileState.reset()
      sid = "fs-dedup-#{System.unique_integer([:positive])}"
      ctx = %UseContext{session_id: sid, permission_tier: :full}
      path = Path.join(System.tmp_dir!(), "osa_dedup_#{System.unique_integer([:positive])}.txt")
      File.write!(path, String.duplicate("alpha beta gamma\n", 40))
      on_exit(fn -> File.rm(path) end)
      {:ok, ctx: ctx, path: path}
    end

    test "re-reading an unchanged file returns a short notice instead of the bytes", %{
      ctx: ctx,
      path: path
    } do
      assert {:ok, first} = FileRead.execute(%{"path" => path}, ctx)
      assert first =~ "alpha beta gamma"

      assert {:ok, second} = FileRead.execute(%{"path" => path}, ctx)
      assert second =~ "UNCHANGED since you last read it"
      assert byte_size(second) < byte_size(first)

      # The escape hatch still returns the real bytes.
      assert {:ok, resent} = FileRead.execute(%{"path" => path, "resend" => true}, ctx)
      assert resent =~ "alpha beta gamma"
    end

    test "a changed file returns real content again", %{ctx: ctx, path: path} do
      assert {:ok, _} = FileRead.execute(%{"path" => path}, ctx)

      File.write!(path, "changed content\n")
      File.touch!(path, {{2035, 1, 1}, {0, 0, 0}})

      assert {:ok, second} = FileRead.execute(%{"path" => path}, ctx)
      assert second =~ "changed content"
      refute second =~ "UNCHANGED"
    end
  end
end
