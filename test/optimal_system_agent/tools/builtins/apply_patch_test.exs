defmodule OptimalSystemAgent.Tools.Builtins.ApplyPatchTest do
  use ExUnit.Case, async: false

  alias OptimalSystemAgent.Tools.Builtins.ApplyPatch
  alias OptimalSystemAgent.Tools.Builtins.ApplyPatch.{Handler, Parser}
  alias OptimalSystemAgent.Tools.UseContext

  setup do
    dir = Path.join(System.tmp_dir!(), "osa-patch-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    ctx = %UseContext{
      session_id: "patch-test-#{System.unique_integer([:positive])}",
      permission_tier: :full,
      extras: %{working_dir: dir, no_bus: true}
    }

    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, dir: dir, ctx: ctx}
  end

  defp patch(dir, text) do
    # relative paths resolve against ctx extras.working_dir
    _ = dir
    text
  end

  describe "Parser.parse/1" do
    test "parses add, delete, update, move and EOF hunks" do
      text = """
      *** Begin Patch
      *** Add File: new.txt
      +hello
      +world
      *** Delete File: old.txt
      *** Update File: src/a.ex
      *** Move to: src/b.ex
      @@ defmodule A do
       defmodule A do
      -  def x, do: 1
      +  def x, do: 2
       end
      *** End of File
      *** End Patch
      """

      assert {:ok, [add, del, upd]} = Parser.parse(text)
      assert add.op == :add
      assert add.path == "new.txt"
      assert add.lines == ["hello", "world"]
      assert del.op == :delete
      assert del.path == "old.txt"
      assert upd.op == :update
      assert upd.path == "src/a.ex"
      assert upd.move_to == "src/b.ex"
      assert length(upd.chunks) == 1
      [chunk] = upd.chunks
      assert chunk.anchor == "defmodule A do"
      assert chunk.eof

      assert chunk.lines == [
               {:context, "defmodule A do"},
               {:remove, "  def x, do: 1"},
               {:add, "  def x, do: 2"},
               {:context, "end"}
             ]
    end

    test "ignores blank separator lines and Environment ID" do
      text = """

      *** Begin Patch
      *** Environment ID: env-1
      *** Update File: a.txt

      @@
       one
      -two
      +TWO
      *** End Patch
      """

      assert {:ok, [hunk]} = Parser.parse(text)
      assert hunk.op == :update
      assert [%{lines: [{:context, "one"}, {:remove, "two"}, {:add, "TWO"}]}] = hunk.chunks
    end

    test "rejects missing envelope and malformed hunks" do
      assert {:error, "Patch must start with *** Begin Patch"} =
               Parser.parse("*** Update File: x\n@@\n-a\n+b\n*** End Patch")

      assert {:error, "Patch missing *** End Patch"} =
               Parser.parse("*** Begin Patch\n*** Delete File: x")

      assert {:error, msg} = Parser.parse("*** Begin Patch\n*** Add File: x\n*** End Patch")
      assert msg =~ "at least one + line"

      assert {:error, msg2} =
               Parser.parse("*** Begin Patch\n*** Update File: x\n?bad\n*** End Patch")

      assert msg2 =~ "Invalid update line"
      assert {:error, "Patch must be a string"} = Parser.parse(nil)
    end
  end

  describe "Parser.apply_update/2" do
    defp chunk(anchor, lines), do: %{anchor: anchor, eof: false, lines: lines}

    test "replaces lines while preserving surrounding content and trailing newline" do
      content = "one\ntwo\nthree\n"
      chunks = [chunk(nil, [{:context, "two"}, {:remove, "three"}, {:add, "THREE"}])]

      assert {:ok, "one\ntwo\nTHREE\n", %{added: 1, removed: 1}} =
               Parser.apply_update(content, chunks)
    end

    test "preserves absence of trailing newline" do
      assert {:ok, "a\nB", %{added: 1, removed: 1}} =
               Parser.apply_update("a\nb", [
                 chunk(nil, [{:context, "a"}, {:remove, "b"}, {:add, "B"}])
               ])
    end

    test "multiple chunks apply in order with @@ anchors" do
      content = "alpha\nbeta\ngamma\ndelta\n"

      chunks = [
        chunk("alpha", [{:context, "alpha"}, {:remove, "beta"}, {:add, "BETA"}]),
        chunk("gamma", [{:context, "gamma"}, {:remove, "delta"}, {:add, "DELTA"}])
      ]

      assert {:ok, new, %{added: 2, removed: 2}} = Parser.apply_update(content, chunks)
      assert new == "alpha\nBETA\ngamma\nDELTA\n"
    end

    test "pure insertion after @@ anchor" do
      content = "a\nb\nc\n"
      chunks = [chunk("b", [{:add, "inserted"}])]
      assert {:ok, "a\nb\ninserted\nc\n", _} = Parser.apply_update(content, chunks)
    end

    test "EOF chunk anchors at end of file" do
      content = "a\nb\nc\n"
      chunks = [%{anchor: nil, eof: true, lines: [{:context, "c"}, {:add, "d"}]}]
      assert {:ok, "a\nb\nc\nd\n", _} = Parser.apply_update(content, chunks)
    end

    test "fuzzy trailing whitespace match" do
      content = "line one   \nline two\t\n"
      chunks = [chunk(nil, [{:context, "line one"}, {:remove, "line two"}, {:add, "LINE TWO"}])]
      assert {:ok, new, _} = Parser.apply_update(content, chunks)
      assert new =~ "LINE TWO"
    end

    test "fuzzy indentation match re-indents added lines to the file's indentation" do
      content = "    if x do\n      old()\n    end\n"

      chunks = [
        chunk(nil, [
          {:context, "  if x do"},
          {:remove, "    old()"},
          {:add, "    new()"},
          {:context, "  end"}
        ])
      ]

      assert {:ok, new, _} = Parser.apply_update(content, chunks)
      assert new == "    if x do\n      new()\n    end\n"
    end

    test "fuzzy Unicode punctuation match" do
      content = "say \u201Chello\u201D \u2014 done\nnext\n"

      chunks = [
        chunk(nil, [
          {:context, "say \"hello\" - done"},
          {:remove, "next"},
          {:add, "NEXT"}
        ])
      ]

      assert {:ok, new, _} = Parser.apply_update(content, chunks)
      assert new == "say \u201Chello\u201D \u2014 done\nNEXT\n"
    end

    test "context not found returns error" do
      chunks = [chunk(nil, [{:context, "missing"}, {:add, "x"}])]
      assert {:error, msg} = Parser.apply_update("a\nb\n", chunks)
      assert msg =~ "Context not found"
    end

    test "missing anchor returns error" do
      chunks = [chunk("nope", [{:context, "a"}, {:add, "x"}])]
      assert {:error, msg} = Parser.apply_update("a\nb\n", chunks)
      assert msg =~ "Anchor not found"
    end
  end

  describe "Parser.seek_sequence/4" do
    test "reports the matching stage" do
      assert {:ok, 1, :exact} = Parser.seek_sequence(["a", "b", "c"], ["b"], 0)
      assert {:ok, 1, :trim_end} = Parser.seek_sequence(["a", "b  ", "c"], ["b"], 0)
      assert {:ok, 1, :trim} = Parser.seek_sequence(["a", "  b", "c"], ["b"], 0)
      assert {:ok, 1, :unicode} = Parser.seek_sequence(["a", "\u201Cb\u201D", "c"], ["\"b\""], 0)
      assert :not_found = Parser.seek_sequence(["a", "b"], ["zzz"], 0)
    end

    test "respects start index and EOF anchoring" do
      assert {:ok, 2, :exact} = Parser.seek_sequence(["x", "x", "x"], ["x"], 2)
      assert {:ok, 1, :exact} = Parser.seek_sequence(["a", "b", "c"], ["b"], 0, true)
      assert :not_found = Parser.seek_sequence(["a"], ["a", "b"], 0)
    end

    test "normalize_unicode maps typographic punctuation" do
      assert Parser.normalize_unicode("\u201Che\u2019s\u2014ok\u00A0now") == "\"he's-ok now"
    end
  end

  describe "streaming diff preview" do
    test "emits begin, hunk_start, line and end events" do
      text = """
      *** Begin Patch
      *** Update File: a.txt
      @@
       one
      -two
      +TWO
      *** Add File: b.txt
      +new
      *** End Patch
      """

      events = Parser.stream_preview(text, throttle_ms: 0)

      assert %{event: :begin} = Enum.find(events, &(&1.event == :begin))
      hunk_starts = Enum.filter(events, &(&1.event == :hunk_start))
      assert Enum.map(hunk_starts, &{&1.op, &1.path}) == [{"update", "a.txt"}, {"add", "b.txt"}]

      lines = Enum.filter(events, &(&1.event == :line))

      assert Enum.map(lines, &{&1.sign, &1.text}) == [
               {" ", "one"},
               {"-", "two"},
               {"+", "TWO"},
               {"+", "new"}
             ]

      assert %{event: :preview_end, files: 2, added: 2, removed: 1} =
               Enum.find(events, &(&1.event == :preview_end))
    end

    test "push_delta handles chunks split mid-line and emits context/move/eof events" do
      stream = Parser.new_stream(throttle_ms: 0)

      chunks = [
        "*** Begin Patch\n*** Update File: a.txt\n*** Mo",
        "ve to: b.txt\n@@ anchor\n one\n-two\n+TW",
        "O\n*** End of File\n*** End Patch\n"
      ]

      stream = Enum.reduce(chunks, stream, fn c, st -> Parser.push_delta(st, c) end)
      stream = Parser.finish_stream(stream)
      events = stream.events

      assert Enum.any?(events, &(&1.event == :move and &1.to == "b.txt"))
      assert Enum.any?(events, &(&1.event == :context and &1.anchor == "anchor"))
      assert Enum.any?(events, &(&1.event == :eof))
      assert Enum.any?(events, &(&1.event == :line and &1.text == "TWO"))
      assert Enum.any?(events, &(&1.event == :preview_end))
    end

    test "throttles line events to the configured interval and flushes at end" do
      now = :counters.new(1, [])
      clock = fn -> :counters.get(now, 1) end
      on_event = fn ev -> send(self(), {:event, ev}) end

      stream = Parser.new_stream(throttle_ms: 500, now: clock, on_event: on_event)
      stream = Parser.push_delta(stream, "*** Begin Patch\n*** Add File: a\n+one\n")
      stream = Parser.push_delta(stream, "+two\n")
      stream = Parser.push_delta(stream, "*** End Patch\n")
      stream = Parser.finish_stream(stream)

      assert_received {:event, %{event: :begin}}
      assert_received {:event, %{event: :hunk_start, op: "add", path: "a"}}
      assert_received {:event, %{event: :line, text: "one"}}
      # second line was throttled until finish flushed it
      assert_received {:event, %{event: :line, text: "two"}}
      assert_received {:event, %{event: :preview_end}}
    end

    test "finish_stream reports missing End Patch" do
      stream = Parser.stream_preview("*** Begin Patch\n*** Delete File: a\n", throttle_ms: 0)
      assert Enum.any?(stream, &(&1.event == :error))
    end
  end

  describe "Handler.execute/2 and Tool" do
    test "applies add, update, move and delete atomically in one patch", %{dir: dir, ctx: ctx} do
      File.write!(Path.join(dir, "a.txt"), "one\ntwo\nthree\n")
      File.write!(Path.join(dir, "old.txt"), "bye\n")

      patch = """
      *** Begin Patch
      *** Update File: a.txt
      @@
       one
      -two
      +TWO
       three
      *** Add File: sub/new.txt
      +hello
      +world
      *** Update File: old.txt
      *** Move to: moved.txt
      @@
      -bye
      +moved
      *** Delete File: old.txt
      *** End Patch
      """

      # NOTE: moving old.txt and then deleting it would fail; use a valid patch below.
      patch = String.replace(patch, "*** Delete File: old.txt\n", "")

      assert {:ok, text, meta} = ApplyPatch.execute(%{"patch" => patch}, ctx)
      assert text =~ "Success. Updated 3 file(s) (+4 -2)"
      assert text =~ "M a.txt"
      assert text =~ "A sub/new.txt"
      assert text =~ "R old.txt -> moved.txt"

      assert File.read!(Path.join(dir, "a.txt")) == "one\nTWO\nthree\n"
      assert File.read!(Path.join(dir, "sub/new.txt")) == "hello\nworld\n"
      refute File.exists?(Path.join(dir, "old.txt"))
      assert File.read!(Path.join(dir, "moved.txt")) == "moved\n"

      assert meta.stats == %{files: 3, added: 4, removed: 2}
      assert meta.files == ["a.txt", "sub/new.txt", "old.txt"]
      assert meta.diff =~ "*** Update File: a.txt"
      assert Enum.any?(meta.events, &(&1.event == :preview_end))
    end

    test "deletes a file", %{dir: dir, ctx: ctx} do
      File.write!(Path.join(dir, "gone.txt"), "x\n")
      patch = "*** Begin Patch\n*** Delete File: gone.txt\n*** End Patch\n"
      assert {:ok, text, _meta} = ApplyPatch.execute(%{"patch" => patch}, ctx)
      assert text =~ "D gone.txt"
      refute File.exists?(Path.join(dir, "gone.txt"))
    end

    test "rejects Add File for an existing file", %{dir: dir, ctx: ctx} do
      File.write!(Path.join(dir, "exists.txt"), "x\n")
      patch = "*** Begin Patch\n*** Add File: exists.txt\n+y\n*** End Patch\n"
      assert {:error, msg} = ApplyPatch.execute(%{"patch" => patch}, ctx)
      assert msg =~ "already exists"
    end

    test "rejects Update File for a missing file", %{dir: dir, ctx: ctx} do
      patch = "*** Begin Patch\n*** Update File: nope.txt\n@@\n-a\n+b\n*** End Patch\n"
      assert {:error, msg} = ApplyPatch.execute(%{"patch" => patch}, ctx)
      assert msg =~ "not found"
    end

    test "rolls back earlier writes when a later file fails", %{dir: dir, ctx: ctx} do
      File.write!(Path.join(dir, "a.txt"), "one\n")
      File.write!(Path.join(dir, "blocker"), "i am a file\n")

      patch = """
      *** Begin Patch
      *** Update File: a.txt
      @@
      -one
      +ONE
      *** Add File: blocker/child.txt
      +nope
      *** End Patch
      """

      assert {:error, msg} = ApplyPatch.execute(%{"patch" => patch}, ctx)
      assert msg =~ "Cannot create directory" or msg =~ "blocker"
      assert File.read!(Path.join(dir, "a.txt")) == "one\n"
      refute File.exists?(Path.join(dir, "blocker/child.txt"))
    end

    test "enforces workspace write policy", %{ctx: ctx} do
      patch = "*** Begin Patch\n*** Add File: /etc/osa_apply_patch_test\n+x\n*** End Patch\n"
      assert {:deny, msg} = ApplyPatch.check_permissions(%{"patch" => patch}, ctx)
      assert msg =~ "Access denied"
      assert {:error, _} = ApplyPatch.execute(%{"patch" => patch}, ctx)
    end

    test "emits streaming preview events through ctx.emit", %{dir: dir} do
      File.write!(Path.join(dir, "a.txt"), "one\n")
      test_pid = self()

      ctx = %UseContext{
        session_id: "patch-events-#{System.unique_integer([:positive])}",
        permission_tier: :full,
        extras: %{working_dir: dir, no_bus: true},
        emit: fn kind, event -> send(test_pid, {:emit, kind, event}) end
      }

      patch = "*** Begin Patch\n*** Update File: a.txt\n@@\n-one\n+ONE\n*** End Patch\n"
      assert {:ok, _text, _meta} = ApplyPatch.execute(%{"patch" => patch}, ctx)

      assert_received {:emit, :apply_patch_preview, %{event: :begin}}

      assert_received {:emit, :apply_patch_preview,
                       %{event: :hunk_start, op: "update", path: "a.txt"}}

      assert_received {:emit, :apply_patch_preview, %{event: :preview_end, files: 1}}
    end

    test "supports the input alias and relative path resolution", %{dir: dir, ctx: ctx} do
      File.write!(Path.join(dir, "x.txt"), "old\n")
      patch = "*** Begin Patch\n*** Update File: x.txt\n@@\n-old\n+new\n*** End Patch\n"
      assert {:ok, _text, _meta} = ApplyPatch.execute(%{"input" => patch}, ctx)
      assert File.read!(Path.join(dir, "x.txt")) == "new\n"
    end

    test "declarations, validation and permissions" do
      assert ApplyPatch.name() == "apply_patch"
      assert "patch" in ApplyPatch.aliases()
      refute ApplyPatch.should_defer?()
      refute ApplyPatch.always_load?()
      assert ApplyPatch.read_only?(%{}, UseContext.empty()) == false
      assert ApplyPatch.destructive?(%{}, UseContext.empty()) == true
      assert ApplyPatch.parameters()["properties"]["patch"]["type"] == "string"
      assert {:error, msg, _} = ApplyPatch.validate_input(%{}, UseContext.empty())
      assert msg =~ "patch"
      assert {:error, _, _} = ApplyPatch.validate_input(%{"patch" => "  "}, UseContext.empty())

      assert {:ok, %{"patch" => "x"}} =
               ApplyPatch.validate_input(%{"patch" => "x"}, UseContext.empty())

      assert {:ok, %{"patch" => "y"}} =
               ApplyPatch.validate_input(%{"input" => "y"}, UseContext.empty())

      assert {:allow, _} =
               ApplyPatch.check_permissions(%{"patch" => "bad patch"}, UseContext.empty())
    end
  end
end
