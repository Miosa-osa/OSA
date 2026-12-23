defmodule OptimalSystemAgent.Tools.Builtins.ScriptTest do
  use ExUnit.Case, async: false

  alias OptimalSystemAgent.Tools.Builtins.Script.{Prompt, Runner, Tool}
  alias OptimalSystemAgent.Tools.UseContext

  @catalog [
    %{name: "echo", description: "Echo back a value", parameters: %{}},
    %{name: "add", description: "Add two numbers", parameters: %{}},
    %{name: "fail", description: "Always fails", parameters: %{}}
  ]

  defp executor do
    fn
      "echo", %{"value" => v} -> {:ok, v}
      "add", %{"a" => a, "b" => b} -> {:ok, a + b}
      "fail", _ -> {:error, "boom"}
      "slow", _ -> Process.sleep(500) && {:ok, "late"}
      name, _ -> {:error, "unknown tool #{name}"}
    end
  end

  describe "Runner.run/2" do
    test "returns the value returned by the script" do
      assert {:ok, %{output: "42", tool_calls: 0}} =
               Runner.run("return 21 * 2", executor: executor(), catalog: @catalog)
    end

    test "captures print and console.log output" do
      code = """
      print("hello", "world");
      console.log("second");
      return { ok: true };
      """

      assert {:ok, %{output: output}} =
               Runner.run(code, executor: executor(), catalog: @catalog)

      assert output =~ "hello world"
      assert output =~ "second"
      assert output =~ ~s({"ok":true})
    end

    test "calls tools by name through the bridge" do
      code = """
      const a = await tools.echo({ value: "hi" });
      const b = await tools.add({ a: 2, b: 3 });
      return a + "-" + b;
      """

      assert {:ok, %{output: "hi-5", tool_calls: 2}} =
               Runner.run(code, executor: executor(), catalog: @catalog)
    end

    test "tools.call and Promise.all batch independent calls" do
      code = """
      const [a, b, c] = await Promise.all([
        tools.call("echo", { value: "one" }),
        tools.echo({ value: "two" }),
        tools.add({ a: 10, b: 5 })
      ]);
      return [a, b, c].join(",");
      """

      assert {:ok, %{output: "one,two,15", tool_calls: 3}} =
               Runner.run(code, executor: executor(), catalog: @catalog)
    end

    test "tools.list and tools.search expose the catalog" do
      code = """
      const names = tools.list().map((t) => t.name);
      const hits = tools.search("add").map((t) => t.name);
      return names.join(",") + "|" + hits.join(",");
      """

      assert {:ok, %{output: "echo,add,fail|add"}} =
               Runner.run(code, executor: executor(), catalog: @catalog)
    end

    test "tool errors reject and can be caught" do
      code = """
      try {
        await tools.fail({});
        return "unexpected";
      } catch (e) {
        return "caught:" + e.message;
      }
      """

      assert {:ok, %{output: "caught:boom", tool_calls: 1}} =
               Runner.run(code, executor: executor(), catalog: @catalog)
    end

    test "uncaught tool errors surface as script errors" do
      assert {:error, "Script error: boom"} =
               Runner.run("await tools.fail({}); return 1;",
                 executor: executor(),
                 catalog: @catalog
               )
    end

    test "unknown tool rejects" do
      code = """
      try { await tools.nope({}); } catch (e) { return e.message; }
      """

      assert {:ok, %{output: "Unknown tool: nope"}} =
               Runner.run(code, executor: executor(), catalog: @catalog)
    end

    test "script cannot call itself" do
      code = """
      try { await tools.call("script", { code: "return 1" }); return "bad"; }
      catch (e) { return e.message; }
      """

      assert {:ok, %{output: output}} =
               Runner.run(code, executor: executor(), catalog: @catalog)

      assert output =~ "cannot be called from a script"
    end

    test "truncates long final output with head and tail" do
      code = """
      print("A".repeat(200) + "MIDDLE" + "Z".repeat(200));
      """

      assert {:ok, %{output: output, truncated?: true, raw_output_chars: 406}} =
               Runner.run(code,
                 executor: executor(),
                 catalog: @catalog,
                 max_output_chars: 100
               )

      assert output =~ "[truncated"
      assert String.starts_with?(output, "AAAA")
      assert String.ends_with?(output, "ZZZZ")
    end

    test "caps tool calls" do
      code = """
      for (let i = 0; i < 5; i++) { await tools.echo({ value: String(i) }); }
      return "done";
      """

      assert {:error, msg} =
               Runner.run(code,
                 executor: executor(),
                 catalog: @catalog,
                 max_tool_calls: 2
               )

      assert msg =~ "maximum of 2 tool calls"
    end

    test "synchronous infinite loop hits the timeout" do
      assert {:error, msg} =
               Runner.run("while (true) {}",
                 executor: executor(),
                 catalog: @catalog,
                 timeout_ms: 250
               )

      assert msg =~ "timed out" or msg =~ "Script error"
    end

    test "async hang hits the wall-clock timeout" do
      code = """
      await tools.call("slow", {});
      return "late";
      """

      assert {:error, msg} =
               Runner.run(code,
                 executor: executor(),
                 catalog: @catalog,
                 timeout_ms: 250
               )

      assert msg =~ "timed out after 250ms"
    end

    test "sandbox has no filesystem, process, require, eval or network access" do
      code = """
      const checks = {
        require: typeof require,
        process: typeof process,
        module: typeof module,
        fetch: typeof fetch,
        setTimeout: typeof setTimeout,
        evalBlocked: false
      };
      try { (function(){}).constructor("return process")(); } catch (e) { checks.evalBlocked = true; }
      return checks;
      """

      assert {:ok, %{output: output}} =
               Runner.run(code, executor: executor(), catalog: @catalog)

      assert output =~ ~s("require":"undefined")
      assert output =~ ~s("process":"undefined")
      assert output =~ ~s("module":"undefined")
      assert output =~ ~s("fetch":"undefined")
      assert output =~ ~s("setTimeout":"undefined")
      assert output =~ ~s("evalBlocked":true)
    end

    test "does not inherit secret environment variables or NODE_OPTIONS" do
      System.put_env("OSA_SCRIPT_TEST_SECRET", "super-secret")
      System.put_env("NODE_OPTIONS", "--require /tmp/evil.js")

      on_exit(fn ->
        System.delete_env("OSA_SCRIPT_TEST_SECRET")
        System.delete_env("NODE_OPTIONS")
      end)

      # Even if process were reachable, its env is scrubbed.
      code =
        "return typeof process === 'undefined' ? 'no-process' : process.env.OSA_SCRIPT_TEST_SECRET;"

      assert {:ok, %{output: "no-process"}} =
               Runner.run(code, executor: executor(), catalog: @catalog)
    end

    test "empty script returns empty output" do
      assert {:ok, %{output: ""}} =
               Runner.run("", executor: executor(), catalog: @catalog)
    end

    test "syntax errors surface clearly" do
      assert {:error, "Script error: " <> _} =
               Runner.run("return (", executor: executor(), catalog: @catalog)
    end
  end

  describe "truncate_output/2" do
    test "keeps short output untouched" do
      assert Runner.truncate_output("short", 100) == %{output: "short", truncated?: false}
    end

    test "middle-truncates long output" do
      out = String.duplicate("x", 1000)
      result = Runner.truncate_output(out, 100)
      assert result.truncated?
      assert result.output =~ "[truncated 900 chars]"
      assert String.starts_with?(result.output, "xxxx")
      assert String.ends_with?(result.output, "xxxx")
    end
  end

  describe "Tool" do
    test "declarations" do
      assert Tool.name() == "script"
      assert "code_mode" in Tool.aliases()
      assert Tool.should_defer?() == false
      assert Tool.always_load?() == false
      assert Tool.read_only?(%{}, UseContext.empty()) == false
      assert Tool.destructive?(%{}, UseContext.empty()) == false
      refute Tool.open_world?(%{}, UseContext.empty()) == false
      assert Tool.parameters()["required"] == ["code"]
      assert Tool.description() =~ "sandboxed"
    end

    test "prompt section is clear and documents the bridge" do
      prompt = Prompt.render()
      assert prompt =~ "Script mode"
      assert prompt =~ "tools.<tool_name>"
      assert prompt =~ "tools.list()"
      assert prompt =~ "Promise.all"
      assert prompt =~ "sandbox"
      assert prompt =~ "timeout"
    end

    test "validate_input rejects missing or empty code" do
      assert {:error, _, _} = Tool.validate_input(%{}, UseContext.empty())
      assert {:error, _, _} = Tool.validate_input(%{"code" => ""}, UseContext.empty())
      assert {:error, _, _} = Tool.validate_input(%{"code" => 123}, UseContext.empty())
      assert {:ok, _} = Tool.validate_input(%{"code" => "return 1"}, UseContext.empty())
    end

    test "execute returns output and metadata" do
      ctx = %UseContext{
        session_id: "script-test-#{System.unique_integer([:positive])}",
        permission_tier: :full
      }

      assert {:ok, output, meta} =
               Tool.execute(%{"code" => "print('hi'); return 7;"}, ctx)

      assert output =~ "hi"
      assert output =~ "7"
      assert meta.tool_calls == 0
      assert is_integer(meta.duration_ms)
      refute meta.truncated
    end

    test "execute can call a real registered OSA tool through the bridge" do
      ctx = %UseContext{
        session_id: "script-real-#{System.unique_integer([:positive])}",
        permission_tier: :full
      }

      code = """
      const res = await tools.call("tool_search", { query: "file_read" });
      return String(res).includes("file_read") ? "found" : String(res).slice(0, 80);
      """

      assert {:ok, "found", meta} = Tool.execute(%{"code" => code}, ctx)
      assert meta.tool_calls == 1
    end

    test "default catalog excludes script itself" do
      catalog = Runner.default_catalog()
      names = Enum.map(catalog, & &1.name)
      refute "script" in names
      assert "file_read" in names
      assert "exec_command" in names
      assert "apply_patch" in names
    end
  end
end
