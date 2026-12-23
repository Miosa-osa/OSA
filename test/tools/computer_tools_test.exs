defmodule OptimalSystemAgent.Tools.Builtins.ComputerToolsTest do
  use ExUnit.Case, async: false

  alias OptimalSystemAgent.Agent.Loop.VerificationEvidence

  alias OptimalSystemAgent.Tools.Builtins.Computer.{
    CallUser,
    ExecuteJavascript,
    Finished,
    GetUrl,
    OpenUrl,
    PlanActions,
    ReadText,
    WaitForText
  }

  alias OptimalSystemAgent.Tools.Registry
  alias OptimalSystemAgent.Tools.UseContext

  setup do
    prev_platform = Application.get_env(:optimal_system_agent, :computer_use_platform)
    Application.put_env(:optimal_system_agent, :computer_use_platform, :unknown)

    on_exit(fn ->
      if prev_platform == nil do
        Application.delete_env(:optimal_system_agent, :computer_use_platform)
      else
        Application.put_env(:optimal_system_agent, :computer_use_platform, prev_platform)
      end
    end)

    :ok
  end

  describe "computer.plan_actions" do
    test "returns an ordered action skeleton" do
      assert {:ok, result} =
               PlanActions.execute(%{"goal" => "Open settings and toggle dark mode"})

      assert result.goal == "Open settings and toggle dark mode"
      assert result.phase == "execute"
      assert [%{action: "computer_use", args: %{"action" => "get_tree"}} | _] = result.actions
      assert length(result.actions) == 4
      assert result.summary =~ "Goal: Open settings"
    end

    test "honours max_steps and validates input" do
      assert {:ok, %{actions: actions}} =
               PlanActions.execute(%{"goal" => "x", "max_steps" => 2})

      assert length(actions) == 2

      assert {:error, msg, _} = PlanActions.validate_input(%{"goal" => " "}, %UseContext{})
      assert msg =~ "goal"

      assert {:error, msg, _} =
               PlanActions.validate_input(%{"goal" => "x", "max_steps" => 99}, %UseContext{})

      assert msg =~ "max_steps"
    end
  end

  describe "computer.finished" do
    setup do
      Process.delete(:osa_halt)
      Process.delete(:osa_tool_metadata)
      session_id = "finished_test_#{:erlang.unique_integer([:positive])}"
      VerificationEvidence.reset(session_id)
      on_exit(fn -> VerificationEvidence.reset(session_id) end)
      {:ok, session_id: session_id}
    end

    test "returns the halt tuple, sets :osa_halt, and tags metadata", %{session_id: sid} do
      ctx = UseContext.new(%{session_id: sid})

      assert {:halt, :finished, payload} =
               Finished.execute(%{"summary" => "Changed the setting", "artifacts" => []}, ctx)

      assert payload.summary == "Changed the setting"
      assert payload.artifacts == []
      assert Process.get(:osa_halt) == {:finished, payload}
      assert Process.get(:osa_tool_metadata) == %{halt_kind: :finished}
    end

    test "verifies URL artifacts and written-file artifacts, flags unconfirmed files", %{
      session_id: sid
    } do
      VerificationEvidence.record(sid, %{
        tool: "file_write",
        args: %{"path" => "/tmp/report.txt"},
        success: true
      })

      declared = [
        %{"label" => "Report", "url" => "/tmp/report.txt"},
        %{"label" => "Site", "url" => "https://example.test"},
        %{"label" => "Ghost", "url" => "/tmp/never-written.txt"}
      ]

      {verified, unverified} = Finished.verified_artifacts(sid, declared)
      assert Enum.map(verified, & &1["label"]) == ["Report", "Site"]
      assert Enum.map(unverified, & &1["label"]) == ["Ghost"]

      ctx = UseContext.new(%{session_id: sid})

      assert {:halt, :finished, payload} =
               Finished.execute(%{"summary" => "Done", "artifacts" => declared}, ctx)

      assert payload.summary =~ "Not confirmed"
      assert payload.summary =~ "Ghost"
    end

    test "rejects empty or missing summary" do
      assert {:error, msg, _} = Finished.validate_input(%{"summary" => ""}, %UseContext{})
      assert msg =~ "non-empty"
      assert {:error, _} = Finished.execute(%{"summary" => ""})
      assert {:error, _} = Finished.execute(%{})
    end
  end

  describe "computer.call_user" do
    test "validates the question and options" do
      assert {:error, msg, _} = CallUser.validate_input(%{"question" => ""}, %UseContext{})
      assert msg =~ "non-empty"

      assert {:error, msg, _} =
               CallUser.validate_input(
                 %{"question" => "Which?", "options" => [1, 2]},
                 %UseContext{}
               )

      assert msg =~ "options"
    end

    test "surfaces through the ask_user flow (refusal when questions are off)" do
      ctx = UseContext.new(%{session_id: "call_user_test_#{:erlang.unique_integer([:positive])}"})

      assert {:ok, answer} =
               CallUser.execute(%{"question" => "Which account should I use?"}, ctx)

      assert is_binary(answer)
    end
  end

  describe "computer.open_url" do
    setup do
      prev = Application.get_env(:optimal_system_agent, :computer_open_url)

      on_exit(fn ->
        if prev == nil,
          do: Application.delete_env(:optimal_system_agent, :computer_open_url),
          else: Application.put_env(:optimal_system_agent, :computer_open_url, prev)
      end)

      :ok
    end

    test "validates URLs" do
      assert {:error, msg, _} = OpenUrl.validate_input(%{"url" => "ftp://x"}, %UseContext{})
      assert msg =~ "http"

      assert {:ok, _} = OpenUrl.validate_input(%{"url" => "https://example.test"}, %UseContext{})
    end

    test "uses the configured hook and reports opened" do
      parent = self()

      Application.put_env(:optimal_system_agent, :computer_open_url, fn url ->
        send(parent, {:opened, url})
        :ok
      end)

      assert {:ok, msg} = OpenUrl.execute(%{"url" => "https://example.test/path"})
      assert msg =~ "Opened https://example.test/path"
      assert_receive {:opened, "https://example.test/path"}
    end

    test "degrades honestly when the system opener is disabled" do
      Application.delete_env(:optimal_system_agent, :computer_open_url)
      refute OptimalSystemAgent.Utils.Browser.enabled?()

      assert {:ok, msg} = OpenUrl.execute(%{"url" => "https://example.test/disabled"})
      assert msg =~ "https://example.test/disabled"
    end
  end

  describe "computer.get_url" do
    test "extracts URL from an address bar element" do
      elements = [
        %{role: "button", name: "Back", value: ""},
        %{
          role: "textfield",
          name: "Address and search bar",
          value: "https://example.test/docs?x=1"
        }
      ]

      assert GetUrl.extract_url(elements) == "https://example.test/docs?x=1"
    end

    test "handles string keys and adds a scheme for address-bar values" do
      elements = [
        %{"role" => "combobox", "name" => "Address", "value" => "example.org/page"}
      ]

      assert GetUrl.extract_url(elements) == "https://example.org/page"
    end

    test "returns nil when no URL is present and execute is honest without an adapter" do
      assert GetUrl.extract_url([%{role: "button", name: "Save", value: ""}]) == nil

      assert {:ok, %{url: nil, note: note}} = GetUrl.execute(%{})
      assert note =~ "adapter" or note =~ "Accessibility"
    end
  end

  describe "computer.execute_javascript" do
    setup do
      prev = Application.get_env(:optimal_system_agent, :computer_js_executor)

      on_exit(fn ->
        if prev == nil,
          do: Application.delete_env(:optimal_system_agent, :computer_js_executor),
          else: Application.put_env(:optimal_system_agent, :computer_js_executor, prev)
      end)

      :ok
    end

    test "returns a clear CDP error when no backend is configured" do
      Application.delete_env(:optimal_system_agent, :computer_js_executor)

      assert {:error, msg} = ExecuteJavascript.execute(%{"js_source" => "document.title"})
      assert msg =~ "CDP"
      assert msg =~ "browser"
    end

    test "runs through the configured executor hook" do
      Application.put_env(:optimal_system_agent, :computer_js_executor, fn src ->
        {:ok, "title:#{String.length(src)}"}
      end)

      assert {:ok, %{result: "title:14"}} =
               ExecuteJavascript.execute(%{"js_source" => "document.title"})
    end

    test "validates input size and presence" do
      assert {:error, msg, _} = ExecuteJavascript.validate_input(%{}, %UseContext{})
      assert msg =~ "js_source"

      assert {:error, msg, _} =
               ExecuteJavascript.validate_input(
                 %{"js_source" => String.duplicate("a", 20_000)},
                 %UseContext{}
               )

      assert msg =~ "limit"
    end
  end

  describe "computer.read_text" do
    setup do
      prev = Application.get_env(:optimal_system_agent, :computer_ocr)

      on_exit(fn ->
        if prev == nil,
          do: Application.delete_env(:optimal_system_agent, :computer_ocr),
          else: Application.put_env(:optimal_system_agent, :computer_ocr, prev)
      end)

      :ok
    end

    test "validates the region" do
      assert {:error, msg, _} = ReadText.validate_input(%{"x" => 0}, %UseContext{})
      assert msg =~ "x, y, width, height"

      assert {:error, msg, _} =
               ReadText.validate_input(
                 %{"x" => -1, "y" => 0, "width" => 10, "height" => 10},
                 %UseContext{}
               )

      assert msg =~ "0..1000"
    end

    test "scales normalized regions to pixels" do
      scaled =
        ReadText.scale_region(%{x: 500, y: 250, width: 500, height: 500}, %{
          width: 2000,
          height: 1000
        })

      assert scaled.x == 1000
      assert scaled.y == 250
      assert scaled.width == 1000
      assert scaled.height == 500
    end

    test "uses the configured OCR hook" do
      Application.put_env(:optimal_system_agent, :computer_ocr, fn region ->
        assert region.x == 100
        {:ok, "Hello world"}
      end)

      assert {:ok, result} =
               ReadText.execute(%{"x" => 100, "y" => 100, "width" => 500, "height" => 200})

      assert result.text == "Hello world"
      assert result.available == true
      assert result.x_norm == 100
    end

    test "returns an honest stub when no OCR is available" do
      Application.delete_env(:optimal_system_agent, :computer_ocr)

      assert {:ok, result} =
               ReadText.execute(%{"x" => 0, "y" => 0, "width" => 1000, "height" => 1000})

      assert result.text == ""
      assert result.available == false
      assert result.note =~ "OCR is not available"
    end
  end

  describe "computer.wait_for_text" do
    setup do
      prev = Application.get_env(:optimal_system_agent, :computer_ocr)

      on_exit(fn ->
        if prev == nil,
          do: Application.delete_env(:optimal_system_agent, :computer_ocr),
          else: Application.put_env(:optimal_system_agent, :computer_ocr, prev)
      end)

      :ok
    end

    test "returns found as soon as the text appears" do
      Application.put_env(:optimal_system_agent, :computer_ocr, fn _region ->
        {:ok, "Login successful"}
      end)

      assert {:ok, %{found: true}} =
               WaitForText.execute(%{
                 "text" => "login SUCCESS",
                 "timeout_ms" => 500,
                 "poll_ms" => 20
               })
    end

    test "polls until the text appears" do
      counter = :counters.new(1, [])
      parent = self()

      Application.put_env(:optimal_system_agent, :computer_ocr, fn _region ->
        :counters.add(counter, 1, 1)
        n = :counters.get(counter, 1)
        send(parent, {:poll, n})
        {:ok, if(n >= 2, do: "Ready", else: "Loading")}
      end)

      assert {:ok, %{found: true}} =
               WaitForText.execute(%{"text" => "Ready", "timeout_ms" => 500, "poll_ms" => 10})

      assert_received {:poll, 1}
      assert_received {:poll, 2}
    end

    test "times out with found false" do
      Application.put_env(:optimal_system_agent, :computer_ocr, fn _region -> {:ok, "Never"} end)

      assert {:ok, %{found: false, note: "timeout"}} =
               WaitForText.execute(%{"text" => "missing", "timeout_ms" => 50, "poll_ms" => 10})
    end

    test "returns immediately with an honest note when OCR is unavailable" do
      Application.delete_env(:optimal_system_agent, :computer_ocr)

      assert {:ok, %{found: false, available: false, note: note}} =
               WaitForText.execute(%{"text" => "anything", "timeout_ms" => 5000})

      assert note =~ "OCR is not available"
    end

    test "validates timeout and poll interval" do
      assert {:error, msg, _} =
               WaitForText.validate_input(
                 %{"text" => "x", "timeout_ms" => 99_999},
                 %UseContext{}
               )

      assert msg =~ "timeout_ms"
    end
  end

  describe "registry wiring" do
    test "the computer.* tools are registered under their dotted names" do
      assert Registry.module_for("computer.plan_actions") == PlanActions
      assert Registry.module_for("computer.finished") == Finished
      assert Registry.module_for("computer.call_user") == CallUser
      assert Registry.module_for("computer.open_url") == OpenUrl
      assert Registry.module_for("computer.get_url") == GetUrl
      assert Registry.module_for("computer.execute_javascript") == ExecuteJavascript
      assert Registry.module_for("computer.read_text") == ReadText
      assert Registry.module_for("computer.wait_for_text") == WaitForText
    end

    test "registry execute runs plan_actions through the structured pipeline" do
      assert {:ok, %{actions: actions}} =
               Registry.execute("computer.plan_actions", %{"goal" => "Open the browser"})

      assert is_list(actions)
      assert length(actions) == 4
    end
  end
end
