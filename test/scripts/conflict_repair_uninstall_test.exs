defmodule OptimalSystemAgent.Scripts.ConflictRepairUninstallTest do
  use ExUnit.Case, async: true

  @tag timeout: 120_000
  test "source and prebuilt launchers handle conflicts, repair, and uninstall cleanly" do
    bash = System.find_executable("bash") || flunk("bash is required for launcher tests")
    script = Path.expand("../shell/osa_conflict_repair_uninstall_test.sh", __DIR__)
    {output, status} = System.cmd(bash, [script], stderr_to_stdout: true)
    assert status == 0, output
  end
end
